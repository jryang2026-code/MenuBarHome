use super::*;

pub(crate) fn validated_release_url(raw: &str) -> Result<String, String> {
    let url = reqwest::Url::parse(raw).map_err(|_| "更新页面地址无效".to_string())?;
    if url.scheme() != "https" {
        return Err("更新页面只允许 https 地址".to_string());
    }
    let host = url
        .host_str()
        .map(normalize_host)
        .unwrap_or_default();
    if host != "github.com" {
        return Err(format!("拒绝打开非 GitHub 地址：{host}"));
    }
    if !url.path().starts_with("/jryang2026-code/MenuBarHome/releases")
        && url.path() != "/jryang2026-code/MenuBarHome/issues/new"
    {
        return Err("拒绝打开非 MenuBarHome 发布页".to_string());
    }
    Ok(url.to_string())
}

#[cfg(windows)]
#[link(name = "shell32")]
extern "system" {
    fn ShellExecuteW(
        hwnd: *mut core::ffi::c_void,
        operation: *const u16,
        file: *const u16,
        parameters: *const u16,
        directory: *const u16,
        show_cmd: i32,
    ) -> isize;
}

#[cfg(windows)]
pub(crate) fn open_url_in_browser(url: &str) {
    use std::os::windows::ffi::OsStrExt;

    let wide = |value: &str| -> Vec<u16> {
        std::ffi::OsStr::new(value)
            .encode_wide()
            .chain(std::iter::once(0))
            .collect()
    };
    let operation = wide("open");
    let file = wide(url);
    // ShellExecuteW returns a value > 32 on success; a failure has no useful recovery here.
    unsafe {
        ShellExecuteW(
            std::ptr::null_mut(),
            operation.as_ptr(),
            file.as_ptr(),
            std::ptr::null(),
            std::ptr::null(),
            1,
        );
    }
}

#[tauri::command]
pub(crate) fn open_release_page(url: String) -> Result<(), String> {
    let target = validated_release_url(&url)?;
    open_url_in_browser(&target);
    Ok(())
}

/// Every key a release manifest may be signed with; `key_id` selects one.
pub(crate) fn update_signing_public_keys() -> Vec<&'static str> {
    [
        UPDATE_SIGNING_PUBLIC_KEY_BASE64,
        UPDATE_SIGNING_OVERLAP_PUBLIC_KEY_BASE64,
    ]
    .into_iter()
    .filter(|key| !key.is_empty())
    .collect()
}

const STAGED_INSTALLER_PREFIX: &str = "MenuBarMijia-update-";
const UPDATE_HTTP_CONNECT_TIMEOUT: Duration = Duration::from_secs(20);
const UPDATE_METADATA_TIMEOUT: Duration = Duration::from_secs(30);
const UPDATE_DOWNLOAD_IDLE_TIMEOUT: Duration = Duration::from_secs(60);
// Matches UpdateChecker.maxReleaseFileBytes on macOS for manifests and signatures.
const MAX_RELEASE_FILE_BYTES: usize = 64 * 1024;
const MAX_INSTALLER_DOWNLOAD_BYTES: usize = 256 * 1024 * 1024;
static STAGED_INSTALLER_SEQ: AtomicU64 = AtomicU64::new(0);

async fn read_bounded_update_metadata(
    mut response: reqwest::Response,
    max_bytes: usize,
    label: &str,
) -> Result<Vec<u8>, String> {
    let too_large = || format!("{label}体积超出安全上限，已中止下载");
    if response
        .content_length()
        .is_some_and(|length| length > max_bytes as u64)
    {
        return Err(too_large());
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response
        .chunk()
        .await
        .map_err(|err| format!("读取{label}失败：{err}"))?
    {
        if bytes.len().saturating_add(chunk.len()) > max_bytes {
            return Err(too_large());
        }
        bytes.extend_from_slice(&chunk);
    }
    Ok(bytes)
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct InstallerAssetPayload {
    pub(crate) name: String,
    pub(crate) download_url: String,
    #[allow(dead_code)]
    #[serde(default)]
    pub(crate) size_bytes: u64,
    pub(crate) manifest_url: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum InstallFormat {
    Exe,
    Msi,
}

fn installer_for_format(
    assets: &[InstallerAssetPayload],
    format: InstallFormat,
) -> Option<&InstallerAssetPayload> {
    if assets.len() > 2 {
        return None;
    }
    let suffix = match format {
        InstallFormat::Exe => "-windows-x64-setup.exe",
        InstallFormat::Msi => "-windows-x64.msi",
    };
    let mut matches = assets.iter().filter(|asset| asset.name.ends_with(suffix));
    let first = matches.next()?;
    matches.next().is_none().then_some(first)
}

// NSIS quotes InstallLocation; Windows Installer usually appends a backslash.
// Don't resolve registry-supplied paths or follow a network share to identify an install.
fn same_install_path(a: &str, b: &str) -> bool {
    let normalize = |s: &str| {
        let s = s.trim();
        let s = s
            .strip_prefix('"')
            .and_then(|s| s.strip_suffix('"'))
            .unwrap_or(s);
        let s = s.strip_prefix(r"\\?\").unwrap_or(s);
        s.trim_end_matches(['\\', '/']).replace('/', r"\")
    };
    normalize(a).eq_ignore_ascii_case(&normalize(b))
}

fn registered_install_format(
    key_name: &str,
    product_name: &str,
    install_location: &str,
    windows_installer: bool,
    current_dir: &str,
    current_uninstaller: &str,
    uninstall_string: &str,
) -> Option<InstallFormat> {
    if !["MenuBarHome", "MenuBarMijia"].contains(&product_name)
        || !same_install_path(install_location, current_dir)
    {
        return None;
    }
    if windows_installer {
        return Some(InstallFormat::Msi);
    }
    if key_name == product_name
        && !current_uninstaller.is_empty()
        && same_install_path(uninstall_string, current_uninstaller)
    {
        return Some(InstallFormat::Exe);
    }
    None
}

fn unique_install_format(formats: impl IntoIterator<Item = InstallFormat>) -> Option<InstallFormat> {
    let mut formats = formats.into_iter();
    let first = formats.next()?;
    formats.all(|format| format == first).then_some(first)
}

#[cfg(windows)]
fn detect_install_format() -> Option<InstallFormat> {
    use windows_sys::Win32::{
        Foundation::{ERROR_NO_MORE_ITEMS, ERROR_SUCCESS},
        System::Registry::*,
    };

    struct Key(HKEY);
    impl Drop for Key {
        fn drop(&mut self) {
            unsafe { RegCloseKey(self.0) };
        }
    }
    impl Key {
        fn open(parent: HKEY, name: &[u16], view: REG_SAM_FLAGS) -> Option<Self> {
            let mut handle = std::ptr::null_mut();
            let status = unsafe {
                RegOpenKeyExW(parent, name.as_ptr(), 0, KEY_READ | view, &mut handle)
            };
            (status == ERROR_SUCCESS).then(|| Self(handle))
        }

        fn string(&self, name: &str) -> Option<String> {
            let name = wide(name);
            let mut buf = [0u16; 1024];
            let mut bytes = std::mem::size_of_val(&buf) as u32;
            let status = unsafe {
                RegGetValueW(
                    self.0, std::ptr::null(), name.as_ptr(), RRF_RT_REG_SZ,
                    std::ptr::null_mut(), buf.as_mut_ptr().cast(), &mut bytes,
                )
            };
            if status != ERROR_SUCCESS {
                return None;
            }
            String::from_utf16(&buf[..buf.iter().position(|c| *c == 0)?]).ok()
        }

        fn msi(&self) -> bool {
            let name = wide("WindowsInstaller");
            let mut value = 0u32;
            let mut bytes = std::mem::size_of_val(&value) as u32;
            let status = unsafe {
                RegGetValueW(
                    self.0, std::ptr::null(), name.as_ptr(), RRF_RT_REG_DWORD,
                    std::ptr::null_mut(), (&mut value as *mut u32).cast(), &mut bytes,
                )
            };
            status == ERROR_SUCCESS && value == 1
        }
    }

    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    let exe = std::env::current_exe().ok()?;
    let current_dir = exe.parent()?.to_str()?;
    let uninstaller = exe.with_file_name("uninstall.exe");
    let uninstaller = if uninstaller.is_file() {
        uninstaller.to_str()?
    } else {
        ""
    };
    let uninstall_key = wide(r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall");
    let mut formats = Vec::with_capacity(2);
    // A per-user EXE and a machine-wide MSI may coexist. Only evidence tied
    // to the running executable is relevant; conflicting records fail closed.
    for hive in [HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE] {
        for view in [KEY_WOW64_64KEY, KEY_WOW64_32KEY] {
            let Some(parent) = Key::open(hive, &uninstall_key, view) else {
                continue;
            };
            for index in 0.. {
                // Windows registry key names are at most 255 characters.
                let mut name = [0u16; 256];
                let mut len = name.len() as u32;
                let status = unsafe {
                    RegEnumKeyExW(
                        parent.0, index, name.as_mut_ptr(), &mut len, std::ptr::null_mut(),
                        std::ptr::null_mut(), std::ptr::null_mut(), std::ptr::null_mut(),
                    )
                };
                if status == ERROR_NO_MORE_ITEMS {
                    break;
                }
                if status != ERROR_SUCCESS {
                    return None;
                }
                let Ok(key_name) = String::from_utf16(&name[..len as usize]) else {
                    continue;
                };
                let Some(entry) = Key::open(parent.0, &wide(&key_name), view) else {
                    continue;
                };
                let Some(product_name) = entry.string("DisplayName") else {
                    continue;
                };
                if !["MenuBarHome", "MenuBarMijia"].contains(&product_name.as_str()) {
                    continue;
                }
                let Some(install_location) = entry.string("InstallLocation") else {
                    continue;
                };
                if let Some(format) = registered_install_format(
                    &key_name, &product_name, &install_location, entry.msi(), current_dir,
                    uninstaller, &entry.string("UninstallString").unwrap_or_default(),
                ) {
                    formats.push(format);
                }
            }
        }
    }
    unique_install_format(formats)
}

#[cfg(not(windows))]
fn detect_install_format() -> Option<InstallFormat> {
    None
}

pub(crate) fn validated_release_asset_url(raw: &str) -> Result<reqwest::Url, String> {
    let url = reqwest::Url::parse(raw.trim()).map_err(|_| "更新包下载地址无效".to_string())?;
    if url.scheme() != "https"
        || url.port_or_known_default() != Some(443)
        || !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return Err("更新包地址必须是无附加参数的 https://github.com 地址".to_string());
    }
    let host = url.host_str().map(normalize_host).unwrap_or_default();
    if host != "github.com" {
        return Err(format!("拒绝从非 GitHub 地址下载更新包：{host}"));
    }
    if !url
        .path()
        .starts_with("/jryang2026-code/MenuBarHome/releases/download/")
    {
        return Err("拒绝下载非 MenuBarHome 官方发布附件".to_string());
    }
    Ok(url)
}

pub(crate) fn release_asset_redirect_allowed(next: &reqwest::Url) -> bool {
    if next.scheme() != "https"
        || next.port_or_known_default() != Some(443)
        || !next.username().is_empty()
        || next.password().is_some()
    {
        return false;
    }
    let host = next.host_str().map(normalize_host).unwrap_or_default();
    host == "github.com"
        || host == "githubusercontent.com"
        || host.ends_with(".githubusercontent.com")
}

pub(crate) fn compute_sha256_hex(bytes: &[u8]) -> String {
    let sum = digest(&SHA256, bytes);
    let mut out = String::with_capacity(64);
    for byte in sum.as_ref() {
        use std::fmt::Write;
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

/// Decodes standard RFC 4648 base64 (ignoring surrounding whitespace).
pub(crate) fn decode_base64_strict(raw: &str) -> Option<Vec<u8>> {
    let cleaned: Vec<u8> = raw
        .bytes()
        .filter(|b| !b.is_ascii_whitespace())
        .collect();
    if cleaned.is_empty() || cleaned.len() % 4 != 0 {
        return None;
    }
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }
    let mut out = Vec::with_capacity((cleaned.len() / 4) * 3);
    for (idx, chunk) in cleaned.chunks_exact(4).enumerate() {
        let is_last = idx + 1 == cleaned.len() / 4;
        let a = val(chunk[0])?;
        let b = val(chunk[1])?;
        match (chunk[2], chunk[3]) {
            (b'=', b'=') if is_last => {
                if (b & 0x0f) != 0 {
                    return None;
                }
                out.push((a << 2) | (b >> 4));
            }
            (c_byte, b'=') if is_last => {
                let c = val(c_byte)?;
                if (c & 0x03) != 0 {
                    return None;
                }
                out.push((a << 2) | (b >> 4));
                out.push((b << 4) | (c >> 2));
            }
            (b'=', _) | (_, b'=') => return None,
            (c_byte, d_byte) => {
                let c = val(c_byte)?;
                let d = val(d_byte)?;
                out.push((a << 2) | (b >> 4));
                out.push((b << 4) | (c >> 2));
                out.push((c << 6) | d);
            }
        }
    }
    Some(out)
}

/// Verifies a detached Ed25519 signature over `data` against `public_key_base64` (ADR-0005).
pub(crate) fn verify_ed25519_signature(
    signature_base64: &str,
    public_key_base64: &str,
    data: &[u8],
) -> Result<(), String> {
    let trimmed_sig = signature_base64.trim();
    if trimmed_sig.is_empty() {
        return Err("更新包缺少 Ed25519 数字签名（.ed25519.sig），已中止安装".to_string());
    }
    let key_bytes = decode_base64_strict(public_key_base64)
        .filter(|bytes| bytes.len() == 32)
        .ok_or_else(|| "内置 Ed25519 更新公钥无效".to_string())?;
    let sig_bytes = decode_base64_strict(trimmed_sig)
        .filter(|bytes| bytes.len() == 64)
        .ok_or_else(|| "更新包 Ed25519 数字签名格式无效，已中止安装".to_string())?;
    let public_key = UnparsedPublicKey::new(&ED25519, key_bytes);
    public_key
        .verify(data, &sig_bytes)
        .map_err(|_| "更新包 Ed25519 数字签名校验失败：签名与安装包内容不匹配，已中止安装".to_string())
}

fn update_staging_dir() -> std::path::PathBuf {
    app_local_data_dir()
        .map(|dir| dir.join("updates"))
        .unwrap_or_else(std::env::temp_dir)
}

fn sweep_stale_installers_in_dir(dir: &std::path::Path) {
    let Ok(entries) = std::fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let name = entry.file_name();
        if name
            .to_str()
            .is_some_and(|s| s.starts_with(STAGED_INSTALLER_PREFIX))
        {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

pub(crate) fn sweep_stale_update_installers() {
    let staging_dir = update_staging_dir();
    sweep_stale_installers_in_dir(&staging_dir);
    let legacy_temp = std::env::temp_dir();
    if legacy_temp != staging_dir {
        sweep_stale_installers_in_dir(&legacy_temp);
    }
}

fn write_staged_installer_in_dir(
    staging_dir: &std::path::Path,
    asset_name: &str,
    bytes: &[u8],
) -> Result<std::path::PathBuf, String> {
    use std::io::Write;

    std::fs::create_dir_all(staging_dir)
        .map_err(|err| format!("创建更新暂存目录失败：{err}"))?;
    let meta = std::fs::symlink_metadata(staging_dir)
        .map_err(|err| format!("校验更新暂存目录失败：{err}"))?;
    if meta.file_type().is_symlink() || !meta.is_dir() {
        return Err("更新暂存目录异常（拒绝符号链接或非目录路径），已中止安装".to_string());
    }
    let seq = STAGED_INSTALLER_SEQ.fetch_add(1, Ordering::Relaxed);
    let installer_path = staging_dir.join(format!(
        "{STAGED_INSTALLER_PREFIX}{}-{seq}-{asset_name}",
        std::process::id()
    ));
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&installer_path)
        .map_err(|err| format!("创建暂存安装程序失败：{err}"))?;
    if let Err(err) = file.write_all(bytes).and_then(|()| file.sync_all()) {
        drop(file);
        let _ = std::fs::remove_file(&installer_path);
        return Err(format!("写入临时安装程序失败：{err}"));
    }
    Ok(installer_path)
}

pub(crate) fn elevated_launch_powershell_command(is_msi: bool) -> &'static str {
    if is_msi {
        "Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', $env:MIJIA_INSTALLER_PATH) -Verb RunAs -ErrorAction Stop"
    } else {
        "Start-Process -FilePath $env:MIJIA_INSTALLER_PATH -Verb RunAs -ErrorAction Stop"
    }
}

pub(crate) fn launch_installer(installer_path: &std::path::Path) -> Result<(), String> {
    let is_msi = installer_path
        .extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case("msi"));
    let mut cmd = if is_msi {
        let mut c = std::process::Command::new("msiexec");
        c.arg("/i").arg(installer_path);
        c
    } else {
        std::process::Command::new(installer_path)
    };
    match cmd.spawn() {
        Ok(mut child) => {
            std::thread::sleep(Duration::from_millis(250));
            if let Ok(Some(status)) = child.try_wait() {
                if !status.success() {
                    return Err(format!("安装程序未能正常启动（退出码 {:?}）", status.code()));
                }
            }
            Ok(())
        }
        Err(err) if err.raw_os_error() == Some(740) => {
            // ERROR_ELEVATION_REQUIRED (740): invoke ShellExecute with -Verb RunAs so UAC prompts
            // and wait for Start-Process to finish spawning the elevated installer (or fail if declined).
            let status = std::process::Command::new("powershell")
                .args([
                    "-NoProfile",
                    "-NonInteractive",
                    "-WindowStyle",
                    "Hidden",
                    "-Command",
                    elevated_launch_powershell_command(is_msi),
                ])
                .env("MIJIA_INSTALLER_PATH", installer_path)
                .status()
                .map_err(|e| format!("启动安装程序失败：{e}"))?;
            if !status.success() {
                return Err(format!(
                    "启动安装程序失败（未获管理员授权或启动被取消，退出码 {:?}）",
                    status.code()
                ));
            }
            Ok(())
        }
        Err(err) => Err(format!("启动安装程序失败：{err}")),
    }
}

#[tauri::command]
pub(crate) async fn install_update(app: AppHandle, assets: Vec<InstallerAssetPayload>) -> Result<bool, String> {
    // No matching official asset means manual download. Preserve the signed
    // manifest, minimum-version and hash checks for the chosen asset below.
    let format = tauri::async_runtime::spawn_blocking(detect_install_format)
        .await
        .map_err(|err| format!("无法读取当前安装格式：{err}"))?;
    let Some(asset) = format.and_then(|format| installer_for_format(&assets, format)) else {
        return Ok(false);
    };
    let pair = update_manifest::release_pair(&asset.name, &asset.download_url, &asset.manifest_url)?;
    let running_version = app.package_info().version.to_string();

    let client = reqwest::Client::builder()
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            if attempt.previous().len() >= 5 {
                return attempt.stop();
            }
            if release_asset_redirect_allowed(attempt.url()) {
                attempt.follow()
            } else {
                attempt.stop()
            }
        }))
        .connect_timeout(UPDATE_HTTP_CONNECT_TIMEOUT)
        .user_agent("MenuBarHome-Windows")
        .build()
        .map_err(|err| format!("无法初始化下载客户端：{err}"))?;

    let manifest_resp = tokio::time::timeout(
        UPDATE_METADATA_TIMEOUT,
        client.get(pair.manifest_url.clone()).send(),
    )
    .await
    .map_err(|_| "下载更新清单超时".to_string())?
    .map_err(|err| format!("下载更新清单失败：{err}"))?;
    if !manifest_resp.status().is_success() {
        return Err(format!(
            "下载更新清单失败（HTTP {}）",
            manifest_resp.status().as_u16()
        ));
    }
    let manifest_bytes = tokio::time::timeout(
        UPDATE_METADATA_TIMEOUT,
        read_bounded_update_metadata(manifest_resp, MAX_RELEASE_FILE_BYTES, "更新清单"),
    )
    .await
    .map_err(|_| "读取更新清单超时".to_string())??;

    let sig_resp = tokio::time::timeout(
        UPDATE_METADATA_TIMEOUT,
        client.get(pair.signature_url.clone()).send(),
    )
    .await
    .map_err(|_| "下载 Ed25519 更新签名超时".to_string())?
    .map_err(|err| format!("下载 Ed25519 更新签名失败：{err}"))?;
    if sig_resp.status().as_u16() == 404 {
        return Err("更新包缺少 Ed25519 数字签名（.update.json.ed25519.sig），已中止安装".to_string());
    }
    if !sig_resp.status().is_success() {
        return Err(format!(
            "下载 Ed25519 更新签名失败（HTTP {}）",
            sig_resp.status().as_u16()
        ));
    }
    let sig_bytes = tokio::time::timeout(
        UPDATE_METADATA_TIMEOUT,
        read_bounded_update_metadata(sig_resp, MAX_RELEASE_FILE_BYTES, "Ed25519 更新签名"),
    )
    .await
    .map_err(|_| "读取 Ed25519 更新签名超时".to_string())??;
    let sig_text = String::from_utf8(sig_bytes)
        .map_err(|err| format!("读取 Ed25519 更新签名失败：{err}"))?;

    let mut response = tokio::time::timeout(
        UPDATE_METADATA_TIMEOUT,
        client.get(pair.installer_url.clone()).send(),
    )
    .await
    .map_err(|_| "连接更新安装包下载地址超时".to_string())?
    .map_err(|err| format!("下载更新安装包失败：{err}"))?;
    if !response.status().is_success() {
        return Err(format!("下载更新安装包失败（HTTP {}）", response.status().as_u16()));
    }
    let reported_total = response.content_length().unwrap_or(asset.size_bytes);
    let mut bytes = Vec::with_capacity(
        usize::try_from(reported_total)
            .unwrap_or(0)
            .min(64 * 1024 * 1024),
    );
    let started_at = std::time::Instant::now();
    let mut last_emit_at: Option<std::time::Instant> = None;
    while let Some(chunk) = tokio::time::timeout(UPDATE_DOWNLOAD_IDLE_TIMEOUT, response.chunk())
        .await
        .map_err(|_| "下载更新安装包空闲超时（60 秒未收到数据），请检查网络后重试".to_string())?
        .map_err(|err| format!("读取更新安装包数据失败：{err}"))?
    {
        if bytes.len().saturating_add(chunk.len()) > MAX_INSTALLER_DOWNLOAD_BYTES {
            return Err("更新安装包体积超出安全上限，已中止下载".to_string());
        }
        bytes.extend_from_slice(&chunk);
        let downloaded = bytes.len() as u64;
        let now = std::time::Instant::now();
        let should_emit = last_emit_at
            .map(|prev| now.duration_since(prev) >= Duration::from_millis(80))
            .unwrap_or(true)
            || (reported_total > 0 && downloaded >= reported_total);
        if should_emit {
            emit_update_progress(
                &app,
                &build_update_progress_payload(
                    downloaded,
                    reported_total,
                    now.duration_since(started_at).as_secs_f64(),
                ),
            );
            last_emit_at = Some(now);
        }
    }
    if !bytes.is_empty() {
        let downloaded = bytes.len() as u64;
        emit_update_progress(
            &app,
            &build_update_progress_payload(
                downloaded,
                reported_total.max(downloaded),
                started_at.elapsed().as_secs_f64(),
            ),
        );
    }

    let trusted_public_keys = update_signing_public_keys();
    update_manifest::accept_update_manifest(
        &manifest_bytes,
        &sig_text,
        &trusted_public_keys,
        &pair.version,
        &running_version,
        &asset.name,
        &bytes,
    )
    .map_err(update_manifest::accept_failure_message)?;

    sweep_stale_update_installers();
    let staging_dir = update_staging_dir();
    let installer_path = write_staged_installer_in_dir(&staging_dir, &asset.name, &bytes)?;

    if let Err(err) = launch_installer(&installer_path) {
        let _ = std::fs::remove_file(&installer_path);
        return Err(err);
    }

    let app_for_exit = app.clone();
    std::thread::spawn(move || {
        std::thread::sleep(Duration::from_millis(150));
        shutdown_ha_camera_proxy();
        app_for_exit.exit(0);
    });
    Ok(true)
}

#[cfg(test)]
mod installer_format_tests {
    use super::*;

    fn asset(name: &str) -> InstallerAssetPayload {
        InstallerAssetPayload {
            name: name.to_string(),
            download_url: String::new(),
            size_bytes: 0,
            manifest_url: String::new(),
        }
    }

    #[test]
    fn only_a_single_matching_installer_is_accepted() {
        let exe = asset("MenuBarHome-1.5.2-windows-x64-setup.exe");
        let msi = asset("MenuBarHome-1.5.2-windows-x64.msi");
        let assets = [exe.clone(), msi.clone()];
        assert_eq!(
            installer_for_format(&assets, InstallFormat::Msi).unwrap().name,
            msi.name,
        );
        assert_eq!(
            installer_for_format(&assets, InstallFormat::Exe).unwrap().name,
            exe.name,
        );
        assert!(installer_for_format(&[exe.clone()], InstallFormat::Msi).is_none());
        assert!(installer_for_format(&[exe.clone(), exe], InstallFormat::Exe).is_none());
        assert!(installer_for_format(&[msi], InstallFormat::Exe).is_none());
    }

    #[test]
    fn only_records_for_this_executable_are_used() {
        let dir = r"C:\Apps\MenuBarHome";
        let uninstall = r"C:\Apps\MenuBarHome\uninstall.exe";
        assert_eq!(
            registered_install_format(
                "MenuBarHome", "MenuBarHome", r#""c:\apps\MenuBarHome""#, false,
                dir, uninstall, r#""C:\Apps\MenuBarHome\uninstall.exe""#,
            ),
            Some(InstallFormat::Exe),
        );
        assert_eq!(
            registered_install_format(
                "{product-code}", "MenuBarHome", r"C:\Apps\MenuBarHome\", true,
                dir, "", "msiexec.exe",
            ),
            Some(InstallFormat::Msi),
        );
        assert_eq!(
            registered_install_format(
                "{product-code}", "MenuBarHome", r"C:\Program Files\MenuBarHome\", true,
                dir, uninstall, "msiexec.exe",
            ),
            None,
        );
        assert_eq!(
            registered_install_format("MenuBarHome", "MenuBarHome", dir, false, dir, "", ""),
            None,
        );
        assert_eq!(
            registered_install_format("Other", "Not MenuBarHome", dir, true, dir, "", ""),
            None,
        );
    }

    #[test]
    fn ambiguous_or_unregistered_formats_never_select_an_asset() {
        assert_eq!(unique_install_format([]), None);
        assert_eq!(unique_install_format([InstallFormat::Msi, InstallFormat::Exe]), None);
        assert_eq!(
            unique_install_format([InstallFormat::Exe, InstallFormat::Exe]),
            Some(InstallFormat::Exe),
        );
    }
}

#[tauri::command]
pub(crate) fn set_update_available(app: AppHandle, version: Option<String>) -> Result<(), String> {
    let shortcut_label = {
        let mut guard = TRAY_AND_HOTKEY_STATE
            .write()
            .map_err(|_| "托盘状态不可用".to_string())?;
        guard.update_version = version.clone();
        guard.shortcut_label.clone()
    };
    let tray = app
        .tray_by_id("main-tray")
        .ok_or_else(|| "托盘尚未就绪".to_string())?;
    let menu = build_tray_menu(&app, shortcut_label.as_deref(), version.as_deref())
        .map_err(|error| error.to_string())?;
    tray.set_menu(Some(menu)).map_err(|error| error.to_string())
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct UpdateProgressPayload {
    pub(crate) downloaded_bytes: u64,
    pub(crate) total_bytes: u64,
    pub(crate) bytes_per_sec: u64,
}

pub(crate) fn build_update_progress_payload(
    downloaded_bytes: u64,
    total_bytes: u64,
    elapsed_secs: f64,
) -> UpdateProgressPayload {
    let bytes_per_sec = if downloaded_bytes > 0 && elapsed_secs >= 0.005 {
        ((downloaded_bytes as f64) / elapsed_secs).round() as u64
    } else {
        0
    };
    UpdateProgressPayload {
        downloaded_bytes,
        total_bytes,
        bytes_per_sec,
    }
}

fn update_progress_target_labels() -> [&'static str; 2] {
    ["main", "settings"]
}

fn emit_update_progress(app: &AppHandle, payload: &UpdateProgressPayload) {
    if let Ok(json) = serde_json::to_string(payload) {
        let labels = update_progress_target_labels();
        dispatch_webview_custom_event(app, &labels, "menumijia:update-progress", Some(&json));
    }
}

#[cfg(test)]
mod update_progress_tests {
    use super::*;

    fn read_metadata_fixture(raw_response: &[u8], max_bytes: usize) -> Result<Vec<u8>, String> {
        use std::io::{Read, Write};

        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind metadata fixture");
        let addr = listener.local_addr().expect("metadata fixture address");
        let raw_response = raw_response.to_vec();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept metadata request");
            stream
                .set_read_timeout(Some(Duration::from_secs(5)))
                .expect("set fixture read timeout");
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") {
                let mut byte = [0];
                stream.read_exact(&mut byte).expect("read metadata request");
                request.push(byte[0]);
            }
            stream.write_all(&raw_response).expect("write metadata response");
        });
        let result = tauri::async_runtime::block_on(async {
            let response = reqwest::Client::builder()
                .no_proxy()
                .timeout(Duration::from_secs(5))
                .build()
                .expect("build metadata fixture client")
                .get(format!("http://{addr}"))
                .send()
                .await
                .expect("receive metadata fixture headers");
            read_bounded_update_metadata(response, max_bytes, "测试更新文件").await
        });
        server.join().expect("metadata fixture server");
        result
    }

    #[test]
    fn bounded_metadata_rejects_declared_oversize_before_reading_body() {
        let err = read_metadata_fixture(
            b"HTTP/1.1 200 OK\r\nContent-Length: 9\r\nConnection: close\r\n\r\n",
            8,
        )
        .expect_err("oversize header must reject even when no body arrives");
        assert_eq!(err, "测试更新文件体积超出安全上限，已中止下载");
    }

    #[test]
    fn bounded_metadata_accepts_exact_limit_and_empty_body() {
        for response in [
            &b"HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n12345678"[..],
            &b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n12345678"[..],
            &b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\n123\r\n5\r\n45678\r\n0\r\n\r\n"[..],
        ] {
            assert_eq!(read_metadata_fixture(response, 8).unwrap(), b"12345678");
        }
        assert!(read_metadata_fixture(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", 8)
            .unwrap()
            .is_empty());
    }

    #[test]
    fn bounded_metadata_rejects_streamed_oversize_without_content_length() {
        for response in [
            &b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n123456789"[..],
            &b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n1234\r\n5\r\n56789\r\n0\r\n\r\n"[..],
        ] {
            assert_eq!(
                read_metadata_fixture(response, 8).unwrap_err(),
                "测试更新文件体积超出安全上限，已中止下载"
            );
        }
    }

    #[test]
    fn bounded_metadata_propagates_truncated_body_error() {
        let err = read_metadata_fixture(
            b"HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\n1234",
            8,
        )
        .expect_err("truncated metadata must not be accepted");
        assert!(err.starts_with("读取测试更新文件失败："), "{err}");
    }

    #[test]
    fn update_progress_payload_serializes_camel_case_and_computes_throughput() {
        let initial = build_update_progress_payload(65_536, 1_048_576, 0.0);
        assert_eq!(initial.bytes_per_sec, 0);

        let mid = build_update_progress_payload(524_288, 1_048_576, 0.5);
        assert_eq!(mid.bytes_per_sec, 1_048_576);
        let json = serde_json::to_value(&mid).expect("serialize progress payload");
        assert_eq!(json["downloadedBytes"], 524_288);
        assert_eq!(json["totalBytes"], 1_048_576);
        assert_eq!(json["bytesPerSec"], 1_048_576);
    }

    #[test]
    fn staged_installer_writes_with_create_new_and_sweeps_stale_files() {
        let root = std::env::temp_dir().join(format!(
            "menubarmijia-update-stage-test-{}-{}",
            std::process::id(),
            STAGED_INSTALLER_SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        let _ = std::fs::remove_dir_all(&root);
        let staged = write_staged_installer_in_dir(
            &root,
            "MenuBarHome-1.2.5-windows-x64-setup.exe",
            b"verified-installer-bytes",
        )
        .expect("write staged installer");
        assert_eq!(
            std::fs::read(&staged).expect("read staged installer"),
            b"verified-installer-bytes"
        );
        let keep_file = root.join("unrelated.txt");
        std::fs::write(&keep_file, b"keep").expect("write unrelated file");
        sweep_stale_installers_in_dir(&root);
        assert!(!staged.exists());
        assert!(keep_file.exists());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn validated_release_url_accepts_releases_and_feedback_issue_new_only() {
        assert!(validated_release_url(
            "https://github.com/jryang2026-code/MenuBarHome/releases/tag/v1.2.5"
        )
        .is_ok());
        assert!(validated_release_url(
            "https://github.com/jryang2026-code/MenuBarHome/issues/new?title=test"
        )
        .is_ok());
        assert!(validated_release_url(
            "http://github.com/jryang2026-code/MenuBarHome/issues/new"
        )
        .is_err());
        assert!(validated_release_url(
            "https://github.com/jryang2026-code/MenuBarHome/issues/123"
        )
        .is_err());
        assert!(validated_release_url(
            "https://evil.example.com/jryang2026-code/MenuBarHome/releases"
        )
        .is_err());
    }

    #[test]
    fn update_progress_targets_both_main_and_settings_windows() {
        assert_eq!(update_progress_target_labels(), ["main", "settings"]);
    }
}


