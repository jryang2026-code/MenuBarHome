//! System sleep/wake, console display power, and unbiased awake-clock bridge for Windows.
//!
//! `PowerRegisterSuspendResumeNotification` and
//! `PowerSettingRegisterNotification(GUID_CONSOLE_DISPLAY_STATE)` are registered as
//! `DEVICE_NOTIFY_CALLBACK` recipients so the callback runs on a power-manager thread without
//! touching Tauri's window message loop. On system resume it notifies `network_monitor.rs` so the
//! Home Assistant WebSocket and miIO LAN sessions recover immediately, and forwards `menumijia:`
//! DOM events to the panel webview.

use std::sync::atomic::{AtomicBool, Ordering};
use tauri::{AppHandle, Manager};

const SYSTEM_SLEEP_SCRIPT: &str =
    "window.dispatchEvent(new CustomEvent('menumijia:system-sleep'))";
const SYSTEM_WAKE_SCRIPT: &str = "window.dispatchEvent(new CustomEvent('menumijia:system-wake'))";
const DISPLAY_OFF_SCRIPT: &str =
    "window.dispatchEvent(new CustomEvent('menumijia:display-power',{detail:{asleep:true}}))";
const DISPLAY_ON_SCRIPT: &str =
    "window.dispatchEvent(new CustomEvent('menumijia:display-power',{detail:{asleep:false}}))";

#[tauri::command]
pub(crate) fn awake_time_ms() -> Option<u64> {
    #[cfg(windows)]
    {
        use windows_sys::Win32::System::WindowsProgramming::QueryUnbiasedInterruptTime;
        let mut ticks = 0;
        // The API writes one u64 of 100-nanosecond ticks and excludes suspend/hibernation.
        let ok = unsafe { QueryUnbiasedInterruptTime(&mut ticks) } != 0;
        unbiased_ticks_to_ms(ok, ticks)
    }
    #[cfg(not(windows))]
    None
}

#[cfg(any(windows, test))]
fn unbiased_ticks_to_ms(ok: bool, ticks: u64) -> Option<u64> {
    ok.then_some(ticks / 10_000)
}

struct PowerNotifyContext {
    app: AppHandle,
}

static POWER_NOTIFICATIONS_INSTALLED: AtomicBool = AtomicBool::new(false);

fn is_console_display_state(setting: &windows_sys::core::GUID) -> bool {
    use windows_sys::Win32::System::SystemServices::GUID_CONSOLE_DISPLAY_STATE;
    // `windows_sys::core::GUID` only derives Copy/Clone, so compare the fields.
    setting.data1 == GUID_CONSOLE_DISPLAY_STATE.data1
        && setting.data2 == GUID_CONSOLE_DISPLAY_STATE.data2
        && setting.data3 == GUID_CONSOLE_DISPLAY_STATE.data3
        && setting.data4 == GUID_CONSOLE_DISPLAY_STATE.data4
}

fn emit_to_panel(app: &AppHandle, script: &str) {
    if let Some(window) = app.get_webview_window("main") {
        let _ = window.eval(script);
    }
}

unsafe extern "system" fn on_power_broadcast(
    context: *const core::ffi::c_void,
    kind: u32,
    setting: *const core::ffi::c_void,
) -> u32 {
    use windows_sys::Win32::System::Power::POWERBROADCAST_SETTING;
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        PBT_APMRESUMEAUTOMATIC, PBT_APMRESUMESUSPEND, PBT_APMSUSPEND, PBT_POWERSETTINGCHANGE,
    };

    let Some(context) = (unsafe { (context as *const PowerNotifyContext).as_ref() }) else {
        return 0;
    };
    match kind {
        PBT_APMSUSPEND => {
            context
                .app
                .state::<crate::home_assistant::HaConnections>()
                .set_power_suspended(true);
            emit_to_panel(&context.app, SYSTEM_SLEEP_SCRIPT);
        }
        PBT_APMRESUMEAUTOMATIC | PBT_APMRESUMESUSPEND => {
            context
                .app
                .state::<crate::home_assistant::HaConnections>()
                .set_power_suspended(false);
            crate::network_monitor::notify_system_resume(&context.app);
            emit_to_panel(&context.app, SYSTEM_WAKE_SCRIPT);
        }
        PBT_POWERSETTINGCHANGE if !setting.is_null() => {
            let broadcast = unsafe { &*(setting as *const POWERBROADCAST_SETTING) };
            if broadcast.DataLength >= 1 && is_console_display_state(&broadcast.PowerSetting) {
                // 0 = off, 1 = on, 2 = dimmed; a dimmed display is still awake.
                let asleep = broadcast.Data[0] == 0;
                context
                    .app
                    .state::<crate::home_assistant::HaConnections>()
                    .set_power_suspended(asleep);
                let script = if asleep {
                    DISPLAY_OFF_SCRIPT
                } else {
                    DISPLAY_ON_SCRIPT
                };
                emit_to_panel(&context.app, script);
            }
        }
        _ => {}
    }
    0
}

/// Registers the suspend/resume and console-display callbacks once per process.
///
/// Both take a `DEVICE_NOTIFY_CALLBACK` recipient, so no window handle or `SetWindowSubclass` is
/// needed and the Tauri message loop stays untouched. The returned flag says whether both
/// registrations succeeded; the parameter block is intentionally leaked because Windows keeps
/// reading it for the lifetime of the registration.
pub(crate) fn install_power_notifications(app: AppHandle) -> bool {
    use windows_sys::Win32::Foundation::{HANDLE, WIN32_ERROR};
    use windows_sys::Win32::System::Power::{
        PowerRegisterSuspendResumeNotification, PowerSettingRegisterNotification,
        DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS,
    };
    use windows_sys::Win32::System::SystemServices::GUID_CONSOLE_DISPLAY_STATE;
    use windows_sys::Win32::UI::WindowsAndMessaging::DEVICE_NOTIFY_CALLBACK;

    if POWER_NOTIFICATIONS_INSTALLED.swap(true, Ordering::SeqCst) {
        return true;
    }
    let params: &'static DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS =
        Box::leak(Box::new(DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS {
            Callback: Some(on_power_broadcast),
            Context: Box::into_raw(Box::new(PowerNotifyContext { app })).cast(),
        }));
    let recipient: HANDLE = (params as *const DEVICE_NOTIFY_SUBSCRIBE_PARAMETERS) as HANDLE;
    // The powrprof registrations hand back an opaque `HPOWERNOTIFY`; both are process-lifetime
    // registrations, so the handles are only kept alive for the call itself.
    let mut suspend_handle: *mut core::ffi::c_void = std::ptr::null_mut();
    let suspend_status: WIN32_ERROR = unsafe {
        PowerRegisterSuspendResumeNotification(
            DEVICE_NOTIFY_CALLBACK,
            recipient,
            &mut suspend_handle,
        )
    };
    let mut display_handle: *mut core::ffi::c_void = std::ptr::null_mut();
    let display_status: WIN32_ERROR = unsafe {
        PowerSettingRegisterNotification(
            &GUID_CONSOLE_DISPLAY_STATE,
            DEVICE_NOTIFY_CALLBACK,
            recipient,
            &mut display_handle,
        )
    };
    suspend_status == 0 && display_status == 0
}

#[cfg(test)]
mod tests {
    #[test]
    fn converts_awake_ticks_to_whole_milliseconds() {
        assert_eq!(super::unbiased_ticks_to_ms(true, 150_009_999), Some(15_000));
        assert_eq!(super::unbiased_ticks_to_ms(false, 0), None);
    }
}
