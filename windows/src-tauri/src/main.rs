#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod home_assistant;
mod ha_discovery;
mod ha_camera_proxy;
mod single_instance;
mod canonical_registry;
mod desktop_shell;
mod credentials;
mod miio;
mod miio_crypto;
mod network;
mod network_monitor;
mod placement;
mod system_events;
mod update;
mod webview_lifecycle;
mod wifi;
mod win_theme;
mod window;
mod update_manifest;
use ha_camera_proxy::{shutdown_ha_camera_proxy, start_ha_camera_proxy, stop_ha_camera_proxy};
use single_instance::*;
use credentials::*;
use desktop_shell::*;
use ha_discovery::{cancel_ha_discovery, discover_home_assistant, HaDiscoveryState};
use home_assistant::{ha_execute, ha_http, ha_media_artwork, ha_set_connection, ha_snapshot, HaConnections};
use miio::{
    miio_call_action, miio_discover, miio_get_props, miio_handshake, miio_set_props,
    miio_shutdown, MiIOState,
};
use network::*;
use placement::{
    drag_settle_finished, fit_panel_height, key_state_is_down, move_is_user_driven,
    move_suppression_deadline, place, primary_button_virtual_key, resized_top, taskbar_edge,
    PanelAnchor, PanelPlacement, PlacementInput, Rect, TaskbarEdge, DRAG_SETTLE_MS,
};
use system_events::*;
use update::*;
use wifi::wifi_current;
use window::*;

#[cfg(test)]
static ORIGIN_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

use reqwest::header::{HeaderMap, HeaderName, HeaderValue};
use ring::digest::{digest, SHA256};
use ring::rand::{SecureRandom, SystemRandom};
use ring::signature::{UnparsedPublicKey, ED25519};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::str::FromStr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{LazyLock, RwLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tauri::{
    menu::{Menu, MenuBuilder},
    tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent},
    AppHandle, Manager, Monitor, PhysicalPosition, PhysicalSize, WebviewWindow, WindowEvent,
};
use tauri_plugin_global_shortcut::{Code, GlobalShortcutExt, Modifiers, Shortcut, ShortcutState};

#[cfg(target_os = "windows")]
use std::os::windows::process::CommandExt;

/// Keeps spawned Windows helper commands from flashing a console window.
#[cfg(target_os = "windows")]
const CREATE_NO_WINDOW: u32 = 0x0800_0000;

struct TrayAndHotkeyState {
    active_shortcut: Option<Shortcut>,
    shortcut_label: Option<String>,
    custom_shortcuts: Vec<(Shortcut, String)>,
    update_version: Option<String>,
    live_summary: Option<String>,
}

static TRAY_AND_HOTKEY_STATE: LazyLock<RwLock<TrayAndHotkeyState>> = LazyLock::new(|| {
    RwLock::new(TrayAndHotkeyState {
        active_shortcut: None,
        shortcut_label: Some("Alt+M".to_string()),
        custom_shortcuts: Vec::new(),
        update_version: None,
        live_summary: None,
    })
});

#[derive(Debug, Clone, Deserialize)]
struct CustomHotkeyRegistration {
    id: String,
    shortcut: String,
}

const MAX_CUSTOM_GLOBAL_SHORTCUTS: usize = 8;

fn custom_hotkey_dispatch_script(binding_id: &str) -> Option<String> {
    let id_json = serde_json::to_string(binding_id).ok()?;
    Some(format!(
        "window.dispatchEvent(new CustomEvent('menumijia:custom-hotkey', {{ detail: {{ id: {id_json} }} }}))"
    ))
}

fn is_standalone_function_key(code: Code) -> bool {
    matches!(
        code,
        Code::F1
            | Code::F2
            | Code::F3
            | Code::F4
            | Code::F5
            | Code::F6
            | Code::F7
            | Code::F8
            | Code::F9
            | Code::F10
            | Code::F11
            | Code::F12
            | Code::F13
            | Code::F14
            | Code::F15
            | Code::F16
            | Code::F17
            | Code::F18
            | Code::F19
            | Code::F20
    )
}

/// Validates and parses a global shortcut string (#43).
/// Requires at least one modifier (`Ctrl`/`Alt`/`Shift`/`Super`) or a standalone `F1`–`F20` key.
fn parse_global_shortcut(raw: &str) -> Result<(Shortcut, String), String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("快捷键不能为空".to_string());
    }
    let shortcut = Shortcut::from_str(trimmed)
        .map_err(|_| format!("快捷键格式无效：{trimmed}"))?;
    if shortcut.mods.is_empty() && !is_standalone_function_key(shortcut.key) {
        return Err("快捷键需要包含 Ctrl / Alt / Shift / Win 修饰键，或使用 F1–F20".to_string());
    }
    Ok((shortcut, trimmed.to_string()))
}

/// Windows release page opened from the tray/update row (#39).
const RELEASE_PAGE_URL: &str = "https://github.com/jryang2026-code/MenuBarHome/releases/latest";

/// Offline Ed25519 public key (32-byte raw, base64) shared with `UpdateChecker.updateSigningPublicKeyBase64` (ADR-0005).
const UPDATE_SIGNING_PUBLIC_KEY_BASE64: &str = "rLwWXuP0sOZvgd/KusLTTmBXN9DAZ9EzPBNhFSn9yUo=";

/// Optional second key trusted during a rotation; empty when unused.
/// See `docs/security/update-signing-key-rotation.md`.
const UPDATE_SIGNING_OVERLAP_PUBLIC_KEY_BASE64: &str = "";


fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn tray_toggle_label(shortcut_label: Option<&str>) -> String {
    match shortcut_label.map(str::trim).filter(|s| !s.is_empty()) {
        Some(label) => format!("打开/隐藏控制中心 ({label})"),
        None => "打开/隐藏控制中心".to_string(),
    }
}

/// Rebuilds the tray menu, adding the "有新版本" entry only when a release is known (#39)
/// and showing the active global shortcut when enabled (#43).
fn build_tray_menu(
    app: &AppHandle,
    shortcut_label: Option<&str>,
    update_version: Option<&str>,
) -> tauri::Result<Menu<tauri::Wry>> {
    let toggle_text = tray_toggle_label(shortcut_label);
    let mut builder = MenuBuilder::new(app)
        .text("toggle", toggle_text)
        .text("settings", "设置…");
    if let Some(version) = update_version {
        builder = builder.text("update", format!("有新版本 v{version}，点击查看"));
    }
    builder.text("quit", "退出 MenuBarHome").build()
}

fn refresh_tray_chrome(app: &AppHandle, shortcut_label: Option<&str>, update_version: Option<&str>) {
    if let Some(tray) = app.tray_by_id("main-tray") {
        let live_summary = TRAY_AND_HOTKEY_STATE.read().ok().and_then(|g| g.live_summary.clone());
        let _ = tray.set_tooltip(Some(format_tray_tooltip(shortcut_label, live_summary.as_deref())));
        if let Ok(menu) = build_tray_menu(app, shortcut_label, update_version) {
            let _ = tray.set_menu(Some(menu));
        }
    }
}

/// Applies the user's global shortcut preference (#43), adhering to Coding Standard #3:
/// disabling immediately unregisters the system-wide hotkey; enabling or changing unregisters
/// any previous hotkey before registering the new one and surfaces conflicts as `Err`.
#[tauri::command]
fn set_global_shortcut(app: AppHandle, enabled: bool, shortcut: String) -> Result<(), String> {
    let (old_shortcut, update_version) = {
        let guard = TRAY_AND_HOTKEY_STATE
            .read()
            .map_err(|_| "快捷键状态不可用".to_string())?;
        (guard.active_shortcut, guard.update_version.clone())
    };

    if !enabled {
        if let Some(old) = old_shortcut {
            let _ = app.global_shortcut().unregister(old);
        }
        if let Ok(mut guard) = TRAY_AND_HOTKEY_STATE.write() {
            guard.active_shortcut = None;
            guard.shortcut_label = None;
        }
        refresh_tray_chrome(&app, None, update_version.as_deref());
        return Ok(());
    }

    let (parsed, label) = parse_global_shortcut(&shortcut)?;
    if old_shortcut == Some(parsed) && app.global_shortcut().is_registered(parsed) {
        if let Ok(mut guard) = TRAY_AND_HOTKEY_STATE.write() {
            guard.shortcut_label = Some(label.clone());
        }
        refresh_tray_chrome(&app, Some(&label), update_version.as_deref());
        return Ok(());
    }

    if let Some(old) = old_shortcut {
        let _ = app.global_shortcut().unregister(old);
    }

    if let Err(err) = app.global_shortcut().register(parsed) {
        if let Ok(mut guard) = TRAY_AND_HOTKEY_STATE.write() {
            guard.active_shortcut = None;
            guard.shortcut_label = None;
        }
        refresh_tray_chrome(&app, None, update_version.as_deref());
        return Err(format!("这个组合已被其他应用占用或无法注册（{err}），换一个再试。"));
    }

    if let Ok(mut guard) = TRAY_AND_HOTKEY_STATE.write() {
        guard.active_shortcut = Some(parsed);
        guard.shortcut_label = Some(label.clone());
    }
    refresh_tray_chrome(&app, Some(&label), update_version.as_deref());
    Ok(())
}

/// Registers per-device / per-scene global hotkeys (P1-6), keeping the panel toggle shortcut
/// untouched and returning a map of `binding_id -> error` for any shortcut that could not register.
#[tauri::command]
fn set_custom_global_shortcuts(
    app: AppHandle,
    bindings: Vec<CustomHotkeyRegistration>,
) -> Result<HashMap<String, String>, String> {
    let (panel_shortcut, previous_custom) = {
        let guard = TRAY_AND_HOTKEY_STATE
            .read()
            .map_err(|_| "快捷键状态不可用".to_string())?;
        (guard.active_shortcut, guard.custom_shortcuts.clone())
    };

    for (old, _) in previous_custom {
        if panel_shortcut != Some(old) {
            let _ = app.global_shortcut().unregister(old);
        }
    }

    let mut registered: Vec<(Shortcut, String)> = Vec::new();
    let mut errors: HashMap<String, String> = HashMap::new();
    let mut seen: HashSet<Shortcut> = HashSet::new();

    for item in bindings.into_iter().take(MAX_CUSTOM_GLOBAL_SHORTCUTS) {
        let id = item.id.trim().to_string();
        if id.is_empty() {
            continue;
        }
        let parsed = match parse_global_shortcut(&item.shortcut) {
            Ok((shortcut, _)) => shortcut,
            Err(err) => {
                errors.insert(id, err);
                continue;
            }
        };
        if panel_shortcut == Some(parsed) {
            errors.insert(id, "与呼出面板的全局快捷键冲突，换一个组合。".to_string());
            continue;
        }
        if !seen.insert(parsed) {
            errors.insert(id, "与已有设备/场景热键重复，换一个组合。".to_string());
            continue;
        }
        if let Err(err) = app.global_shortcut().register(parsed) {
            errors.insert(id, format!("这个组合已被其他应用占用或无法注册（{err}），换一个再试。"));
            continue;
        }
        registered.push((parsed, id));
    }

    if let Ok(mut guard) = TRAY_AND_HOTKEY_STATE.write() {
        guard.custom_shortcuts = registered;
    }
    Ok(errors)
}

fn main() {
    try_forward_startup_url_and_exit();
    let default_shortcut = Shortcut::new(Some(Modifiers::ALT), Code::KeyM);
    if let Ok(mut guard) = TRAY_AND_HOTKEY_STATE.write() {
        guard.active_shortcut = Some(default_shortcut);
        guard.shortcut_label = Some("Alt+M".to_string());
    }

    tauri::Builder::default()
        .manage(HaConnections::default())
        .manage(HaDiscoveryState::default())
        .manage(MiIOState::default())
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_handler(move |app, shortcut, event| {
                    if event.state() != ShortcutState::Pressed {
                        return;
                    }
                    let matched_panel = TRAY_AND_HOTKEY_STATE
                        .read()
                        .ok()
                        .and_then(|guard| guard.active_shortcut)
                        .is_some_and(|active| &active == shortcut);
                    if matched_panel {
                        toggle_main_window(app, None, None, false);
                        return;
                    }
                    let matched_binding_id = TRAY_AND_HOTKEY_STATE
                        .read()
                        .ok()
                        .and_then(|guard| {
                            guard
                                .custom_shortcuts
                                .iter()
                                .find(|(s, _)| s == shortcut)
                                .map(|(_, id)| id.clone())
                        });
                    if let Some(binding_id) = matched_binding_id {
                        if let Some(script) = custom_hotkey_dispatch_script(&binding_id) {
                            if let Some(win) = app.get_webview_window("main") {
                                let _ = win.eval(&script);
                            }
                        }
                    }
                })
                .build(),
        )
        .invoke_handler(tauri::generate_handler![
            ha_set_connection,
            ha_http,
            ha_media_artwork,
            ha_snapshot,
            ha_execute,
            discover_home_assistant,
            cancel_ha_discovery,
            miio_handshake,
            miio_get_props,
            miio_set_props,
            miio_call_action,
            miio_discover,
            miio_shutdown,
            native_http,
            set_service_endpoints,
            secure_store_get,
            secure_store_set,
            secure_store_delete,
            secure_store_list_mi_account_slots,
            hide_panel,
            finish_hide_panel,
            quit_app,
            panel_is_visible,
            set_panel_height,
            set_panel_geometry,
            open_settings_window,
            close_settings_window,
            notify_settings_changed,
            set_pin_popover,
            panel_placement,
            set_panel_placement,
            start_panel_drag,
            set_update_available,
            set_global_shortcut,
            set_custom_global_shortcuts,
            set_launch_at_login,
            get_launch_at_login,
            get_env_var,
            is_workstation_locked,
            system_power_status,
            awake_time_ms,
            external_display_count,
            media_capture_status,
            focus_mode_status,
            set_system_event_watchers,
            wifi_current,
            set_tray_tooltip, send_desktop_notification,
            canonical_registry::load_canonical_registry,
            canonical_registry::save_canonical_registry,
            canonical_registry::clear_canonical_registry,
            drain_pending_open_urls,
            show_panel_for_url,
            open_release_page,
            install_update,
            start_ha_camera_proxy,
            stop_ha_camera_proxy,
            win_theme::win_theme_state,
            webview_lifecycle::panel_ready,
            webview_lifecycle::settings_keepalive
        ])
        .setup(move |app| {
            sweep_stale_update_installers();
            let initial_theme = win_theme::init_win_theme(app.handle().clone());
            let _ = install_power_notifications(app.handle().clone());
            let _ = network_monitor::install_network_monitor(app.handle().clone());
            start_single_instance_runtime(app.handle().clone());
            if let Some(path) = authorization_store_path() {
                if let Ok(mut guard) = EXTRA_ALLOWED_ORIGINS.write() {
                    *guard = read_origin_store(&path);
                }
            }
            let _ = app.global_shortcut().register(default_shortcut);
            load_panel_placement();
            if let Some(main_win) = app.get_webview_window("main") {
                apply_tool_window_style(&main_win);
                sync_main_window_chrome(&main_win, false);
                set_window_cloaked(&main_win, true);
                let _ = position_popover(&main_win, None, None);
                webview_lifecycle::schedule_panel_low_memory(app.handle());
                let app_for_events = app.handle().clone();
                let main_win_for_events = main_win.clone();
                main_win.on_window_event(move |event| match event {
                    WindowEvent::CloseRequested { api, .. } => {
                        api.prevent_close();
                        request_hide_panel(&app_for_events);
                    }
                    WindowEvent::Focused(false) => {
                        if !PIN_POPOVER.load(Ordering::SeqCst) {
                            note_panel_focus_loss();
                            request_hide_panel(&app_for_events);
                        }
                    }
                    WindowEvent::ScaleFactorChanged { scale_factor, .. } => {
                        reclamp_panel_for_scale_change(&main_win_for_events, *scale_factor);
                    }
                    // Drag-to-move: a header press hands over to the OS move loop, and the resulting
                    // moves snap to the nearest work-area corner once the drag settles (#204).
                    WindowEvent::Moved(_) => note_user_move(&app_for_events),
                    _ => {}
                });
            }

            let menu = build_tray_menu(app.handle(), Some("Alt+M"), None)?;

            let mut tray_builder = TrayIconBuilder::with_id("main-tray")
                .tooltip("MenuBarHome · 菜单栏米家 (Alt+M)")
                .menu(&menu)
                .show_menu_on_left_click(false)
                .on_menu_event(|app, event| match event.id.as_ref() {
                    "toggle" => toggle_main_window(app, None, None, false),
                    "settings" => {
                        let app_handle = app.clone();
                        tauri::async_runtime::spawn(async move {
                            let _ = open_settings_window(app_handle, None, None).await;
                        });
                    }
                    "update" => {
                        if app.get_webview_window("main").is_some() {
                            PIN_POPOVER.store(true, Ordering::SeqCst);
                            present_panel_for_user_and_eval(
                                app,
                                None,
                                Some("window.dispatchEvent(new CustomEvent('menumijia:open-update'))"),
                            );
                        } else if let Ok(url) = validated_release_url(RELEASE_PAGE_URL) {
                            open_url_in_browser(&url);
                        }
                    }
                    "quit" => {
                        shutdown_system_event_watchers();
                        shutdown_single_instance_runtime();
                        shutdown_ha_camera_proxy();
                        app.exit(0);
                    }
                    _ => {}
                })
                .on_tray_icon_event(|tray, event| match event {
                    TrayIconEvent::Enter { .. } => {
                        webview_lifecycle::warm_panel_on_tray_hover(tray.app_handle());
                    }
                    TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Down,
                        position,
                        rect,
                        ..
                    } => {
                        handle_tray_mouse_down(tray.app_handle(), Some(position), Some(rect));
                    }
                    TrayIconEvent::Click {
                        button: MouseButton::Left,
                        button_state: MouseButtonState::Up,
                        position,
                        rect,
                        ..
                    } => {
                        toggle_main_window(tray.app_handle(), Some(position), Some(rect), true);
                    }
                    _ => {}
                });

            if let Some(icon) = app.default_window_icon() {
                let adapted =
                    win_theme::adapt_tray_icon_rgba(icon.rgba(), initial_theme.system_uses_light_theme);
                let themed_icon =
                    tauri::image::Image::new_owned(adapted, icon.width(), icon.height());
                tray_builder = tray_builder.icon(themed_icon);
            }

            let _tray = tray_builder.build(app)?;
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("error while building MenuBarHome Windows application")
        .run(|app, event| {
            if matches!(event, tauri::RunEvent::Exit) {
                shutdown_system_event_watchers();
                shutdown_single_instance_runtime();
                shutdown_ha_camera_proxy();
            }
        });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn flyout_edge_follows_taskbar_when_auto_and_corner_when_pinned() {
        assert_eq!(flyout_edge_name(TaskbarEdge::Bottom, PanelAnchor::Auto), "bottom");
        assert_eq!(flyout_edge_name(TaskbarEdge::None, PanelAnchor::Auto), "bottom");
        assert_eq!(flyout_edge_name(TaskbarEdge::Top, PanelAnchor::Auto), "top");
        assert_eq!(flyout_edge_name(TaskbarEdge::Left, PanelAnchor::Auto), "left");
        assert_eq!(flyout_edge_name(TaskbarEdge::Right, PanelAnchor::Auto), "right");
        assert_eq!(flyout_edge_name(TaskbarEdge::Bottom, PanelAnchor::TopRight), "top");
        assert_eq!(flyout_edge_name(TaskbarEdge::Top, PanelAnchor::BottomLeft), "bottom");
        assert!(should_complete_hide(true, 4, 4));
        assert!(!should_complete_hide(false, 4, 4));
        assert!(!should_complete_hide(true, 5, 4));

        let mut vis = PanelVisibilityState::default();
        assert_eq!(vis.begin_present(), 1);
        assert_eq!(vis.begin_hide(false), None);
        let dismiss_seq = vis.begin_hide(true).expect("visible panel begins dismissal");
        assert_eq!(dismiss_seq, 2);
        assert_eq!(vis.begin_hide(true), None);
        // Reopening while the 200 ms fallback timer is in flight invalidates the pending hide.
        assert_eq!(vis.begin_present(), 3);
        assert!(!vis.complete_hide(dismiss_seq));
        let second_dismiss = vis.begin_hide(true).expect("reopened panel can dismiss again");
        assert!(vis.complete_hide(second_dismiss));
        assert!(!vis.complete_hide(second_dismiss));
        let aborted = vis.begin_hide(true).expect("starts hide before eval error");
        vis.abort_hide();
        assert!(!vis.complete_hide(aborted));

        let tray_pt = Some((1_780, 1_060));
        let tray_rect = Some(Rect::new(1_764, 1_044, 32, 32));
        let near_tray_pt = Some((1_783, 1_058));
        let desktop_pt = Some((620, 480));

        let mut tray = PanelVisibilityState::default();
        tray.note_tray_press_down(false, 1_000, tray_pt, tray_rect, 1.0);
        assert_eq!(tray.decide_tray_release(false, 1_060, tray_pt, tray_rect, 1.0), TrayToggleAction::Present);
        let _ = tray.begin_present();

        // Fast tray click while open: focus loss starts hide, release stays Noop, and an immediate
        // second click within 280 ms reopens cleanly instead of being swallowed.
        tray.note_focus_loss(2_000, near_tray_pt);
        let _ = tray.begin_hide(true);
        tray.note_tray_press_down(false, 2_005, tray_pt, tray_rect, 1.0);
        assert_eq!(tray.decide_tray_release(false, 2_060, tray_pt, tray_rect, 1.0), TrayToggleAction::Noop);
        tray.note_tray_press_down(false, 2_170, tray_pt, tray_rect, 1.0);
        assert_eq!(tray.decide_tray_release(false, 2_220, tray_pt, tray_rect, 1.0), TrayToggleAction::Present);
        let _ = tray.begin_present();

        // Slow cross-process tray notification (>65 ms after Focused(false)) on the tray icon
        // still recognizes the same click spatially and does not bounce the flyout back open.
        tray.note_focus_loss(2_500, near_tray_pt);
        let _ = tray.begin_hide(true);
        tray.note_tray_press_down(false, 2_640, tray_pt, tray_rect, 1.0);
        assert_eq!(tray.decide_tray_release(false, 2_690, tray_pt, tray_rect, 1.0), TrayToggleAction::Noop);
        let _ = tray.begin_present();

        // Slow >280 ms press-and-hold on tray while open must keep the panel closed on release,
        // even if the hide animation completed while the button was still held down.
        tray.note_focus_loss(3_000, near_tray_pt);
        let slow_seq = tray.begin_hide(true).expect("starts hide on slow tray hold");
        tray.note_tray_press_down(false, 3_005, tray_pt, tray_rect, 1.0);
        assert!(tray.complete_hide(slow_seq));
        assert_eq!(tray.decide_tray_release(false, 3_620, tray_pt, tray_rect, 1.0), TrayToggleAction::Noop);

        // Press-down arriving slightly before Focused(false) still dismisses cleanly without
        // poisoning the next click.
        let _ = tray.begin_present();
        tray.note_tray_press_down(true, 3_700, tray_pt, tray_rect, 1.0);
        tray.note_focus_loss(3_704, near_tray_pt);
        let _ = tray.begin_hide(true);
        assert_eq!(tray.decide_tray_release(false, 3_750, tray_pt, tray_rect, 1.0), TrayToggleAction::Noop);
        tray.note_tray_press_down(false, 3_840, tray_pt, tray_rect, 1.0);
        assert_eq!(tray.decide_tray_release(false, 3_890, tray_pt, tray_rect, 1.0), TrayToggleAction::Present);

        // Clicking the desktop outside the flyout — even 40 ms before clicking the tray icon —
        // must reopen the flyout, both mid-dismiss and right after complete_hide.
        let _ = tray.begin_present();
        tray.note_focus_loss(5_000, desktop_pt);
        let _ = tray.begin_hide(true);
        tray.note_tray_press_down(false, 5_040, tray_pt, tray_rect, 1.0);
        assert_eq!(tray.decide_tray_release(false, 5_085, tray_pt, tray_rect, 1.0), TrayToggleAction::Present);

        let _ = tray.begin_present();
        tray.note_focus_loss(6_000, desktop_pt);
        let desktop_hide = tray.begin_hide(true).expect("desktop click starts hide");
        assert!(tray.complete_hide(desktop_hide));
        tray.note_tray_press_down(false, 6_050, tray_pt, tray_rect, 1.0);
        assert_eq!(tray.decide_tray_release(false, 6_090, tray_pt, tray_rect, 1.0), TrayToggleAction::Present);

        // Cancelled tray press (Down on tray while open, dragged off without Up) must expire
        // instead of swallowing a subsequent Up-only tap later.
        let _ = tray.begin_present();
        tray.note_tray_press_down(true, 7_000, tray_pt, tray_rect, 1.0);
        tray.note_focus_loss(7_010, near_tray_pt);
        let drag_off_hide = tray.begin_hide(true).expect("drag-off press starts hide");
        assert!(tray.complete_hide(drag_off_hide));
        assert_eq!(tray.decide_tray_release(false, 12_500, tray_pt, tray_rect, 1.0), TrayToggleAction::Present);

        // Pinned popover stays open across focus loss and closes on tray release.
        let _ = tray.begin_present();
        tray.note_tray_press_down(true, 13_000, tray_pt, tray_rect, 1.0);
        assert_eq!(tray.decide_tray_release(true, 13_080, tray_pt, tray_rect, 1.0), TrayToggleAction::Hide);

        // Fallback timing branch when OS cursor coordinates are unavailable (`None`).
        let _ = tray.begin_present();
        tray.note_focus_loss(14_000, None);
        let _ = tray.begin_hide(true);
        tray.note_tray_press_down(false, 14_025, None, None, 1.0);
        assert_eq!(tray.decide_tray_release(false, 14_060, None, None, 1.0), TrayToggleAction::Noop);
        tray.note_tray_press_down(false, 14_150, None, None, 1.0);
        assert_eq!(tray.decide_tray_release(false, 14_190, None, None, 1.0), TrayToggleAction::Present);

        // Keyboard Escape requests focus return on hide completion, while mouse focus-loss
        // or regular hide paths leave focus untouched.
        let mut focus_vis = PanelVisibilityState::default();
        assert_eq!(focus_vis.begin_present(), 1);
        let esc_seq = focus_vis.begin_hide_with_focus(true, true).expect("esc hide starts");
        assert_eq!(focus_vis.complete_hide_with_focus(esc_seq), Some(true));

        let _ = focus_vis.begin_present();
        let esc_interrupted = focus_vis
            .begin_hide_with_focus(true, true)
            .expect("esc hide before mouse click outside");
        focus_vis.note_focus_loss(15_000, desktop_pt);
        assert_eq!(focus_vis.complete_hide_with_focus(esc_interrupted), Some(false));

        let _ = focus_vis.begin_present();
        let mouse_seq = focus_vis.begin_hide_with_focus(true, false).expect("non-esc hide");
        assert_eq!(focus_vis.complete_hide_with_focus(mouse_seq), Some(false));
    }

    fn extra(origins: &[&str]) -> HashSet<String> {
        origins
            .iter()
            .filter_map(|origin| normalize_extra_origin(origin))
            .collect()
    }

    fn allows(url: &str, origins: &[&str]) -> bool {
        let parsed = reqwest::Url::parse(url).expect("test URL");
        check_url_allowed(&parsed, &extra(origins)).is_ok()
    }

    #[test]
    fn allows_only_xiaomi_api_and_configured_origins() {
        assert!(allows("https://api.io.mi.com/app/home/device_list", &[]));
        assert!(allows("https://de.api.io.mi.com/app/home/device_list", &[]));
        assert!(allows(
            "https://account.xiaomi.com/longPolling/loginUrl",
            &[]
        ));
        assert!(allows("https://lp.account.xiaomi.com/lp/s?d=x", &[]));
        assert!(allows("https://miot-spec.org/miot-spec-v2/instance", &[]));
        assert!(allows(
            "https://api.deepseek.com/v1/chat/completions",
            &["https://api.deepseek.com"]
        ));
        assert!(allows("http://192.168.1.8:8123/api/", &["http://192.168.1.8:8123"]));

        assert!(!allows("https://evil.example/steal", &[]));
        assert!(!allows("https://api.io.mi.com.evil.example/app", &[]));
        assert!(!allows(
            "https://api.deepseek.com.evil.example/v1",
            &["https://api.deepseek.com"]
        ));
        assert!(!allows("file:///C:/Windows/win.ini", &[]));
    }

    #[test]
    fn built_in_services_reject_plaintext_and_alternate_ports() {
        assert!(!allows("http://api.io.mi.com/app/private", &[]));
        assert!(!allows("https://api.io.mi.com:8443/app/private", &[]));
        assert!(!allows("http://account.xiaomi.com/pass/serviceLogin", &[]));
        assert!(!allows("http://api.io.mi.com/app/private", &["http://api.io.mi.com"]));
        assert!(!allows("https://api.io.mi.com:8443/app/private", &["https://api.io.mi.com:8443"]));
    }

    #[test]
    fn configured_origins_keep_scheme_and_effective_port() {
        assert!(allows("https://api.deepseek.com/v1", &["https://api.deepseek.com:443"]));
        assert!(!allows("http://api.deepseek.com/v1", &["https://api.deepseek.com"]));
        assert!(!allows("https://api.deepseek.com:8443/v1", &["https://api.deepseek.com"]));
        assert!(allows("http://localhost:11434/api", &["http://localhost:11434"]));
        assert!(!allows("http://localhost:8123/api", &["http://localhost:11434"]));
        assert!(allows("http://[::1]:11434/api", &["http://[::1]:11434"]));
        assert!(!allows("https://user@api.io.mi.com/app", &[]));
    }

    #[test]
    fn normalizes_configured_origins_and_rejects_non_origins() {
        assert_eq!(normalize_extra_origin(" HTTPS://API.DeepSeek.com.:443/ "), Some("https://api.deepseek.com:443".to_string()));
        assert_eq!(normalize_extra_origin("http://[::1]:11434"), Some("http://[::1]:11434".to_string()));
        for invalid in ["api.deepseek.com", "https://evil.example/path", "https://evil.example?key=value", "https://evil.example#fragment", "https://user@evil.example", "file:///tmp/config", ""] {
            assert_eq!(normalize_extra_origin(invalid), None, "{invalid}");
        }
    }

    #[test]
    fn redirects_cannot_change_origin_even_to_another_allowed_origin() {
        let origins = extra(&["https://configured.example", "http://configured.example", "https://configured.example:8443"]);
        let original = reqwest::Url::parse("https://configured.example/start").unwrap();
        let original_origin = url_origin(&original).unwrap();
        assert!(redirect_allowed(&original_origin, &reqwest::Url::parse("https://configured.example:443/next").unwrap(), &origins));
        for target in ["http://configured.example/next", "https://configured.example:8443/next", "https://api.io.mi.com/app"] {
            assert!(!redirect_allowed(&original_origin, &reqwest::Url::parse(target).unwrap(), &origins), "{target}");
        }
    }

    #[test]
    fn credential_names_are_limited_to_known_entries() {
        assert_eq!(
            allowed_credential_name("mi_session").ok(),
            Some("mi_session")
        );
        assert_eq!(allowed_credential_name("ha_token").ok(), Some("ha_token"));
        assert_eq!(
            allowed_credential_name("assistant_api_key").ok(),
            Some("assistant_api_key")
        );
        assert_eq!(
            allowed_credential_name("assistant_api_key_openrouter").ok(),
            Some("assistant_api_key_openrouter")
        );
        assert!(allowed_credential_name("arbitrary_key").is_err());
        assert!(allowed_credential_name("assistant_api_key_").is_err());
        assert!(allowed_credential_name("assistant_api_key_a/b").is_err());
    }

    #[test]
    fn allows_the_public_github_release_api_only() {
        assert!(allows(
            "https://api.github.com/repos/jryang2026-code/MenuBarHome/releases/latest",
            &[]
        ));
        // The browser-facing host is opened through the OS, never proxied by native_http.
        assert!(!allows("https://github.com/jryang2026-code/MenuBarHome/releases", &[]));
        assert!(!allows("https://api.github.com.evil.example/latest", &[]));
    }

    #[test]
    fn installer_asset_payload_matches_the_windows_frontend_contract() {
        let raw = include_str!("../../tests/fixtures/windows-installer-asset.json");
        let payload: InstallerAssetPayload =
            serde_json::from_str(raw).expect("the Windows frontend installer payload must deserialize");
        assert_eq!(payload.name, "MenuBarHome-9.9.9-windows-x64-setup.exe");
        assert_eq!(
            payload.download_url,
            "https://github.com/jryang2026-code/MenuBarHome/releases/download/v9.9.9/MenuBarHome-9.9.9-windows-x64-setup.exe"
        );
        assert_eq!(payload.size_bytes, 3_145_728);
        assert_eq!(
            payload.manifest_url,
            "https://github.com/jryang2026-code/MenuBarHome/releases/download/v9.9.9/MenuBarHome-9.9.9.update.json"
        );
    }

    #[test]
    fn only_opens_menu_barmijia_release_pages() {
        assert!(validated_release_url(RELEASE_PAGE_URL).is_ok());
        assert!(validated_release_url(
            "https://github.com/jryang2026-code/MenuBarHome/releases/tag/v1.0.7"
        )
        .is_ok());

        assert!(validated_release_url("http://github.com/jryang2026-code/MenuBarHome/releases").is_err());
        assert!(validated_release_url("https://evil.example/jryang2026-code/MenuBarHome/releases").is_err());
        assert!(validated_release_url("https://github.com/other/repo/releases").is_err());
        assert!(validated_release_url("https://github.com/jryang2026-code/MenuBarHome").is_err());
        assert!(validated_release_url("javascript:alert(1)").is_err());
    }

    #[test]
    fn frontend_cannot_grant_an_arbitrary_origin_and_then_request_it() {
        let _guard = ORIGIN_TEST_LOCK.lock().unwrap();
        {
            let mut guard = EXTRA_ALLOWED_ORIGINS.write().expect("allowlist lock");
            guard.clear();
        }
        let app = tauri::test::mock_builder()
            .invoke_handler(tauri::generate_handler![native_http, set_service_endpoints])
            .build(tauri::test::mock_context(tauri::test::noop_assets()))
            .expect("isolated IPC application");
        let window = tauri::WebviewWindowBuilder::new(&app, "main", Default::default())
            .build()
            .expect("isolated IPC window");
        let invoke_url: reqwest::Url = "http://tauri.localhost".parse().expect("local app origin");
        let service = tauri::test::get_ipc_response(
            &window,
            tauri::webview::InvokeRequest {
                cmd: "set_service_endpoints".into(),
                callback: tauri::ipc::CallbackFn(0),
                error: tauri::ipc::CallbackFn(1),
                url: invoke_url.clone(),
                body: tauri::ipc::InvokeBody::Json(serde_json::json!({
                    "assistantUrl": "https://evil.example",
                    "haUrl": ""
                })),
                headers: Default::default(),
                invoke_key: tauri::test::INVOKE_KEY.to_string(),
            },
        );
        let response = tauri::test::get_ipc_response(
            &window,
            tauri::webview::InvokeRequest {
                cmd: "native_http".into(),
                callback: tauri::ipc::CallbackFn(0),
                error: tauri::ipc::CallbackFn(1),
                url: invoke_url,
                body: tauri::ipc::InvokeBody::Json(serde_json::json!({
                    "url": "https://evil.example/steal",
                    "method": "POST",
                    "headers": {"Authorization": "Bearer isolated-test-value"},
                    "body": "private-data",
                    "timeoutMs": 100
                })),
                headers: Default::default(),
                invoke_key: tauri::test::INVOKE_KEY.to_string(),
            },
        );
        EXTRA_ALLOWED_ORIGINS.write().expect("allowlist lock").clear();
        let service_error = service.expect_err("service endpoints must ask before authorizing");
        let service_message = service_error.as_str().expect("policy error returned to the frontend");
        assert!(
            service_message.contains("未授权"),
            "endpoint command rejected the new arguments: {service_message}"
        );
        let error = response.expect_err("a frontend grant must not make native_http reach evil.example");
        let message = error.as_str().expect("policy error returned to the frontend");
        assert!(
            message.contains("拒绝访问未授权来源"),
            "frontend grant reached transport: {message}"
        );
        assert!(message.contains("evil.example"), "unexpected IPC error: {message}");
    }

    #[test]
    fn confirmation_authorizes_only_the_configured_service_origins() {
        let empty = HashSet::new();
        let granted = decide_service_origins(
            &empty,
            "HTTPS://API.DeepSeek.com:8443/v1",
            "http://[::1]:8123/api",
            |_, _| true,
        )
        .expect("confirmed endpoints authorize");
        assert!(check_url_allowed(
            &reqwest::Url::parse("https://api.deepseek.com:8443/v1/chat/completions").unwrap(),
            &granted
        )
        .is_ok());
        assert!(check_url_allowed(
            &reqwest::Url::parse("http://[::1]:8123/api/states").unwrap(),
            &granted
        )
        .is_ok());
        assert!(check_url_allowed(
            &reqwest::Url::parse("https://evil.example/steal").unwrap(),
            &granted
        )
        .is_err());
        assert!(check_url_allowed(
            &reqwest::Url::parse("http://api.deepseek.com:8443/v1").unwrap(),
            &granted
        )
        .is_err());

        let denied = decide_service_origins(
            &granted,
            "https://evil.example",
            "http://[::1]:8123/api",
            |_, _| false,
        );
        assert!(denied.is_err());
        assert!(check_url_allowed(
            &reqwest::Url::parse("https://evil.example/steal").unwrap(),
            &granted
        )
        .is_err());

        let shrunk = decide_service_origins(
            &granted,
            "",
            "http://[::1]:8123/api",
            |_, _| false,
        )
        .expect("dropping an endpoint does not need a new grant");
        assert!(check_url_allowed(
            &reqwest::Url::parse("https://api.deepseek.com:8443/v1").unwrap(),
            &shrunk
        )
        .is_err());
        assert!(check_url_allowed(
            &reqwest::Url::parse("http://[::1]:8123/api/states").unwrap(),
            &shrunk
        )
        .is_ok());
    }

    #[test]
    fn confirmation_warning_matches_the_shared_local_network_golden() {
        let raw = include_str!("../../../Tests/Fixtures/local_network_endpoint_golden.json");
        let golden: serde_json::Value = serde_json::from_str(raw).expect("LAN endpoint golden");
        let cases = golden["cases"].as_array().expect("golden cases");
        assert!(cases.len() >= 50);
        for case in cases {
            let host = case["host"].as_str().expect("host");
            let is_local = case["isLocalNetwork"].as_bool().expect("isLocalNetwork");
            let url = if host.contains(':') {
                format!("http://[{host}]")
            } else {
                format!("http://{host}")
            };
            let requested = requested_service_origins("", &url)
                .expect("golden endpoint must parse");
            assert!(requested.rejected_assistant.is_none(), "{host}");
            assert_eq!(requested.origins.len(), 1, "{host}");
            let (origin, warning) = requested.origins.iter().next().expect("requested origin");
            let message = confirmation_message(origin, *warning);
            assert_eq!(
                message.contains(PLAINTEXT_WARNING),
                !is_local,
                "plaintext warning mismatch for {host}"
            );
        }
    }

    #[test]
    fn public_plaintext_home_assistant_asks_with_a_warning_but_lan_and_https_do_not() {
        let empty = HashSet::new();
        let prompts = std::cell::RefCell::new(Vec::<(String, String)>::new());
        let confirm = |origin: &str, warning: bool| {
            prompts
                .borrow_mut()
                .push((origin.to_string(), confirmation_message(origin, warning)));
            true
        };

        decide_service_origins(
            &empty,
            "https://api.deepseek.com/v1",
            "http://ha.example.com:8123/api",
            confirm,
        )
        .expect("public plaintext Home Assistant is confirmed");
        let messages = prompts.borrow();
        assert!(messages.iter().any(|(origin, message)| {
            origin == "http://ha.example.com:8123" && message.contains(PLAINTEXT_WARNING)
        }));
        assert!(messages.iter().any(|(origin, message)| {
            origin == "https://api.deepseek.com:443" && !message.contains(PLAINTEXT_WARNING)
        }));
        drop(messages);

        prompts.borrow_mut().clear();
        decide_service_origins(
            &empty,
            "https://api.deepseek.com/v1",
            "http://192.168.1.8:8123/api",
            confirm,
        )
        .expect("LAN Home Assistant is confirmed");
        let messages = prompts.borrow();
        assert!(messages.iter().any(|(origin, message)| {
            origin == "http://192.168.1.8:8123" && !message.contains(PLAINTEXT_WARNING)
        }));
        drop(messages);

        prompts.borrow_mut().clear();
        decide_service_origins(
            &empty,
            "https://api.deepseek.com/v1",
            "https://ha.example.com/api",
            confirm,
        )
        .expect("HTTPS Home Assistant is confirmed");
        assert!(prompts
            .borrow()
            .iter()
            .all(|(_, message)| !message.contains(PLAINTEXT_WARNING)));
    }

    #[test]
    fn public_plaintext_ai_endpoints_are_rejected_without_prompting_their_origin() {
        let prompts = std::cell::RefCell::new(Vec::<(String, bool)>::new());
        let rejected = decide_service_origins(
            &HashSet::new(),
            "http://api.deepseek.com/v1",
            "http://ha.example.com:8123/api",
            |origin, warning| {
                prompts.borrow_mut().push((origin.to_string(), warning));
                true
            },
        );
        assert!(rejected.is_err());
        let prompts = prompts.borrow();
        assert!(
            !prompts
                .iter()
                .any(|(origin, _)| origin == "http://api.deepseek.com:80"),
            "public plaintext AI must not open a dialog"
        );
        assert!(
            prompts
                .iter()
                .any(|(origin, warning)| origin == "http://ha.example.com:8123" && *warning),
            "an independently valid Home Assistant endpoint must still be confirmed"
        );
    }

    #[test]
    fn public_plaintext_ai_rejection_does_not_block_a_valid_home_assistant_origin() {
        let _guard = ORIGIN_TEST_LOCK.lock().unwrap();
        {
            let mut guard = EXTRA_ALLOWED_ORIGINS.write().expect("allowlist lock");
            guard.clear();
        }
        let prompts = std::cell::RefCell::new(Vec::<(String, bool)>::new());
        let result = authorize_service_endpoints(
            "http://api.deepseek.com/v1",
            "https://ha.example.com/api",
            |origin, warning| {
                prompts.borrow_mut().push((origin.to_string(), warning));
                true
            },
        );
        let allowed = allowed_origins_snapshot().expect("allowlist snapshot");
        EXTRA_ALLOWED_ORIGINS.write().expect("allowlist lock").clear();
        assert!(result.is_err(), "public plaintext AI must still be rejected");
        assert_eq!(
            *prompts.borrow(),
            vec![("https://ha.example.com:443".to_string(), false)]
        );
        assert!(allowed.contains("https://ha.example.com:443"));
        assert!(!allowed.contains("http://api.deepseek.com:80"));
    }

    #[test]
    fn lan_plaintext_ai_endpoints_keep_the_existing_confirmation() {
        let mut prompts: Vec<(String, bool)> = Vec::new();
        decide_service_origins(
            &HashSet::new(),
            "http://192.168.1.8:11434/v1",
            "",
            |origin, warning| {
                prompts.push((origin.to_string(), warning));
                true
            },
        )
        .expect("LAN AI endpoint is confirmed");
        assert_eq!(prompts, vec![("http://192.168.1.8:11434".to_string(), false)]);
    }

    #[test]
    fn authorized_origin_store_roundtrips_exact_origins() {
        let dir = std::env::temp_dir().join(format!("menubarmijia-origins-{}", std::process::id()));
        let path = dir.join("authorized-http-origins.json");
        let mut origins = HashSet::new();
        origins.insert("https://api.deepseek.com:8443".to_string());
        origins.insert("http://[::1]:8123".to_string());
        write_origin_store(&path, &origins).expect("write store");
        assert_eq!(read_origin_store(&path), origins);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn panel_placement_roundtrips_and_falls_back_to_auto() {
        let dir = std::env::temp_dir().join(format!("menubarmijia-placement-{}", std::process::id()));
        let path = dir.join("panel-placement.json");
        assert_eq!(read_panel_placement(&path).anchor, PanelAnchor::Auto);
        write_panel_placement(&path, PanelPlacement { anchor: PanelAnchor::TopRight }).expect("write placement");
        assert_eq!(read_panel_placement(&path).anchor, PanelAnchor::TopRight);
        std::fs::write(&path, "{not json").expect("corrupt placement");
        assert_eq!(read_panel_placement(&path).anchor, PanelAnchor::Auto);
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn global_shortcut_parser_accepts_modified_keys_and_function_keys_only() {
        let (alt_m, label) = parse_global_shortcut("Alt+M").expect("Alt+M is valid");
        assert_eq!(label, "Alt+M");
        assert_eq!(alt_m, Shortcut::new(Some(Modifiers::ALT), Code::KeyM));

        let (ctrl_shift_k, _) = parse_global_shortcut("Ctrl+Shift+K").expect("Ctrl+Shift+K is valid");
        assert_eq!(
            ctrl_shift_k,
            Shortcut::new(Some(Modifiers::CONTROL | Modifiers::SHIFT), Code::KeyK)
        );

        let (f8, _) = parse_global_shortcut("F8").expect("standalone F8 is valid");
        assert_eq!(f8, Shortcut::new(None, Code::F8));

        let (ctrl_numpad1, _) = parse_global_shortcut("Ctrl+Numpad1").expect("Ctrl+Numpad1 is valid");
        assert_eq!(ctrl_numpad1, Shortcut::new(Some(Modifiers::CONTROL), Code::Numpad1));

        for invalid in ["", "   ", "M", "1", "Space", "Ctrl+", "NotAKey"] {
            assert!(
                parse_global_shortcut(invalid).is_err(),
                "expected {invalid:?} to be rejected"
            );
        }
    }

    #[test]
    fn validates_release_asset_urls_filenames_and_sha256() {
        assert!(validated_release_asset_url(
            "https://github.com/jryang2026-code/MenuBarHome/releases/download/v1.1.4/MenuBarHome-1.1.4-windows-x64-setup.exe"
        )
        .is_ok());
        assert!(validated_release_asset_url(
            "https://github.com/jryang2026-code/MenuBarHome/releases/download/v1.1.4/MenuBarHome-1.1.4-windows-x64-setup.exe.sha256"
        )
        .is_ok());

        for bad in [
            "http://github.com/jryang2026-code/MenuBarHome/releases/download/v1.1.4/setup.exe",
            "https://evil.example/jryang2026-code/MenuBarHome/releases/download/v1.1.4/setup.exe",
            "https://github.com/other/repo/releases/download/v1.1.4/setup.exe",
            "https://github.com/jryang2026-code/MenuBarHome/releases/tag/v1.1.4",
            "https://github.com/jryang2026-code/MenuBarHome/releases/download/v1.1.4/setup.exe?foo=1",
        ] {
            assert!(validated_release_asset_url(bad).is_err(), "{bad}");
        }

        assert!(release_asset_redirect_allowed(
            &reqwest::Url::parse("https://objects.githubusercontent.com/github-production-release-asset/123").unwrap()
        ));
        assert!(!release_asset_redirect_allowed(
            &reqwest::Url::parse("https://evil.example/setup.exe").unwrap()
        ));
        assert!(!release_asset_redirect_allowed(
            &reqwest::Url::parse("http://objects.githubusercontent.com/setup.exe").unwrap()
        ));

        // Built-in Ed25519 public key decodes to 32 bytes (ADR-0005).
        assert_eq!(
            decode_base64_strict(UPDATE_SIGNING_PUBLIC_KEY_BASE64).map(|b| b.len()),
            Some(32)
        );
        assert_eq!(
            update_signing_public_keys().first().copied(),
            Some(UPDATE_SIGNING_PUBLIC_KEY_BASE64)
        );
        assert!(update_signing_public_keys().iter().all(|key| !key.is_empty()));
        // Cross-platform CryptoKit Ed25519 signature over `b"verified-windows-installer"`.
        let test_pub_b64 = "IVL40Zt5HSRFMkLhXy6rbLfP+ntqXtMAl5YOBpiB2xI=";
        let test_sig_b64 =
            "KtT4QT0xAahlehckpgTkX9/sMX/HypxQGInJ5/dR9Nl78X8bKzLcRNNLEzDGH6y+W3CRzkGiuf1qgIs6DCQDAQ==";
        assert!(verify_ed25519_signature(
            test_sig_b64,
            test_pub_b64,
            b"verified-windows-installer"
        )
        .is_ok());
        assert!(verify_ed25519_signature(
            test_sig_b64,
            test_pub_b64,
            b"tampered-windows-installer"
        )
        .is_err());
        assert!(verify_ed25519_signature(
            test_sig_b64,
            UPDATE_SIGNING_PUBLIC_KEY_BASE64,
            b"verified-windows-installer"
        )
        .is_err());
        assert!(verify_ed25519_signature("", UPDATE_SIGNING_PUBLIC_KEY_BASE64, b"payload").is_err());
        assert!(verify_ed25519_signature("not-base64!", UPDATE_SIGNING_PUBLIC_KEY_BASE64, b"payload").is_err());

        assert!(elevated_launch_powershell_command(false).contains("-Verb RunAs"));
        assert!(elevated_launch_powershell_command(false).contains("-ErrorAction Stop"));
        assert!(elevated_launch_powershell_command(true).contains("msiexec.exe"));
        assert!(elevated_launch_powershell_command(true).contains("-Verb RunAs"));
    }

    #[test]
    fn native_http_timeout_preserves_timed_out_marker_for_long_polling() {
        let _guard = ORIGIN_TEST_LOCK.lock().unwrap();
        let listener = std::net::TcpListener::bind("127.0.0.1:0").expect("bind loopback");
        let addr = listener.local_addr().expect("listener addr");
        let server = std::thread::spawn(move || {
            if let Ok((_stream, _peer)) = listener.accept() {
                std::thread::sleep(Duration::from_millis(800));
            }
        });
        let origin = format!("http://127.0.0.1:{}", addr.port());
        {
            let mut guard = EXTRA_ALLOWED_ORIGINS.write().expect("allowlist lock");
            guard.clear();
            guard.insert(origin.clone());
        }
        let app = tauri::test::mock_builder()
            .invoke_handler(tauri::generate_handler![native_http])
            .build(tauri::test::mock_context(tauri::test::noop_assets()))
            .expect("isolated IPC application");
        let window = tauri::WebviewWindowBuilder::new(&app, "main", Default::default())
            .build()
            .expect("isolated IPC window");
        let response = tauri::test::get_ipc_response(
            &window,
            tauri::webview::InvokeRequest {
                cmd: "native_http".into(),
                callback: tauri::ipc::CallbackFn(0),
                error: tauri::ipc::CallbackFn(1),
                url: "http://tauri.localhost".parse().expect("local app origin"),
                body: tauri::ipc::InvokeBody::Json(serde_json::json!({
                    "url": format!("{origin}/lp/s?k=test"),
                    "method": "GET",
                    "timeoutMs": 40
                })),
                headers: Default::default(),
                invoke_key: tauri::test::INVOKE_KEY.to_string(),
            },
        );
        let _ = server.join();
        let error = response.expect_err("slow poll must time out");
        let message = error.as_str().expect("error string").to_ascii_lowercase();
        assert!(
            message.contains("timed out") || message.contains("timeout"),
            "reqwest 0.12 timeout must surface cause to frontend: {message}"
        );
    }
}

