English | [简体中文](README.zh-CN.md)

<p align="center">
  <a href="https://trendshift.io/repositories/309141?utm_source=trendshift-badge&amp;utm_medium=badge&amp;utm_campaign=badge-trendshift-309141" target="_blank" rel="noopener noreferrer"><img src="https://trendshift.io/api/badge/trendshift/repositories/309141/daily?language=Swift" alt="jryang2026-code%2FMenuBarHome | Trendshift" width="250" height="55"/></a>
  <a href="https://trendshift.io/repositories/309141?utm_source=trendshift-badge&amp;utm_medium=badge&amp;utm_campaign=badge-trendshift-309141" target="_blank" rel="noopener noreferrer"><img src="https://trendshift.io/api/badge/trendshift/repositories/309141/weekly?language=Swift" alt="jryang2026-code%2FMenuBarHome | Trendshift" width="250" height="55"/></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logo-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/logo-light.svg">
    <img src="docs/assets/logo.svg" width="120" alt="MenuBarHome Logo">
  </picture>
</p>

<h1 align="center">MenuBarHome</h1>

<p align="center">
  <b>Run your whole home from your computer, without reaching for your phone.</b><br>
  A Mi Home control center that lives in the Mac menu bar, with a Windows 11 tray edition too.<br>
  Scan one QR code with the Mi Home app and you're connected. No Home Assistant setup required.<br>
  <sub>Formerly known as <b>MenuBarMijia</b>.</sub>
</p>

<p align="center">
  <a href="https://github.com/jryang2026-code/MenuBarHome/stargazers"><img src="https://img.shields.io/github/stars/jryang2026-code/MenuBarHome?style=social" alt="GitHub Stars"></a>
  <a href="https://github.com/jryang2026-code/MenuBarHome/releases/latest"><img src="https://img.shields.io/github/v/release/jryang2026-code/MenuBarHome?color=0A84FF&label=release" alt="Latest Release"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white" alt="macOS 14+">
  <img src="https://img.shields.io/badge/Windows_11-Tauri_v2-0078D4?logo=windows11&logoColor=white" alt="Windows 11">
  <img src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white" alt="Swift 6">
  <img src="https://img.shields.io/badge/License-MIT-green" alt="MIT License">
</p>

<p align="center">
  <a href="https://github.com/jryang2026-code/MenuBarHome/releases/latest"><b>Download latest</b></a> ·
  <a href="#quick-start">Install & Connect</a> ·
  <a href="docs/supported-devices.md">Will my devices work?</a> ·
  <a href="docs/platform-matrix.md">Platform Comparison</a> ·
  <a href="#safety-privacy--limitations">Safety & Privacy</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

<p align="center">
  <img src="docs/assets/readme-v3/keyboard-search.gif" alt="macOS screen recording: press Option-M, type sftd to find the study desk lamp, and press Return to turn it on" width="420">
</p>

<p align="center"><sub>Press <code>⌥M</code>, type <code>sftd</code> (the pinyin initials of 书房台灯, "study desk lamp"), and hit Return. Every macOS clip on this page is a real screen recording in demo mode with virtual devices; the interface shown is in Chinese.</sub></p>

**Three steps:** [install](#1-install) (Homebrew, DMG, or the Windows installer) → [connect](#2-connect-your-home) (scan one QR code, or try the Demo with no account) → press `⌥M` (`Alt+M` on Windows).

> [!NOTE]
> **New name, new address:** as of 1.2.0, MenuBarMijia is called MenuBarHome and lives at [github.com/jryang2026-code/MenuBarHome](https://github.com/jryang2026-code/MenuBarHome). Version 1.1.7 and earlier can't pick up this update on their own, so install it by hand once. Your sign-in and settings carry over; afterwards, delete the old `MenuBarMijia` app (on Windows, uninstall the old version first).

> [!IMPORTANT]
> **Not affiliated with Xiaomi.** MenuBarHome is an independent open-source project, not an official Xiaomi or Mijia product, and is not affiliated with, endorsed by, or sponsored by Xiaomi Corporation or its affiliates. "Xiaomi", "Mijia", "Mi Home", and "米家" are trademarks of Xiaomi Corporation and its affiliates. The project uses these names only to describe compatibility with Xiaomi / Mijia devices; no endorsement is implied.

---

## Why You'll Want It

You're writing, coding, or on a call, and the light needs to go off. Normally that means unlocking your phone, finding the app, and digging through rooms. MenuBarHome turns it into one shortcut.

- **Scan and go.** Choose "Xiaomi Home" in the setup guide or Settings, scan the QR code on screen with the Mi Home app, and every room and device shows up. No Home Assistant, no token hunting. If you already run Home Assistant, connect that too — or run both side by side with automatic deduplication.
- **Keep your hands on the keyboard.** `⌥M` (`Alt+M` on Windows) opens the panel. Start typing a device name, room, or pinyin initials, and press Return to toggle. Arrow keys adjust brightness and temperature, `Tab` cycles rooms, and `⌘K` / `Ctrl+K` opens the Shortcuts drawer.
- **Local one-line commands.** Type everyday phrases like "turn off living room light", "set ac to 26 degrees", or "which lights are on?" straight into the top bar. Everything is parsed locally with zero cloud AI dependencies and no API keys; commands affecting two or more devices or any high-risk device show an inline diff preview before running.
- **Undo the oops.** All Off leaves plugs, robot vacuums, appliances, and valves alone by default, and covers and cameras never join All Off. A 10–15 second Undo banner brings back what you turned off in one tap.
- **Native and quiet.** The macOS app is written in pure Swift 6 with no bundled browser engine, using about 1.2% CPU (~113 MB RSS) when idle with the panel closed (see [FAQ](docs/faq.md)). The Windows 11 edition is built with Tauri v2, native Mica / TransientAcrylic backdrops, and idle WebView2 memory reduction.

---

## Quick Start

### 1. Install

- **macOS:** macOS 14 (Sonoma) or later, Universal Binary for Apple Silicon and Intel.
- **Windows:** Windows 11 (64-bit).

**macOS · Homebrew**

```bash
brew tap jryang2026-code/tap
brew trust --cask jryang2026-code/tap/menubarhome
brew install --cask jryang2026-code/tap/menubarhome
```

**macOS · DMG**

Download `MenuBarHome-<version>.dmg` (for example, `MenuBarHome-1.5.5.dmg`) from [GitHub Releases](https://github.com/jryang2026-code/MenuBarHome/releases/latest) and drag `MenuBarHome.app` into Applications.

> The project isn't enrolled in the paid Apple Developer Program, so the app isn't notarized. If macOS Gatekeeper blocks the first launch:
> 1. Double-click `/Applications/MenuBarHome.app` and click **Done** (or **OK**) to dismiss the warning dialog.
> 2. On macOS 14 or later, open **System Settings → Privacy & Security** and scroll down to the Security section.
> 3. Click **Open Anyway** next to the message about `MenuBarHome`, click **Open Anyway** again in the confirmation dialog, and authenticate with Touch ID or your password.
> 4. **Alternative:** if it still won't open or the **Open Anyway** button doesn't appear, clear the quarantine attribute in Terminal:
>    ```bash
>    xattr -dr com.apple.quarantine /Applications/MenuBarHome.app
>    ```
>
> Once launched, a house icon appears in your top menu bar and **the setup guide opens automatically on first launch** (press `⌥M` anytime to toggle the panel).

Verify the DMG download against `MenuBarHome-1.5.5.dmg.sha256` from the same release:

```bash
shasum -a 256 MenuBarHome-1.5.5.dmg
# Or verify automatically if the .sha256 file is in the same directory:
shasum -a 256 -c MenuBarHome-1.5.5.dmg.sha256
```

**Windows 11**

Download `MenuBarHome-<version>-windows-x64-setup.exe` (for example, `MenuBarHome-1.5.5-windows-x64-setup.exe`) or `MenuBarHome-<version>-windows-x64.msi` (for example, `MenuBarHome-1.5.5-windows-x64.msi`) from [GitHub Releases](https://github.com/jryang2026-code/MenuBarHome/releases/latest).

> The installer isn't signed with a commercial Authenticode certificate. If Windows SmartScreen blocks it:
> 1. When the blue **Windows protected your PC** prompt appears, click **More info**.
> 2. Click **Run anyway** at the bottom of the dialog to continue installation.
>
> Once installed and launched, the tray icon appears in the bottom-right taskbar (often inside the `^` overflow chevron) and **the setup guide opens automatically on first launch**.

Verify the Windows installer in PowerShell against the corresponding `.sha256` file on the release page:

```powershell
# For the EXE installer (compare with MenuBarHome-1.5.5-windows-x64-setup.exe.sha256)
Get-FileHash -Algorithm SHA256 .\MenuBarHome-1.5.5-windows-x64-setup.exe

# For the MSI installer (compare with MenuBarHome-1.5.5-windows-x64.msi.sha256)
Get-FileHash -Algorithm SHA256 .\MenuBarHome-1.5.5-windows-x64.msi
```

### 2. Connect your home

First launch opens the **Setup Guide** automatically (if you skip it, you can pick a platform right from the empty panel or reopen the guide anytime under **Settings → About & Diagnostics**). Pick one of three paths:

- **Xiaomi Home (recommended, no server needed):** choose "Xiaomi Home" in the guide to load a QR code right away, then scan it in **Mi Home app → Profile → Scan (top-right)**. Your homes, rooms, and devices sync automatically. CN, SG, DE, US, and RU servers are supported (switchable before scanning), and both macOS and Windows support adding multiple Xiaomi accounts into one panel. If your sign-in is about to expire, the panel warns you 3 days ahead, and a quick re-scan renews it.
- **Home Assistant (including other ecosystems):** choose "Home Assistant" in the guide, click **Find on LAN** to scan on demand (zero background scanning until you click) or enter your URL (for example `http://192.168.1.100:8123`; reverse-proxy subpaths work too), then follow the in-guide steps to paste an **HA Access Token (Long-Lived Access Token)**. Settings are saved only after connecting. The token is kept in the macOS Keychain or Windows Credential Manager. **Ecosystem boundary:** MenuBarHome connects directly to **Mi Home** and **Home Assistant**; devices from **Google Home, Apple HomeKit (HomeKit Device), Tuya, Aqara/Matter/Zigbee**, and other LAN TV platforms integrate cleanly through Home Assistant aggregation.<br>
  If macOS blocks local network access, click the button in the error card to open **System Settings → Privacy & Security → Local Network** and allow MenuBarHome.
- **Explore First (Demo mode):** try the whole interface with built-in virtual devices, completely offline with zero network requests. Click the top **Demo** badge anytime to switch to the setup guide.

---

## Take the Tour

### One Classic control-center panel on both platforms

Both macOS and Windows 11 use a flat, restrained Classic two-column split-tile panel. Search sits at the top and doubles as a local one-line command bar; the home summary row shows active devices, indoor climate, and power at a glance; every tile follows one rule — click the icon to toggle, click the name to open controls — with right-click half/full row sizing and drag-to-reorder edit mode. Quick Actions, Home Assistant / Xiaomi Cloud manual scenes, and **Recently Used** (up to 4 items ranked by frequency and recency) fold behind a single **Shortcuts** pill (`⌘K` on macOS, `Ctrl+K` on Windows) so the first screen stays uncluttered.

<table align="center">
  <tr>
    <td align="center"><img src="docs/assets/readme-v3/one-line-command.gif" alt="macOS screen recording: a typed command sets the living room AC to 24 degrees at once; a second command to turn off all lights previews three changes and runs after Confirm" width="380"><br><sub>One-line commands: one device runs at once, several ask first</sub></td>
    <td align="center"><img src="docs/assets/readme-v3/tile-controls.gif" alt="macOS screen recording: click the bedside lamp icon to turn it on, click the ceiling light name to open its drawer, then drag brightness and color temperature" width="380"><br><sub>Click the icon to toggle, click the name to open, drag to adjust</sub></td>
  </tr>
</table>

<p align="center">
  <img src="docs/assets/readme-v3/panel-appearance.png" alt="The macOS panel in light and dark appearance" width="760">
</p>

Both platforms support light, dark, and automatic appearance. Opening the macOS panel does not steal focus from your active app, with four height choices and an opt-in "Hide from screen sharing" toggle; Windows 11 22H2+ renders a native `TransientAcrylic` backdrop on the panel and `Mica` on the standalone Settings window.

<p align="center">
  <img src="docs/assets/readme-v3/windows-panel.png" alt="The Windows 11 tray panel in light and dark appearance" width="760">
</p>

<p align="center"><sub>The Windows 11 panel in light and dark appearance (the 1.5.0 front end rendered in demo mode, without the system Acrylic backdrop).</sub></p>

### Clean 4-tab Settings

macOS and Windows share the same 4-category Settings sidebar — **General**, **Connections**, **Safety & Alerts**, and **About & Diagnostics** — with unsaved-changes prompts and one-click local redacted diagnostics copy.

<p align="center">
  <img src="docs/assets/readme-v3/settings.gif" alt="macOS screen recording: the Settings window switches to dark, tours Connections, Safety and Alerts, and About and Diagnostics, then switches back to light" width="760">
</p>

### All Off, with Undo

Heading out or going to bed? Hold All Off for 0.6 seconds and every eligible device that's on in the current view switches off. Plugs, robot vacuums, appliances, and valves sit it out by default (configurable per device in Settings), while covers and cameras never participate in All Off. A 10–15 second Undo banner appears right after; one tap restores the way things were.

<p align="center">
  <img src="docs/assets/readme-v3/all-off-undo.gif" alt="macOS screen recording: hold All Off for 0.6 seconds to turn off three lights while four devices including plugs stay on, then tap Undo to restore them" width="420">
</p>

---

## What Else It Does

- **Works with a lot of devices.** Lights, ACs, fans, plugs, TVs (including MIoT TVs and set-top boxes), curtains, window openers, clothes airers, air purifiers, humidifiers, fridges, water heaters, washers and dryers, bath heaters, range hoods, robot vacuums, speakers (with Now Playing and XiaoAI TTS / text directives on both platforms), cameras, locks, valves, and all sorts of sensors. Mi devices without a dedicated card still get a generic one when they expose a usable control or reading. [Check your own devices here.](docs/supported-devices.md)
- **Local light groups.** Combine 2–12 lights (or light-marked wall switches) across rooms, Xiaomi accounts, and Home Assistant into one local card with one-tap power/undo, dim/CT sliders that only adjust currently lit members, optional member folding, and per-member drawer toggles.
- **TVs & Speakers: Now Playing, draggable seek & D-pad remote.** Home Assistant `media_player.*` / `remote.*`, Xiaomi MIoT TVs / set-top boxes, and speakers share a **Now Playing** view (playback state, metadata, authenticated same-origin HA artwork with SHA-256 LRU cache, and a draggable seek bar with a 2 s anti-snap-back guard shown only when `canSeek` + `duration` + `position` are reported) plus a collapsible D-pad remote (ecosystem-adapted HA `remote.send_command` for Apple TV / Android TV / Sony Bravia / Roku / generic + verified MIoT actions).
- **Home Assistant camera live view & doorbell alerts.** Click a Home Assistant camera card for live video: macOS opens a pinned live window (HLS loopback relay + MJPEG / snapshot fallback), while Windows opens an in-panel live modal backed by a pure-Rust `127.0.0.1` loopback proxy (MJPEG stream + snapshot fallback, 90° rotation, custom stream URL, and HA camera switcher) with no `go2rtc` or `ffmpeg` binaries required. Xiaomi Cloud cameras do not provide live video, but retain power switches (two-step confirmation for both on and off), night vision, and motion detection. Doorbell chimes and notifications (with snapshot thumbnails on macOS) work on both platforms.
- **Climate trends and plug power/kWh readouts.** Sensors show a 24-hour hover sparkline right on the card plus full 24-hour and 7-day charts (local bucketed history with Mi Cloud / HA backfill); smart plugs report live wattage and hardware-reported cumulative kWh.
- **Multiple accounts, two sources & LAN-first speed.** Sign in to several Xiaomi accounts at once, or run Mi Home and Home Assistant side by side; the same physical device is merged automatically (online first, live-view HA camera first, higher capability score first, HA tie-breaker). Eligible Wi-Fi Mi devices prefer direct LAN miIO UDP 54321 control with explicit write acknowledgements, falling back cleanly to Mi Cloud for legacy non-MIoT LAN devices.
- **Safety alerts & interactive notifications.** Monitors water leaks, smoke, gas, long-running plugs/ACs, low battery, and offline favorites with two-tier `alert` / `warning` notifications and lock-screen-guarded Turn Off Now / View actions.
- **URL Scheme control.** Both platforms accept `menumijia://` (and alias `menubarhome://`) links for `toggle`, `power`, `brightness`, `color-temp`, `temperature`, `fan`, `cover-position`, `volume`, `mute`, `media-play-pause`, `scene`, and `focus`. Links ask for confirmation by default (with an opt-in "Allow external URL control without confirmation" / "Allow direct control from links (skip confirmation)" setting); legacy `token=` links are rejected fail-closed.

For what each platform supports, see the [platform comparison](docs/platform-matrix.md).

---

## Keyboard Shortcuts & Natural Commands

### Keyboard Navigation

`⌥M` opens the panel on macOS and `Alt+M` opens it on Windows (both customizable in Settings). Typing to search, `↑`/`↓`, `Return`/`Space`, `→`/`←`, `Tab` (cycle room tabs), `⌘K` / `Ctrl+K` (toggle Shortcuts drawer), and `Esc` work on both platforms.

| Shortcut | Action |
| :--- | :--- |
| `⌥M` / `Alt+M` | Toggle the MenuBarHome panel (macOS / Windows) |
| `⌘K` / `Ctrl+K` | Expand or collapse the Shortcuts drawer (Quick Actions, Scenes, and Recently Used) |
| Type letters | Instant search by device name, room, or pinyin initials (e.g. `sftd`) |
| `↑` / `↓` | Navigate through search matches and device cards |
| `Return` / `Space` | Toggle the focused device; expand the detail drawer if not directly switchable |
| `→` / `←` | Press Right to open details; then use Left and Right to adjust light brightness, local light group brightness, AC temperature, or volume (macOS also adjusts cover position; Windows also adjusts fan speed and target humidity) |
| `Tab` | Switch between room tabs (macOS & Windows) |
| `Esc` | Clear search query, close drawer, or dismiss panel |

### Local Natural Language Commands

These phrases are parsed completely locally **without any AI service or API key** (with pinyin / initials / homophone fallback matching):

- **Power:** "turn off study light", "turn on living room ac", "turn off all lights"
- **Lighting presets:** "study light moonlight mode", "daylight mode"
- **Adjustments:** "dimmer", "brighter", "set bedroom light to 40%"
- **Climate, Fan & Covers:** "set ac to 24 degrees", "warmer", "fan natural wind", "set living room fan to 60%", "open living room curtain to 50%" (garage doors, window openers, and clothes airers always ask for confirmation)
- **State queries:** "which lights are on?", "is the study lamp on?", "living room temperature" (answered locally from current device state)

Commands that touch two or more devices or any high-risk device show an inline before → after diff preview for confirmation before executing, and reversible actions offer a 10–15 second undo banner.

---

## Platform Comparison

macOS is a native Swift 6 app; Windows 11 is a separate Tauri v2 implementation. They share golden test fixtures, with a few platform differences:

| Area | macOS 14+ | Windows 11 |
| :--- | :---: | :---: |
| Mi Home QR connect & LAN-first miIO | ✅ | ✅ |
| Home Assistant (aggregates HomeKit / Google Home / Tuya / Matter) | ✅ | ✅ |
| Keyboard search and global hotkey | ✅ `⌥M` | ✅ `Alt+M` |
| Local one-line commands & diff preview | ✅ | ✅ |
| All Off and 10–15 s Undo banner | ✅ | ✅ |
| TV & speaker Now Playing, seek & remote | ✅ | ✅ |
| Home Assistant camera live view | ✅ (pinned window) | ✅ (in-panel modal) |
| Several Xiaomi accounts at once | ✅ | ✅ |
| Mi Home + Home Assistant dual-source merge | ✅ | ✅ |
| Sensor 24h / 7d trend charts & safety alerts | ✅ | ✅ |
| URL Scheme (`menumijia://` / `menubarhome://`) | ✅ | ✅ |
| Local light groups | ✅ | ✅ |
| Signed installer | ⚠️ self-signed | ⚠️ unsigned |

The full device-by-device table, with every capability and its status, is in [docs/platform-matrix.md](docs/platform-matrix.md).

---

## Safety, Privacy & Limitations

### Know before you connect

- **Mi Cloud Connect uses an unofficial client API.** It is not an official Xiaomi integration. Xiaomi can rate-limit requests or flag an account (risk control) at any time, and this project cannot promise it won't happen. The app polls less when the panel is closed or the screen is locked, reserves rate-limit capacity for user control writes with exponential backoff, and routes eligible Wi-Fi devices over direct LAN miIO first (falling back to Mi Cloud for legacy non-MIoT LAN devices). If you'd rather not take that risk, connect Home Assistant with Xiaomi's official [xiaomi_home](https://github.com/XiaoMi/ha_xiaomi_home) integration instead.
- **You will need to scan again.** The app does not store the long-lived `passToken` and does not renew a sign-in silently ([ADR-0004](docs/adr/0004-no-pass-token-storage.md)). How long a sign-in lasts is decided by Xiaomi's server and is shown in Settings when it is known; the panel warns you 3 days before it ends, and re-scanning takes a few seconds.
- **Camera live view scope.** Home Assistant cameras support live view on both platforms. Xiaomi Cloud cameras expose power (two-step confirmation for both on and off), night vision, and motion detection without live video; to watch a Xiaomi camera live in MenuBarHome, expose it through Home Assistant.
- **Ecosystem scope.** Direct built-in connectors are **Mi Home** and **Home Assistant**. **Google Home, Apple HomeKit (HomeKit Device), Tuya, Aqara/Matter/Zigbee**, and other LAN TV ecosystems are brought in via **Home Assistant** aggregation.
- **The apps are not code-signed commercially.** macOS needs **Open Anyway** on first launch and Windows shows a SmartScreen prompt (see [Install](#1-install)).
- **Windows platform differences.** Windows 11 (64-bit) only; Home Assistant camera live view opens inside the panel modal rather than a separate floating window; writes under "More Settings" apply immediately without undo; macOS-only "Hide from screen sharing" and pointer hold/slide gestures are absent (explicit confirmation prompts still apply). See the [full platform comparison](docs/platform-matrix.md).

### Safety and privacy

- Account credentials live only in the macOS Keychain or Windows Credential Manager, never in plain config files or logs.
- Turning on a heater, starting a robot vacuum, or turning a water heater on/hotter always asks first while turning them off happens right away; plugs ask before turning on manually in the panel (manual off runs directly) and ask in both directions via one-line commands; **camera power (on and off) and garage doors (open and close) ask in both directions**.
- While your computer is locked, manual control is refused by default on both macOS and Windows, so nobody can play with your devices while you're away from the desk.
- All command parsing, device synthesis, and Recently Used counts stay 100% local on your machine — there is no remote telemetry, crash upload, or cloud AI transmission.
- In-app updates are verified against an Ed25519 signature whose private key is kept offline.

<details>
<summary><b>Full details: where credentials live, high-risk confirmations, lock screen, and revocation</b></summary>

MenuBarHome is an independent open-source project, not an official Xiaomi app. Mi Home cloud control needs an internet connection. You can connect your own Home Assistant instance on macOS or Windows.

### Where credentials live

| Secret | What is stored | Where |
| :--- | :--- | :--- |
| Xiaomi Home / Mijia | Signed-in account `userId`, `cUserId`, `ssecurity`, `serviceToken`, cloud region, and declared expiry (`passToken` is dropped on login; multi-account on both macOS and Windows) | macOS Keychain (one generic-password item, `CredentialVault`) or Windows Credential Manager (`mi_session` and `mi_session_<slotId>`) |
| Home Assistant | The long-lived access token (the instance URL is not secret) | macOS Keychain (`CredentialVault`) or Windows Credential Manager (`ha_token`) |

macOS encrypts these Keychain items at rest and protects them with the login Keychain; MenuBarHome writes them with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, so they are available after the first unlock but are never synced to iCloud or another Mac. Neither platform stores secrets in plain `UserDefaults`, WebView `localStorage`, or log files. macOS may ask for Keychain permission after an app update because the build signature changes; answering "Always Allow" covers later reads and writes.

On macOS, versions up to 1.0.6 could mirror credentials into plain `UserDefaults`; on first launch after upgrading, each legacy plaintext value is written into the Keychain and the plaintext key is deleted only after that write succeeds, leaving the old copy in place to retry if Keychain is unavailable. On Windows, upgrading from a legacy `localStorage` build strips secret fields and rewrites `localStorage` before persisting to Windows Credential Manager so a credential-store error never leaves plaintext tokens lingering in WebView storage (the in-memory session stays active for that run). When upgrading from 1.4.x to 1.5.0, both platforms also run a one-shot cleanup of secrets, helper directories, and orphan processes left over from removed features without touching Mi Home or Home Assistant credentials.

### High-risk controls, lock screen, and revocation

High-risk confirmation rules follow the shared policy table: turning on a heater, starting a vacuum, or turning a water heater on or hotter always asks for a second confirmation (on macOS, panel pointer controls also offer a 0.65 s hold or slide-to-confirm gesture, while keyboard and VoiceOver keep explicit confirmation alerts), while turning them off stays direct so making the home safer never requires fighting a dialog. Plugs ask before turning on manually in the panel (manual off runs directly) and ask in both directions when controlled via one-line commands so typed commands cannot accidentally cut power to always-on gear. **Camera power (on and off) and garage doors (open and close) require confirmation in both directions**, and opening a window opener or lowering a clothes airer also asks first. Door/window, lock, and gas-alarm cards are read-only status cards and cannot be actuated here. The confirmation table is shared across platforms (`Tests/Fixtures/confirmation_golden.json`, `Sources/MijiaCore/ManualControlPolicy.swift`, `Sources/MijiaCore/ModelActionPolicy.swift`).

On both macOS and Windows, **Settings → Safety & Alerts** has **Block device control while locked** (on by default); macOS also offers **Hide from screen sharing** (`NSWindow.sharingType = .none`). While the screen is locked, card/detail controls, local commands, `menumijia://` / `menubarhome://` links, and the safety notification's Turn Off Now action are refused with a notice. The toggle is persisted locally and lock state comes from system lock notifications.

Both platforms provide a destructive one-click revocation control under **Settings → About & Diagnostics** (**Sign Out of Xiaomi Home & Clear HA Key** on macOS; **Sign Out & Clear All** on Windows) that signs out every Xiaomi Home account and deletes the Home Assistant token while keeping local device names and layout preferences; individual accounts and connections can also be disabled or removed under **Settings → Connections**.

On macOS, the Home Assistant token goes directly only to an `https` address or a local-network endpoint; for any other plain-`http` address (such as a public DDNS hostname), the panel explains that the token would travel unencrypted and connects only after you choose Connect Anyway (remembered per address and cleared on credential revocation). On Windows, every new Home Assistant origin requires approval in a native system dialog (`authorized-http-origins.json`), which adds an explicit plaintext-transmission warning whenever a non-local `http` origin would carry tokens. Both platforms also validate resolved DNS answers before connecting (`HAPlaintextConsent.validateConnectionAddress` on macOS, `PolicyAwareResolver` on Windows) to reject prohibited addresses and protect local plaintext endpoints against DNS rebinding.

Recently Used counts and recency timestamps are stored locally on your machine only; the recording toggle can be turned off, stored entries can be cleared at any time, and clicking Undo rolls back the recorded counts. External URL controls ask for confirmation by default, with an opt-in setting for direct control; any legacy link carrying a `token=` parameter is rejected fail-closed.

The macOS app is not yet notarized by Apple, so you may need to allow it in System Settings the first time; Windows may show a SmartScreen prompt. Both macOS and Windows verify in-app updates against an Ed25519-signed release manifest whose private signing key stays offline. See [ADR-0021](docs/adr/0021-lan-first-hybrid-miio.md) for LAN-first miIO details.

Releases built by GitHub Actions carry build provenance attestations and SPDX SBOMs. See [verifying release artifacts](SECURITY.md#verifying-release-artifacts).

To report a vulnerability in private, follow [Security policy](SECURITY.md). For keyboard and screen-reader support or to report an accessibility barrier, see [Accessibility statement](ACCESSIBILITY.md).

</details>

---

## Development & Architecture

- **Architecture:** The macOS version is written in pure Swift 6 with **no third-party Swift runtime dependencies**, adhering to strict concurrency rules. Core protocol handling and device synthesis live in `MijiaCore` with full headless test coverage. The Windows client is built with Tauri v2 (Rust + TypeScript + Vite).
- **Cross-Platform Consistency:** Both platforms run separate test suites against shared golden test fixtures in `Tests/Fixtures/` (intents, MIoT specs, confirmation rules, URL commands, regions) to prevent behavioral drift (see [ADR-0006](docs/adr/0006-dual-platform-implementation.md)).

### Local Build & Verification

```bash
# Run secret checks, linters, and Swift tests on macOS
bash scripts/check.sh

# Build and sign MenuBarHome.app locally (restarts only if already running; otherwise run `open MenuBarHome.app`)
bash scripts/build_app.sh

# Build and test the Windows tray app
cd windows
npm install
npm test
npm run build
```

Please review [CODING_STANDARDS.md](CODING_STANDARDS.md) before submitting pull requests. Key domain concepts are documented in [GLOSSARY.md](GLOSSARY.md).

---

## Contributors

Thanks to everyone who has contributed features, fixes, and feedback:

- [@jryang2026-code](https://github.com/jryang2026-code) (一群小羊说) — Creator & maintainer
- [@almightyYantao](https://github.com/almightyYantao) (Alimighty.Yantao) — Multi-key Mesh switch split-device synthesis (GitHub #6, GitHub #7), multi-home switcher & light-group scene filtering (GitHub #8), visual skin system, inline climate module, drag-to-reorder layout & custom device groups (GitHub #9), macOS app bundle icon packaging (GitHub #10), panel drop-in animation, local device renaming & room-strip polish (GitHub #11), Windows feature parity and cross-platform UI fixes (GitHub #12), and redundant-write optimization for provider snapshots (GitHub #66)
- [@htx996](https://github.com/htx996) (han) — macOS status-item context menu with live/demo mode switching, dual-source status, and menu-safe click and keyboard handling (GitHub #250)

## License & Acknowledgements

- **License:** Distributed under the [MIT License](LICENSE).
- **Third-Party Integrations:** This repository does not distribute third-party integrations. The optional Home Assistant scripts reference repositories: [xiaomi_home](https://github.com/XiaoMi/ha_xiaomi_home) and [midea_ac_lan](https://github.com/wuwentao/midea_ac_lan).
- **Trademarks:** "Xiaomi", "Mijia", and "Midea" are registered trademarks of their respective owners. Used here solely to indicate device compatibility.

Thanks to all contributors who have submitted PRs, reported issues, and helped refine the desktop smart home experience! If MenuBarHome helps you keep your hands on the keyboard, please give it a ⭐ Star on GitHub.

> **Author & build notes**: SSPai column **「一群小羊说」** · Xiaohongshu **「赛博一只羊」**. MenuBarHome is now in stability-focused maintenance mode (prioritizing bug fixes and protocol compatibility).

---

## FAQ

- [What if macOS Gatekeeper or Windows SmartScreen blocks the app, and how do I verify the download?](docs/faq.md#what-if-macos-gatekeeper-or-windows-smartscreen-blocks-the-app-and-how-do-i-verify-the-download)
- [How much memory and CPU does it use, and how do I measure it?](docs/faq.md)
- [What about Windows 11?](docs/faq.md#what-about-windows-11)
