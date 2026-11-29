//! One-shot 1.4.x → 1.5.0 Windows upgrade cleanup (PC).
//! Invoked via a dedicated no-argument Tauri command (`run_upgrade_cleanup_1_5_0`) off the UI thread.
//! Never reopens `allowed_credential_name` or `secure_store_*` IPC to retired prefixes.

use crate::credentials::CREDENTIAL_SERVICE;
use serde::Serialize;
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{LazyLock, Mutex};
use std::{fs, io};

const RETIRED_CREDENTIAL_PREFIXES: &[&str] = &["assistant_api_key*", "tv-bridge:*", "generic-camera:*"];
static CLEANUP_LOCK: LazyLock<Mutex<()>> = LazyLock::new(|| Mutex::new(()));

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct UpgradeCleanupReport {
    pub(crate) completed: bool, pub(crate) removed_secrets: usize,
    pub(crate) removed_paths: Vec<String>, pub(crate) terminated_pids: Vec<u32>, pub(crate) failures: Vec<String>,
}

pub(crate) struct CleanupEnv { pub(crate) local_app_data: Option<PathBuf>, pub(crate) roaming_app_data: Option<PathBuf> }

pub(crate) fn local_app_data_root_from_env(local: Option<std::ffi::OsString>, profile: Option<std::ffi::OsString>) -> Option<PathBuf> {
    if let Some(v) = local.filter(|v| !v.is_empty()) { return Some(PathBuf::from(v)); }
    Some(PathBuf::from(profile.filter(|v| !v.is_empty())?).join("AppData").join("Local"))
}

/// Exact suffix + retired prefix check (`<name>.com.jryang.menubarmijia`).
pub(crate) fn is_retired_windows_credential_target(target: &str) -> bool {
    let suffix = format!(".{CREDENTIAL_SERVICE}");
    let Some(name) = target.strip_suffix(suffix.as_str()) else { return false };
    name.starts_with("assistant_api_key") || name.starts_with("tv-bridge:") || name.starts_with("generic-camera:")
}

pub(crate) trait CredentialCleaner {
    fn enumerate_prefix(&self, prefix: &str) -> Result<Vec<String>, String>;
    fn delete_target(&self, target: &str) -> Result<(), String>;
}

struct Win32CredentialCleaner;

#[cfg(windows)]
impl CredentialCleaner for Win32CredentialCleaner {
    fn enumerate_prefix(&self, prefix: &str) -> Result<Vec<String>, String> {
        use crate::credentials::credential_target_string;
        use windows_sys::Win32::Foundation::{GetLastError, ERROR_NOT_FOUND};
        use windows_sys::Win32::Security::Credentials::{CredEnumerateW, CredFree, CREDENTIALW, CRED_TYPE_GENERIC};
        let filter: Vec<u16> = prefix.encode_utf16().chain(std::iter::once(0)).collect();
        let (mut count, mut creds): (u32, *mut *mut CREDENTIALW) = (0, std::ptr::null_mut());
        if unsafe { CredEnumerateW(filter.as_ptr(), 0, &mut count, &mut creds) } == 0 {
            let code = unsafe { GetLastError() };
            return if code == ERROR_NOT_FOUND { Ok(Vec::new()) } else { Err(format!("CredEnumerateW({prefix}): {code}")) };
        }
        let mut targets = Vec::new();
        unsafe {
            if !creds.is_null() {
                for index in 0..count as usize {
                    let cred = *creds.add(index);
                    if cred.is_null() || (*cred).Type != CRED_TYPE_GENERIC { continue; }
                    let target = credential_target_string((*cred).TargetName);
                    if !target.is_empty() { targets.push(target); }
                }
                CredFree(creds as *const std::ffi::c_void);
            }
        }
        Ok(targets)
    }
    fn delete_target(&self, target: &str) -> Result<(), String> {
        use windows_sys::Win32::Foundation::{GetLastError, ERROR_NOT_FOUND};
        use windows_sys::Win32::Security::Credentials::{CredDeleteW, CRED_TYPE_GENERIC};
        let wide: Vec<u16> = target.encode_utf16().chain(std::iter::once(0)).collect();
        if unsafe { CredDeleteW(wide.as_ptr(), CRED_TYPE_GENERIC, 0) } == 0 {
            let code = unsafe { GetLastError() };
            if code != ERROR_NOT_FOUND { return Err(format!("CredDeleteW: {code}")); }
        }
        Ok(())
    }
}

#[cfg(not(windows))]
impl CredentialCleaner for Win32CredentialCleaner {
    fn enumerate_prefix(&self, _prefix: &str) -> Result<Vec<String>, String> { Ok(Vec::new()) }
    fn delete_target(&self, _target: &str) -> Result<(), String> { Ok(()) }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct ProcessSnapshot { pub(crate) pid: u32, pub(crate) executable_path: String, pub(crate) creation_time_100ns: u64 }

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum ProcessInspection { NotRunning, Running(ProcessSnapshot), Unverifiable }

pub(crate) trait ProcessController {
    fn inspect(&self, pid: u32) -> ProcessInspection;
    fn find_in_dir(&self, dir: &Path, allowed_names: &[&str]) -> Result<Vec<ProcessSnapshot>, String>;
    fn verify_and_terminate(&self, expected: &ProcessSnapshot, dir: &Path, allowed_names: &[&str]) -> bool;
}

pub(crate) fn normalize_windows_path(path: &str) -> String {
    let t = path.trim();
    let stripped = t.strip_prefix(r"\\?\UNC\").map(|r| format!(r"\\{r}"))
        .or_else(|| t.strip_prefix(r"\\?\").map(str::to_string))
        .or_else(|| t.strip_prefix(r"\??\").map(str::to_string))
        .unwrap_or_else(|| t.to_string());
    stripped.replace('/', "\\").to_ascii_lowercase()
}

pub(crate) fn matches_owned_windows_helper(
    snap: &ProcessSnapshot, dir: &Path, allowed_names: &[&str],
    expected_exe: Option<&str>, expected_creation: Option<u64>,
) -> bool {
    if snap.pid == 0 || snap.executable_path.trim().is_empty() { return false; }
    let dir_res = fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());
    let mut dir_prefix = normalize_windows_path(&dir_res.to_string_lossy());
    while dir_prefix.ends_with('\\') { dir_prefix.pop(); }
    if dir_prefix.is_empty() { return false; }
    dir_prefix.push('\\');

    let exe_obj = Path::new(snap.executable_path.trim());
    let exe_norm = normalize_windows_path(&fs::canonicalize(exe_obj).unwrap_or_else(|_| exe_obj.to_path_buf()).to_string_lossy());
    if exe_norm.split('\\').any(|s| s == "..") || !exe_norm.starts_with(&dir_prefix) { return false; }
    let Some(file_name) = exe_norm.rsplit('\\').next() else { return false };
    if !allowed_names.iter().any(|n| n.eq_ignore_ascii_case(file_name)) { return false; }
    if let Some(exp) = expected_exe.map(str::trim).filter(|s| !s.is_empty()) {
        let exp_res = fs::canonicalize(Path::new(exp)).unwrap_or_else(|_| PathBuf::from(exp));
        if normalize_windows_path(&exp_res.to_string_lossy()) != exe_norm { return false; }
    }
    if let Some(exp_time) = expected_creation.filter(|&t| t != 0) {
        if snap.creation_time_100ns != exp_time { return false; }
    }
    true
}

#[cfg(windows)]
mod win32_proc {
    use super::{matches_owned_windows_helper, ProcessInspection, ProcessSnapshot};
    use std::path::Path;

    const PROCESS_TERMINATE: u32 = 0x0001;
    const SYNCHRONIZE: u32 = 0x0010_0000;
    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    const STILL_ACTIVE: u32 = 259;
    const ERROR_INVALID_PARAMETER: u32 = 87;
    const WAIT_OBJECT_0: u32 = 0x0000_0000;

    #[repr(C)]
    #[derive(Default)]
    struct FileTime { dw_low_date_time: u32, dw_high_date_time: u32 }

    #[link(name = "kernel32")]
    extern "system" {
        fn OpenProcess(access: u32, inherit: i32, pid: u32) -> isize;
        fn GetLastError() -> u32;
        fn GetExitCodeProcess(handle: isize, code: *mut u32) -> i32;
        fn GetProcessTimes(h: isize, c: *mut FileTime, e: *mut FileTime, k: *mut FileTime, u: *mut FileTime) -> i32;
        fn QueryFullProcessImageNameW(handle: isize, flags: u32, exe_name: *mut u16, size: *mut u32) -> i32;
        fn TerminateProcess(handle: isize, code: u32) -> i32;
        fn WaitForSingleObject(handle: isize, milliseconds: u32) -> u32;
        fn K32EnumProcesses(pids: *mut u32, cb: u32, needed: *mut u32) -> i32;
        fn CloseHandle(handle: isize) -> i32;
    }

    struct OwnedHandle(isize);
    impl Drop for OwnedHandle {
        fn drop(&mut self) { if self.0 != 0 { unsafe { let _ = CloseHandle(self.0); } } }
    }

    fn inspect_handle(handle: isize, pid: u32) -> ProcessInspection {
        if handle == 0 || pid == 0 { return ProcessInspection::Unverifiable; }
        unsafe {
            let mut code = 0u32;
            if GetExitCodeProcess(handle, &mut code) == 0 { return ProcessInspection::Unverifiable; }
            if code != STILL_ACTIVE { return ProcessInspection::NotRunning; }
            let (mut c, mut e, mut k, mut u) = (FileTime::default(), FileTime::default(), FileTime::default(), FileTime::default());
            if GetProcessTimes(handle, &mut c, &mut e, &mut k, &mut u) == 0 { return ProcessInspection::Unverifiable; }
            let creation_time_100ns = ((c.dw_high_date_time as u64) << 32) | (c.dw_low_date_time as u64);
            if creation_time_100ns == 0 { return ProcessInspection::Unverifiable; }
            let (mut buf, mut len) = (vec![0u16; 32_768], 32_768u32);
            if QueryFullProcessImageNameW(handle, 0, buf.as_mut_ptr(), &mut len) == 0 || len == 0 {
                return ProcessInspection::Unverifiable;
            }
            ProcessInspection::Running(ProcessSnapshot {
                pid, executable_path: String::from_utf16_lossy(&buf[..len as usize]), creation_time_100ns,
            })
        }
    }

    pub(crate) fn inspect_pid(pid: u32) -> ProcessInspection {
        if pid == 0 || pid == std::process::id() { return ProcessInspection::Unverifiable; }
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
        if handle == 0 {
            return if unsafe { GetLastError() } == ERROR_INVALID_PARAMETER { ProcessInspection::NotRunning } else { ProcessInspection::Unverifiable };
        }
        let _guard = OwnedHandle(handle);
        inspect_handle(handle, pid)
    }

    pub(crate) fn find_in_dir(dir: &Path, allowed_names: &[&str]) -> Result<Vec<ProcessSnapshot>, String> {
        let (mut pids, mut needed) = (vec![0u32; 4096], 0u32);
        loop {
            let cb = (pids.len() * std::mem::size_of::<u32>()) as u32;
            if unsafe { K32EnumProcesses(pids.as_mut_ptr(), cb, &mut needed) } == 0 {
                return Err(format!("K32EnumProcesses failed: {}", unsafe { GetLastError() }));
            }
            if (needed as usize) < pids.len() * std::mem::size_of::<u32>() || pids.len() >= 65_536 { break; }
            pids.resize(pids.len() * 2, 0);
        }
        let count = (needed as usize / std::mem::size_of::<u32>()).min(pids.len());
        let self_pid = std::process::id();
        // Skip system/elevated PIDs whose OpenProcess returns ERROR_ACCESS_DENIED; Windows still
        // file-locks any running .exe in `dir`, so deletion fails closed if an inaccessible copy runs.
        Ok(pids[..count].iter().copied().filter(|&p| p != 0 && p != self_pid).filter_map(|pid| {
            match inspect_pid(pid) {
                ProcessInspection::Running(s) if matches_owned_windows_helper(&s, dir, allowed_names, None, None) => Some(s),
                _ => None,
            }
        }).collect())
    }

    pub(crate) fn verify_and_terminate(expected: &ProcessSnapshot, dir: &Path, allowed_names: &[&str]) -> bool {
        if expected.pid == 0 || expected.pid == std::process::id() { return false; }
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_TERMINATE | SYNCHRONIZE, 0, expected.pid) };
        if handle == 0 { return unsafe { GetLastError() } == ERROR_INVALID_PARAMETER; }
        let _guard = OwnedHandle(handle);
        let actual = match inspect_handle(handle, expected.pid) {
            ProcessInspection::Running(s) => s,
            ProcessInspection::NotRunning => return true,
            ProcessInspection::Unverifiable => return false,
        };
        if !matches_owned_windows_helper(
            &actual, dir, allowed_names, Some(&expected.executable_path),
            (expected.creation_time_100ns != 0).then_some(expected.creation_time_100ns),
        ) { return false; }
        if unsafe { TerminateProcess(handle, 1) } == 0 {
            return matches!(inspect_handle(handle, expected.pid), ProcessInspection::NotRunning);
        }
        if unsafe { WaitForSingleObject(handle, 2000) } == WAIT_OBJECT_0 { return true; }
        matches!(inspect_handle(handle, expected.pid), ProcessInspection::NotRunning)
    }
}

struct Win32ProcessController;

#[cfg(windows)]
impl ProcessController for Win32ProcessController {
    fn inspect(&self, pid: u32) -> ProcessInspection { win32_proc::inspect_pid(pid) }
    fn find_in_dir(&self, dir: &Path, allowed: &[&str]) -> Result<Vec<ProcessSnapshot>, String> { win32_proc::find_in_dir(dir, allowed) }
    fn verify_and_terminate(&self, exp: &ProcessSnapshot, dir: &Path, allowed: &[&str]) -> bool { win32_proc::verify_and_terminate(exp, dir, allowed) }
}

#[cfg(not(windows))]
impl ProcessController for Win32ProcessController {
    fn inspect(&self, _pid: u32) -> ProcessInspection { ProcessInspection::Unverifiable }
    fn find_in_dir(&self, _dir: &Path, _allowed: &[&str]) -> Result<Vec<ProcessSnapshot>, String> { Err("unsupported".into()) }
    fn verify_and_terminate(&self, _exp: &ProcessSnapshot, _dir: &Path, _allowed: &[&str]) -> bool { false }
}

fn is_symlink_or_reparse(meta: &fs::Metadata) -> bool {
    if meta.file_type().is_symlink() { return true; }
    #[cfg(windows)]
    { use std::os::windows::fs::MetadataExt; if meta.file_attributes() & 0x0400 != 0 { return true; } }
    false
}
enum DirProbe { Present, Missing, SkipSymlink, Inaccessible }
fn probe_dir(path: &Path) -> DirProbe {
    match fs::symlink_metadata(path) {
        Ok(m) if is_symlink_or_reparse(&m) => DirProbe::SkipSymlink,
        Ok(m) if m.is_dir() => DirProbe::Present,
        Ok(_) => DirProbe::Inaccessible,
        Err(e) if e.kind() == io::ErrorKind::NotFound => DirProbe::Missing,
        Err(_) => DirProbe::Inaccessible,
    }
}
fn remove_regular_file_no_follow(path: &Path, removed: &mut Vec<String>, failures: &mut Vec<String>) {
    let meta = match fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return,
        Err(_) => { failures.push(format!("stat_failed:{}", path.display())); return; }
    };
    if is_symlink_or_reparse(&meta) { return; }
    if !meta.is_file() { failures.push(format!("unexpected_type:{}", path.display())); return; }
    match fs::remove_file(path) {
        Ok(()) => removed.push(path.to_string_lossy().into_owned()),
        Err(e) if e.kind() == io::ErrorKind::NotFound => {}
        Err(_) => failures.push(format!("unlink_failed:{}", path.display())),
    }
}
fn remove_dir_no_follow(dir: &Path) -> bool {
    let Ok(meta) = fs::symlink_metadata(dir) else { return false };
    if is_symlink_or_reparse(&meta) || !meta.is_dir() { return false; }
    let Ok(entries) = fs::read_dir(dir) else { return false };
    let mut ok = true;
    for entry in entries {
        let Ok(entry) = entry else { ok = false; continue; };
        let child = entry.path();
        let Ok(cmeta) = fs::symlink_metadata(&child) else { continue };
        if is_symlink_or_reparse(&cmeta) {
            let res = if cmeta.is_dir() { fs::remove_dir(&child) } else { fs::remove_file(&child) };
            if let Err(e) = res { if e.kind() != io::ErrorKind::NotFound { ok = false; } }
        } else if cmeta.is_dir() {
            if !remove_dir_no_follow(&child) { ok = false; }
        } else if let Err(e) = fs::remove_file(&child) {
            if e.kind() != io::ErrorKind::NotFound { ok = false; }
        }
    }
    if ok { if let Err(e) = fs::remove_dir(dir) { if e.kind() != io::ErrorKind::NotFound { ok = false; } } }
    ok
}
fn read_small_regular_file_no_follow(path: &Path) -> Option<String> {
    let meta = fs::symlink_metadata(path).ok()?;
    if is_symlink_or_reparse(&meta) || !meta.is_file() || meta.len() == 0 || meta.len() > 8192 { return None; }
    fs::read_to_string(path).ok()
}

struct RecordedProcess { pid: u32, exe_path: Option<String>, creation_time: Option<u64> }

fn parse_go2rtc_recorded_processes(bin_dir: &Path) -> Vec<RecordedProcess> {
    let mut by_pid: BTreeMap<u32, RecordedProcess> = BTreeMap::new();
    if let Some(text) = read_small_regular_file_no_follow(&bin_dir.join("go2rtc.owner")) {
        let mut fields = BTreeMap::<String, String>::new();
        for line in text.split('\n') {
            if let Some((k, v)) = line.trim_end_matches('\r').trim().split_once('=') {
                if !k.is_empty() && !v.is_empty() { fields.insert(k.into(), v.into()); }
            }
        }
        if let Some(pid) = fields.get("pid").and_then(|v| v.parse::<u32>().ok()).filter(|&p| p > 0) {
            let creation_time = fields.get("creation_time").and_then(|v| v.parse::<u64>().ok()).filter(|&t| t != 0);
            by_pid.insert(pid, RecordedProcess { pid, exe_path: fields.get("exe_path").cloned(), creation_time });
        }
    }
    if let Some(text) = read_small_regular_file_no_follow(&bin_dir.join("go2rtc.pid")) {
        let trimmed = text.trim();
        let parsed = if let Ok(val) = serde_json::from_str::<serde_json::Value>(trimmed) {
            val.get("pid").and_then(|v| v.as_u64()).and_then(|p| u32::try_from(p).ok()).filter(|&p| p > 0)
                .map(|pid| (pid, val.get("executablePath").and_then(|v| v.as_str()).map(str::to_string)))
        } else {
            trimmed.parse::<u32>().ok().filter(|&p| p > 0).map(|pid| (pid, None))
        };
        if let Some((pid, exe)) = parsed {
            by_pid.entry(pid)
                .and_modify(|rec| { if rec.exe_path.is_none() { rec.exe_path = exe.clone(); } })
                .or_insert(RecordedProcess { pid, exe_path: exe, creation_time: None });
        }
    }
    by_pid.into_values().collect()
}

fn dir_contains_helper_binary(dir: &Path, allowed_names: &[&str]) -> bool {
    allowed_names.iter().any(|name| {
        [dir.join(name), dir.join("bin").join(name)].iter().any(|p| {
            fs::symlink_metadata(p).map(|m| !is_symlink_or_reparse(&m) && m.is_file()).unwrap_or(false)
        })
    })
}

fn clean_target_dir(
    dir: &Path, allowed_names: &[&str], read_go2rtc_metadata: bool, procs: &dyn ProcessController,
    removed: &mut Vec<String>, terminated: &mut Vec<u32>, failures: &mut Vec<String>,
) {
    let label = dir.file_name().and_then(|n| n.to_str()).unwrap_or("dir");
    let meta = match fs::symlink_metadata(dir) {
        Ok(m) => m,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return,
        Err(_) => { failures.push(format!("stat_failed:{label}")); return; }
    };
    if is_symlink_or_reparse(&meta) { return; }
    if !meta.is_dir() { failures.push(format!("unexpected_type:{label}")); return; }

    let (mut blocked, mut handled) = (false, HashSet::<u32>::new());
    if read_go2rtc_metadata {
        for rec in parse_go2rtc_recorded_processes(dir) {
            handled.insert(rec.pid);
            if rec.pid == std::process::id() { blocked = true; failures.push(format!("process_not_owned:{label}")); continue; }
            match procs.inspect(rec.pid) {
                ProcessInspection::NotRunning => {}
                ProcessInspection::Unverifiable => { blocked = true; failures.push(format!("process_unverifiable:{label}")); }
                ProcessInspection::Running(snap) => {
                    if !matches_owned_windows_helper(&snap, dir, allowed_names, rec.exe_path.as_deref(), rec.creation_time) {
                        blocked = true; failures.push(format!("process_not_owned:{label}")); continue;
                    }
                    if procs.verify_and_terminate(&snap, dir, allowed_names) { terminated.push(snap.pid); }
                    else { blocked = true; failures.push(format!("process_terminate_failed:{label}")); }
                }
            }
        }
    }
    if !allowed_names.is_empty() {
        match procs.find_in_dir(dir, allowed_names) {
            Ok(scanned) => {
                for snap in scanned {
                    if handled.contains(&snap.pid) || snap.pid == 0 || snap.pid == std::process::id() { continue; }
                    if !matches_owned_windows_helper(&snap, dir, allowed_names, None, None) { continue; }
                    if procs.verify_and_terminate(&snap, dir, allowed_names) { terminated.push(snap.pid); }
                    else { blocked = true; failures.push(format!("process_terminate_failed:{label}")); }
                }
            }
            Err(_) if dir_contains_helper_binary(dir, allowed_names) => {
                blocked = true; failures.push(format!("process_scan_unavailable:{label}"));
            }
            Err(_) => {}
        }
    }
    if blocked { return; }
    if remove_dir_no_follow(dir) { removed.push(dir.to_string_lossy().into_owned()); }
    else { failures.push(format!("rmdir_failed:{label}")); }
}

pub(crate) fn run_cleanup(
    env: &CleanupEnv, creds: &dyn CredentialCleaner, procs: &dyn ProcessController,
) -> UpgradeCleanupReport {
    let (mut removed_secrets, mut removed_paths, mut terminated_pids, mut failures) = (0usize, Vec::new(), Vec::new(), Vec::new());

    let (mut targets, mut enum_ok) = (BTreeSet::new(), true);
    for prefix in RETIRED_CREDENTIAL_PREFIXES {
        match creds.enumerate_prefix(prefix) {
            Ok(found) => targets.extend(found.into_iter().filter(|t| is_retired_windows_credential_target(t))),
            Err(_) => { enum_ok = false; failures.push(format!("cred_enumerate_failed:{prefix}")); }
        }
    }
    if enum_ok {
        for target in targets {
            if creds.delete_target(&target).is_ok() { removed_secrets += 1; }
            else { failures.push("cred_delete_failed".into()); }
        }
    }

    if let Some(local_root) = &env.local_app_data {
        let mijia = local_root.join("MenuBarMijia");
        match probe_dir(&mijia) {
            DirProbe::Present => {
                remove_regular_file_no_follow(&mijia.join("raycast-snapshot.json"), &mut removed_paths, &mut failures);
                remove_regular_file_no_follow(&mijia.join("camera-pip-bounds.json"), &mut removed_paths, &mut failures);
                match fs::read_dir(&mijia) {
                    Ok(entries) => {
                        for entry in entries {
                            match entry {
                                Ok(e) if e.file_name().to_string_lossy().starts_with(".raycast-snapshot.tmp-") => {
                                    remove_regular_file_no_follow(&e.path(), &mut removed_paths, &mut failures);
                                }
                                Ok(_) => {}
                                Err(_) => failures.push("readdir_entry_failed:MenuBarMijia".into()),
                            }
                        }
                    }
                    Err(_) => failures.push("readdir_failed:MenuBarMijia".into()),
                }
                clean_target_dir(&mijia.join("bin"), &["go2rtc.exe", "ffmpeg-silent.exe", "ffmpeg.exe"], true, procs, &mut removed_paths, &mut terminated_pids, &mut failures);
                clean_target_dir(&mijia.join("CameraEvents"), &[], false, procs, &mut removed_paths, &mut terminated_pids, &mut failures);
            }
            DirProbe::Missing | DirProbe::SkipSymlink => {}
            DirProbe::Inaccessible => failures.push("stat_failed:MenuBarMijia".into()),
        }
        let home_dir = local_root.join("MenuBarHome");
        match probe_dir(&home_dir) {
            DirProbe::Present => clean_target_dir(&home_dir.join("TVBridge"), &["mbh-tv-bridge.exe"], false, procs, &mut removed_paths, &mut terminated_pids, &mut failures),
            DirProbe::Missing | DirProbe::SkipSymlink => {}
            DirProbe::Inaccessible => failures.push("stat_failed:MenuBarHome".into()),
        }
    } else { failures.push("local_app_data_unavailable".into()); }

    if let Some(roaming_root) = &env.roaming_app_data {
        let roaming_mijia = roaming_root.join("MenuBarMijia");
        match probe_dir(&roaming_mijia) {
            DirProbe::Present => remove_regular_file_no_follow(&roaming_mijia.join("camera-pip-bounds.json"), &mut removed_paths, &mut failures),
            DirProbe::Missing | DirProbe::SkipSymlink => {}
            DirProbe::Inaccessible => failures.push("stat_failed:roaming_MenuBarMijia".into()),
        }
    } else { failures.push("roaming_app_data_unavailable".into()); }

    UpgradeCleanupReport { completed: failures.is_empty(), removed_secrets, removed_paths, terminated_pids, failures }
}

/// Dedicated no-argument Tauri command for 1.5.0 one-shot cleanup. Runs off the UI/async thread.
#[tauri::command]
pub(crate) async fn run_upgrade_cleanup_1_5_0() -> Result<UpgradeCleanupReport, String> {
    let report = tauri::async_runtime::spawn_blocking(|| {
        let _guard = CLEANUP_LOCK.lock().unwrap_or_else(|p| p.into_inner());
        let env = CleanupEnv {
            local_app_data: local_app_data_root_from_env(std::env::var_os("LOCALAPPDATA"), std::env::var_os("USERPROFILE")),
            roaming_app_data: std::env::var_os("APPDATA").filter(|v| !v.is_empty()).map(PathBuf::from),
        };
        run_cleanup(&env, &Win32CredentialCleaner, &Win32ProcessController)
    })
    .await
    .unwrap_or_else(|err| {
        eprintln!("[upgrade-cleanup] worker join failed: {err}");
        UpgradeCleanupReport {
            completed: false, removed_secrets: 0, removed_paths: Vec::new(),
            terminated_pids: Vec::new(), failures: vec!["worker_join_failed".into()],
        }
    });
    if !report.failures.is_empty() { eprintln!("[upgrade-cleanup] incomplete: {:?}", report.failures); }
    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::credentials::allowed_credential_name;
    use std::sync::atomic::{AtomicU64, Ordering};
    static TEST_SEQ: AtomicU64 = AtomicU64::new(1);

    fn temp_root(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("mmh-win-pc-{tag}-{}-{}", std::process::id(), TEST_SEQ.fetch_add(1, Ordering::Relaxed)));
        fs::create_dir_all(&dir).expect("create temp root");
        dir
    }
    fn write_file(path: &Path, body: &str) {
        if let Some(parent) = path.parent() { fs::create_dir_all(parent).expect("create parent"); }
        fs::write(path, body).expect("write file");
    }

    struct FakeCreds { entries: Mutex<BTreeSet<String>>, fail_enumerate: bool }
    impl FakeCreds {
        fn new(items: &[&str], fail_enumerate: bool) -> Self { Self { entries: Mutex::new(items.iter().map(|s| (*s).into()).collect()), fail_enumerate } }
        fn remaining(&self) -> Vec<String> { self.entries.lock().unwrap().iter().cloned().collect() }
    }
    impl CredentialCleaner for FakeCreds {
        fn enumerate_prefix(&self, prefix: &str) -> Result<Vec<String>, String> {
            if self.fail_enumerate { return Err("denied".into()); }
            let head = prefix.trim_end_matches('*');
            Ok(self.entries.lock().unwrap().iter().filter(|t| t.starts_with(head)).cloned().collect())
        }
        fn delete_target(&self, target: &str) -> Result<(), String> { self.entries.lock().unwrap().remove(target); Ok(()) }
    }

    struct FakeProcs { inspections: Mutex<BTreeMap<u32, ProcessInspection>>, scanned: Mutex<BTreeMap<String, Vec<ProcessSnapshot>>>, terminated: Mutex<Vec<u32>> }
    impl FakeProcs { fn new() -> Self { Self { inspections: Mutex::new(BTreeMap::new()), scanned: Mutex::new(BTreeMap::new()), terminated: Mutex::new(Vec::new()) } } }
    impl ProcessController for FakeProcs {
        fn inspect(&self, pid: u32) -> ProcessInspection { self.inspections.lock().unwrap().get(&pid).cloned().unwrap_or(ProcessInspection::NotRunning) }
        fn find_in_dir(&self, dir: &Path, _allowed: &[&str]) -> Result<Vec<ProcessSnapshot>, String> {
            Ok(self.scanned.lock().unwrap().get(dir.file_name().and_then(|n| n.to_str()).unwrap_or("")).cloned().unwrap_or_default())
        }
        fn verify_and_terminate(&self, exp: &ProcessSnapshot, dir: &Path, allowed: &[&str]) -> bool {
            if !matches_owned_windows_helper(exp, dir, allowed, None, None) { return false; }
            self.terminated.lock().unwrap().push(exp.pid);
            self.inspections.lock().unwrap().insert(exp.pid, ProcessInspection::NotRunning);
            true
        }
    }

    #[test]
    fn removes_retired_secrets_files_and_verified_helpers_while_preserving_protected_state() {
        let (local, roaming) = (temp_root("local"), temp_root("roaming"));
        let (mijia, tv_dir) = (local.join("MenuBarMijia"), local.join("MenuBarHome").join("TVBridge"));
        let (bin, tv_bin) = (mijia.join("bin"), tv_dir.join("mbh-tv-bridge.exe"));
        let go2rtc = bin.join("go2rtc.exe");

        for p in [
            mijia.join("raycast-snapshot.json"), mijia.join(".raycast-snapshot.tmp-12-1"),
            mijia.join("camera-pip-bounds.json"), roaming.join("MenuBarMijia").join("camera-pip-bounds.json"),
            go2rtc.clone(), bin.join("ffmpeg-silent.exe"), bin.join("go2rtc.yaml"), bin.join("go2rtc.log"),
            mijia.join("CameraEvents").join("events.json"), tv_bin.clone(),
        ] { write_file(&p, "x"); }
        write_file(&bin.join("go2rtc.owner"), &format!("pid=4242\nexe_path={}\ncreation_time=99999\n", go2rtc.display()));

        let keep = [mijia.join("ipc-endpoint.json"), mijia.join("canonical-devices.json"), roaming.join("MenuBarMijia").join("authorized-http-origins.json")];
        for p in &keep { write_file(p, "keep"); }

        let creds = FakeCreds::new(&[
            "ha_token.com.jryang.menubarmijia", "mi_session.com.jryang.menubarmijia",
            "mi_session_cn_10001.com.jryang.menubarmijia", "assistant_api_key.com.jryang.menubarmijia",
            "assistant_api_key_deepseek.com.jryang.menubarmijia", "tv-bridge:tv-1.com.jryang.menubarmijia",
            "generic-camera:cam-1.com.jryang.menubarmijia", "assistant_api_key.other.service",
        ], false);
        let procs = FakeProcs::new();
        procs.inspections.lock().unwrap().insert(4242, ProcessInspection::Running(ProcessSnapshot {
            pid: 4242, executable_path: go2rtc.to_string_lossy().into_owned(), creation_time_100ns: 99999,
        }));
        procs.scanned.lock().unwrap().insert("TVBridge".into(), vec![ProcessSnapshot {
            pid: 7777, executable_path: tv_bin.to_string_lossy().into_owned(), creation_time_100ns: 88888,
        }]);

        let env = CleanupEnv { local_app_data: Some(local.clone()), roaming_app_data: Some(roaming.clone()) };
        let first = run_cleanup(&env, &creds, &procs);
        assert!(first.completed && first.removed_secrets == 4, "failures: {:?}", first.failures);
        assert_eq!(creds.remaining(), vec![
            "assistant_api_key.other.service", "ha_token.com.jryang.menubarmijia",
            "mi_session.com.jryang.menubarmijia", "mi_session_cn_10001.com.jryang.menubarmijia",
        ]);
        for retired in ["assistant_api_key", "tv-bridge:tv-1", "generic-camera:cam-1"] { assert!(allowed_credential_name(retired).is_err()); }
        assert_eq!(procs.terminated.lock().unwrap().iter().copied().collect::<BTreeSet<_>>(), BTreeSet::from([4242, 7777]));
        for gone in [mijia.join("raycast-snapshot.json"), mijia.join(".raycast-snapshot.tmp-12-1"), mijia.join("camera-pip-bounds.json"),
                     roaming.join("MenuBarMijia").join("camera-pip-bounds.json"), bin, mijia.join("CameraEvents"), tv_dir] {
            assert!(!gone.exists(), "should be removed: {}", gone.display());
        }
        assert!(keep.iter().all(|p| p.exists()));
        assert!(run_cleanup(&env, &creds, &procs).completed);
        let _ = fs::remove_dir_all(&local); let _ = fs::remove_dir_all(&roaming);
    }

    #[test]
    fn credential_enum_failure_and_foreign_or_unverifiable_pid_fail_closed() {
        let (local, roaming) = (temp_root("fc-local"), temp_root("fc-roaming"));
        let bin = local.join("MenuBarMijia").join("bin");
        let go2rtc = bin.join("go2rtc.exe");
        write_file(&go2rtc, "bin");
        write_file(&bin.join("go2rtc.owner"), "pid=9999\ncreation_time=555\n");

        let creds_denied = FakeCreds::new(&["assistant_api_key.com.jryang.menubarmijia"], true);
        let procs = FakeProcs::new();
        let env = CleanupEnv { local_app_data: Some(local.clone()), roaming_app_data: Some(roaming.clone()) };
        for case in [
            ProcessInspection::Running(ProcessSnapshot { pid: 9999, executable_path: r"C:\Tools\go2rtc.exe".into(), creation_time_100ns: 555 }),
            ProcessInspection::Running(ProcessSnapshot { pid: 9999, executable_path: go2rtc.to_string_lossy().into_owned(), creation_time_100ns: 999 }),
            ProcessInspection::Unverifiable,
        ] {
            procs.inspections.lock().unwrap().insert(9999, case);
            let r = run_cleanup(&env, &creds_denied, &procs);
            assert!(!r.completed && procs.terminated.lock().unwrap().is_empty() && go2rtc.exists());
        }
        assert_eq!(creds_denied.remaining(), vec!["assistant_api_key.com.jryang.menubarmijia"]);
        let sibling = ProcessSnapshot {
            pid: 123, executable_path: local.join("MenuBarMijia").join("bin-other").join("go2rtc.exe").to_string_lossy().into_owned(), creation_time_100ns: 1,
        };
        assert!(!matches_owned_windows_helper(&sibling, &bin, &["go2rtc.exe"], None, None));
        let _ = fs::remove_dir_all(&local); let _ = fs::remove_dir_all(&roaming);
    }
}
