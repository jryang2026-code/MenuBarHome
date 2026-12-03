# MenuBarHome 模块与路径速查（Feature Map）

> 本文件作为跨端、多工作树开发的权威路径索引，由 `scripts/check_doc_links.py` 校验路径真实性。进入新 worktree 后，先对照此表定位，避免猜测路径。

## 核心逻辑与数据层（`Sources/MijiaCore/`）

- **状态主存与控制入口**：`Sources/MijiaCore/HomeStore.swift`、`Sources/MijiaCore/HomeStore+Backend.swift`、`Sources/MijiaCore/HomeStore+Capabilities.swift`、`Sources/MijiaCore/HomeStore+ConnectionRemoval.swift`、`Sources/MijiaCore/HomeStore+Onboarding.swift`、`Sources/MijiaCore/HomeStore+Controls.swift`、`Sources/MijiaCore/HomeStore+ControlWrite.swift`、`Sources/MijiaCore/HomeStore+Undo.swift`、`Sources/MijiaCore/HomeStore+Security.swift`
- **双源架构与设备合成**：`Shared/deviceLabels.json`、`Shared/deviceClaims.json`、`Shared/specPatches.json`、`Sources/MijiaCore/DeviceLabels.swift`、`Sources/MijiaCore/MiotFacetText.swift`、`Sources/MijiaCore/LaunchIdentityStore.swift`、`Sources/MijiaCore/HomeBackendDescriptor.swift`、`Sources/MijiaCore/HomeProvider.swift`、`Sources/MijiaCore/DualSourceHomeProvider.swift`、`Sources/MijiaCore/DeviceDeduplicator.swift`、`Sources/MijiaCore/CanonicalDeviceRegistryFile.swift`、`Sources/MijiaCore/DeviceSynthesizer.swift`、`Sources/MijiaCore/DeviceSourceIdentity.swift`、`Sources/MijiaCore/DeviceSourcePins.swift`
- **小米云端与 MIoT 协议**：`Sources/MijiaCore/MiCloud/MiAccountsProvider.swift`、`Sources/MijiaCore/MiCloud/MiAccountLogin.swift`、`Sources/MijiaCore/MiCloud/MiCloudClient.swift`、`Sources/MijiaCore/MiCloud/MiCloudProvider.swift`、`Sources/MijiaCore/MiCloud/MiotSpec.swift`、`Sources/MijiaCore/MiCloud/MiotCommandMapper.swift`、`Sources/MijiaCore/MiCloud/MiotSynthesizer.swift`、`Sources/MijiaCore/MiCloud/DeviceClaims.swift`
- **Home Assistant 与局域网**：`Sources/MijiaCore/HADiscovery.swift`、`Sources/MijiaCore/HAHomeSnapshot.swift`、`Sources/MijiaCore/HAPlaintextConsent.swift`、`Sources/MijiaCore/MiCloud/LocalMiIOClient.swift`
- **电视与媒体播放**：`Sources/MijiaCore/MediaPlayback.swift`、`Sources/MijiaCore/MediaArtworkLoader.swift`
- **安全边界与凭据**：`Sources/MijiaCore/KeychainAndPrefs.swift`、`Sources/MijiaCore/CredentialVault.swift`、`Sources/MijiaCore/UpgradeCleanup150.swift`、`Sources/MijiaCore/ConnectionRemovalStore.swift`、`Sources/MijiaCore/SafetyMonitor.swift`、`Sources/MijiaCore/DiagnosticsSummary.swift`、`Sources/MijiaCore/ScreenLockPolicy.swift`、`Sources/MijiaCore/ManualControlPolicy.swift`、`Sources/MijiaCore/HotkeyShortcut.swift`
- **本地口令与 URL 控制**：`Sources/MijiaCore/CommandIntent.swift`、`Sources/MijiaCore/LocalIntentParser.swift`、`Sources/MijiaCore/AssistantEndpoint.swift`、`Sources/MijiaCore/AssistantDiffPreview.swift`、`Sources/MijiaCore/AppURLCommand.swift`、`Sources/MijiaCore/URLControls.swift`、`Sources/MijiaCore/UserHabitMemory.swift`
- **摄像机与实况**：`Sources/MijiaCore/CameraLiveHandoff.swift`、`Sources/MijiaCore/HAHLSPlaylistPolicy.swift`、`Sources/MijiaCore/MiCamera/`（米家 MISS 密码、帧头与 Annex B 解析，ADR-0027 阶段 0）
- **应用内更新与验签**：`Sources/MijiaCore/UpdateChecker.swift`、`Sources/MijiaCore/UpdateManifest.swift`、`Sources/MijiaCore/UpdateSignature.swift`、`Sources/MijiaCore/UpdateRollout.swift`、`Sources/MijiaCore/UpdateScheduler.swift`

## macOS 桌面端界面（`Sources/MenuBarMijiaApp/`）

- **应用入口与面板宿主**：`Sources/MenuBarMijiaApp/MenuBarMijiaApp.swift`、`Sources/MenuBarMijiaApp/MenuBarPanelController.swift`、`Sources/MenuBarMijiaApp/MenuBarPanelController+Presentation.swift`、`Sources/MenuBarMijiaApp/URLCommandHandler.swift`、`Sources/MenuBarMijiaApp/HotkeyAndNotificationManager.swift`、`Sources/MenuBarMijiaApp/HotkeyShortcutRecorder.swift`
- **控制中心面板（Classic）与共享壳层**：`Sources/MenuBarMijiaApp/Classic/ClassicControlCenterPanel.swift`、`Sources/MenuBarMijiaApp/Classic/ClassicControlCenterPanelChrome.swift`、`Sources/MenuBarMijiaApp/Classic/ClassicControlCenterPanelLayout.swift`、`Sources/MenuBarMijiaApp/Classic/ClassicThemeAndMotion.swift`、`Sources/MenuBarMijiaApp/PanelConnectionStatus.swift`、`Sources/MenuBarMijiaApp/PanelSearchRuntime.swift`、`Sources/MenuBarMijiaApp/PanelActivityCard.swift`、`Sources/MenuBarMijiaApp/PanelSplitTileShared.swift`、`Sources/MenuBarMijiaApp/ThemeAndMotion.swift`、`Sources/MenuBarMijiaApp/DesignTokens.swift`
- **卡片、抽屉、电视、设置与实况视频**：`Sources/MenuBarMijiaApp/Classic/ClassicDeviceCardView.swift`、`Sources/MenuBarMijiaApp/Classic/ClassicClimatePanelModule.swift`、`Sources/MenuBarMijiaApp/Classic/ClassicSensorCardView.swift`、`Sources/MenuBarMijiaApp/ApplianceDetailDrawer.swift`、`Sources/MenuBarMijiaApp/CoverDetailDrawer.swift`、`Sources/MenuBarMijiaApp/TVDetailDrawer.swift`、`Sources/MenuBarMijiaApp/AssistantCommandBar.swift`、`Sources/MenuBarMijiaApp/OnboardingGuideView.swift`、`Sources/MenuBarMijiaApp/SettingsWindowView.swift`、`Sources/MenuBarMijiaApp/CameraLivePanelController.swift`、`Sources/MenuBarMijiaApp/CameraHLSLoopbackRelay.swift`

## Windows 端前端与 Tauri 原生层（`windows/`）

- **核心业务与协议**：`windows/src/core/deviceLabels.ts`、`windows/src/core/miotFacetText.ts`、`windows/src/core/deviceIconSymbols.ts`、`windows/src/core/miAccountControl.ts`、`windows/src/core/haTransportGate.ts`、`windows/src/core/diagnosticsSummary.ts`、`windows/src/core/doorbell.ts`、`windows/src/core/models.ts`、`windows/src/core/homeProvider.ts`、`windows/src/core/dualSourceProvider.ts`、`windows/src/core/canonicalDeviceRegistry.ts`、`windows/src/core/homeAssistant.ts`、`windows/src/core/miAccountsStore.ts`、`windows/src/core/miCloudClient.ts`、`windows/src/core/miCloud/command.ts`、`windows/src/core/miCloud/deviceClaims.ts`、`windows/src/core/miCloud/synthesis.ts`、`windows/src/core/mediaPlayback.ts`、`windows/src/core/assistant.ts`、`windows/src/core/assistantDiffPreview.ts`、`windows/src/core/appUrlCommand.ts`、`windows/src/core/i18n.ts`、`windows/src/core/connectionRemoval.ts`、`windows/src/core/secureStore.ts`、`windows/src/core/upgradeCleanup.ts`
- **面板 UI 与动效（Classic）**：`windows/src/ui/app.ts`、`windows/src/ui/appLifecycle.ts`、`windows/src/ui/sourceEpoch.ts`、`windows/src/ui/sourceSwitch.ts`、`windows/src/ui/activityStackView.ts`、`windows/src/ui/safetySettingsView.ts`、`windows/src/ui/panelView.ts`、`windows/src/ui/panelTheme.ts`、`windows/src/ui/reconciler.ts`、`windows/src/ui/motionSpring.ts`、`windows/src/ui/liquidGlassSlider.ts`、`windows/src/ui/detailDrawers.ts`、`windows/src/ui/tvMediaDrawer.ts`、`windows/src/ui/diffPreviewView.ts`、`windows/src/ui/connectionsAndDiagView.ts`、`windows/src/ui/settings.ts`、`windows/src/ui/cameraLive.ts`、`windows/src/ui/speechGuard.ts`（外部链接队列、动态托盘摘要与启停撤销）、`windows/src/ui/styles.css`
- **Tauri Rust 宿主层**：`windows/src-tauri/src/main.rs`、`windows/src-tauri/src/desktop_shell.rs`、`windows/src-tauri/src/system_events.rs`、`windows/src-tauri/src/credentials.rs`、`windows/src-tauri/src/canonical_registry.rs`、`windows/src-tauri/src/home_assistant.rs`、`windows/src-tauri/src/ha_camera_proxy.rs`、`windows/src-tauri/src/single_instance.rs`（单实例转发、本地 IPC 与 URL 协议注册）、`windows/src-tauri/src/update.rs`、`windows/src-tauri/src/upgrade_cleanup.rs`、`windows/src-tauri/src/window.rs`
- **Windows 本地校验工具**：`windows/scripts/test-file.mjs`、`windows/scripts/verify-flyout-layout.mjs`

## 测试根目录

- **测试目录**：`Tests/MijiaCoreTests/`、`Tests/MenuBarMijiaAppTests/`、`Tests/Fixtures/`、`windows/tests/`

## 门禁、发版与协同脚本（`scripts/`）

- **主门禁与依赖复用**：`scripts/check.sh`、`scripts/shared_windows_deps.sh`、`scripts/ci_relevant_paths.sh`、`scripts/check_doc_links.py`、`scripts/check_capability_matrix.py`、`scripts/check_supported_devices.py`、`scripts/check_device_rules.py`、`scripts/check_workflows.py`
- **PR 与 Issue 协同**：`scripts/pr-ready.sh`、`scripts/ci-failures.sh`、`scripts/ci_errors.sh`
- **打包、更新与测试**：`scripts/build_app.sh`、`scripts/release.sh`、`scripts/check_release.sh`、`scripts/mirror_release.sh`、`scripts/linux-check/run.sh`
