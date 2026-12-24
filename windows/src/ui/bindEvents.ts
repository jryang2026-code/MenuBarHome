import {
  cancelPendingDiffPreview,
  confirmPendingDiffPreview,
} from "./diffPreviewView.js";
import {
  IntentReply,
  IntentValidator,
  ManualControlPolicy,
  ModelActionPolicy,
} from "../core/assistant.js";
import {
  type DeviceCommand, type DeviceIntent, type FacetControl, type SmartDevice,
  applianceModeStartsHeating, cameraSupportsLiveView, deviceCanTogglePower, hasDetailDrawer, isDeviceActiveOn,
  localizeApplianceFanLevel, localizeApplianceMode, localizeHvacMode, localizeNightShot,
  localizeFridgeMode, localizeSwingMode,
} from "../core/models.js";
import {
  type PanelHeight, DEFAULT_GLOBAL_SHORTCUT, PANEL_ANCHORS, applyPanelOpacity, localizeFanMode,
  normalizePanelOpacity, normalizeTileSize, scopedKey, withAliases,
} from "./panelPrefs.js";
import { togglePanelQuickDrawer } from "./panelQuickDrawer.js";
import { t, tr3 } from "../core/i18n.js";
import { formatTemperature, stepCelsius, toCelsius } from "../core/temperature.js";
import { finishMiSceneConfirmation } from "./sceneConfirmation.js";
import { invokeTauriVoid } from "./transport.js";
import { facetActionArguments, feedingConfirmationBannerText } from "../core/miCloud/feedAction.js";
import { bindDetailDrawerEvents, coverMotorRequiresConfirmation, ensureDrawerLifecycleListeners } from "./detailDrawers.js";
import {
  bindLiquidGlassSliders,
  clearSliderLiveValue,
  consumeSliderLiveValue,
  markSliderLiveValue,
} from "./liquidGlassSlider.js";
import { syncSlidingTabIndicators } from "./reconciler.js";
import { facetWriteEnabled, selectedPortionForControl } from "./facetViews.js";
import { facetTitle, facetValue } from "../core/miotFacetText.js";
import type { MenuMijiaWindowsApp } from "./app.js";
import { normalizeSearch } from "../core/panelSearch.js";
import { markSwitchAsLight, unmarkSwitchAsLight } from "../core/switchLightMarks.js";
import { isLocalLightGroupId } from "../core/localLightGroup.js";
import { toggleLocalLightGroupPower } from "./localLightGroupControl.js";
import { bindLocalLightGroupEvents } from "./localLightGroupViews.js";
import { bindPanelInput, finishPanelComposition } from "./panelKeyboard.js";
import { bindRoomOrderEditorEvents } from "./roomOrderEditor.js";
import {
  bindConnectionsAndDiagPanelEvents,
  copyDiagnosticsReportOnHost,
  retryTimedOutHaStopOnHost,
  setHaConnectionEnabledOnHost,
} from "./connectionsAndDiagView.js";
import { bindSensorHistoryEvents } from "./sensorHistoryView.js";
import { syncSettingsSaveHint } from "./settingsEvents.js";
import {
  rejectIfControlBlockedWhileLocked,
  shouldKeepPopoverPinned,
} from "./speechGuard.js";
import { buildHostCapabilityContext, isDualSourceEnabled } from "./cloudRefresh.js";
import { evaluateDeviceEntityWriteGate, evaluateIntentsWriteGate } from "../core/miAccountControl.js";
import {
  getUnsupportedLightEffects,
  sliderIsHighRisk,
  sliderUsesLAN,
  submitSliderWrite,
} from "./commandDispatch.js";
import {
  positionRoomBrowseMenu,
  resolveDeviceTileActionLayout,
} from "./panelSplitTiles.js";
import { hasAnyConnectedOrSelectedDataSource } from "./appLifecycle.js";
import { leaveDemoHome } from "./onboardingGuide.js";

function dispatchLiveLanSlider(
  host: MenuMijiaWindowsApp,
  slider: HTMLInputElement,
  value: number,
  slotKey: string,
  dev: SmartDevice,
  command: DeviceCommand,
  summary: string,
  intent?: DeviceIntent,
): void {
  if (sliderIsHighRisk(host, dev) || !sliderUsesLAN(host, command, dev)) return;
  markSliderLiveValue(slider, value);
  void submitSliderWrite(host, {
    slotKey,
    device: dev,
    command,
    summary,
    intent,
    isLiveInput: true,
    onFailure: () => clearSliderLiveValue(slider),
  });
}

function confirmHighRiskForHost(
  host: MenuMijiaWindowsApp,
  deviceId: string,
  command: DeviceCommand,
  label: string,
  explicit?: { readonly summary: string; readonly intent: DeviceIntent },
  bannerOverride?: string,
  primaryPower?: { readonly command: DeviceCommand; readonly summary: string; readonly intent: DeviceIntent },
): boolean {
  if (host.settings.connectionMode !== "demo" || isDualSourceEnabled(host)) {
    const activeId = host.devices.some((d) => d.id === deviceId) ? deviceId : null;
    const gateMsg = evaluateDeviceEntityWriteGate({
      targetKind: command.kind === "activateScene" ? "scene" : "device",
      targetIdOrEntityId: command.entityId || deviceId,
      resolvedActiveDeviceId: activeId,
      context: buildHostCapabilityContext(host),
      rejectUnknown: true,
      languagePreference: host.settings.interfaceLanguage,
    });
    if (gateMsg !== null) {
      host.clearPendingHighRisk();
      host.replyBanner = { text: gateMsg, source: t("控制失败"), isError: true };
      host.render();
      return false;
    }
  }
  const actionKey = JSON.stringify(command);
  const armed = host.pendingHighRisk;
  if (
    armed &&
    armed.deviceId === deviceId &&
    armed.actionKey === actionKey &&
    armed.sourceRevision === host.sourceRevision &&
    armed.expiresAtMs > Date.now()
  ) {
    host.clearPendingHighRisk();
    return true;
  }
  host.setPendingHighRisk({
    deviceId,
    actionKey,
    expiresAtMs: Date.now() + 8000,
    sourceRevision: host.sourceRevision,
    ...(explicit
      ? { confirm: { command, summary: explicit.summary, intent: explicit.intent } }
      : {}),
    ...(primaryPower ? { primaryPower } : {}),
  });
  const aliased = withAliases(host.layout, host.devices);
  const device = aliased.find((item) => item.id === deviceId);
  const hint = device && !bannerOverride ? ManualControlPolicy.wallSwitchLightHint(device) : null;
  host.replyBanner = {
    text:
      bannerOverride ??
      (explicit
        ? t("「{action}」属于高风险设备，确认后执行", { action: label })
        : t("「{action}」属于高风险设备，再点一次确认执行", { action: label })),
    source: t("需要确认"),
    ...(hint ? { hint } : {}),
  };
  host.render();
  return false;
}

export function toggleDeviceForHost(host: MenuMijiaWindowsApp, id: string): void {
  if (isLocalLightGroupId(id)) {
    void toggleLocalLightGroupPower(host, id);
    return;
  }
  const dev = host.devices.find((d) => d.id === id);
  if (!dev) {
    if (host.settings.connectionMode !== "demo" || isDualSourceEnabled(host)) {
      const gateMsg = evaluateDeviceEntityWriteGate({
        targetKind: "device",
        targetIdOrEntityId: id,
        resolvedActiveDeviceId: null,
        context: buildHostCapabilityContext(host),
        rejectUnknown: true,
        languagePreference: host.settings.interfaceLanguage,
      });
      if (gateMsg !== null) {
        host.clearPendingHighRisk();
        host.replyBanner = { text: gateMsg, source: t("控制失败"), isError: true };
        host.render();
      }
    }
    return;
  }
  if (dev.kind.kind === "sensor" || !deviceCanTogglePower(dev)) return;
  if (dev.kind.kind === "fridge") {
    host.expandedDeviceId = host.expandedDeviceId === id ? null : id;
    host.render();
    return;
  }
  if (host.waitingDeviceIds.has(id)) return;
  if (host.settings.connectionMode !== "demo" || isDualSourceEnabled(host)) {
    const gateMsg = evaluateDeviceEntityWriteGate({
      targetKind: "device",
      targetIdOrEntityId: dev.id,
      resolvedActiveDeviceId: dev.id,
      context: buildHostCapabilityContext(host),
      rejectUnknown: true,
      languagePreference: host.settings.interfaceLanguage,
    });
    if (gateMsg !== null) {
      host.clearPendingHighRisk();
      host.replyBanner = { text: gateMsg, source: t("控制失败"), isError: true };
      host.render();
      return;
    }
  }
  const aliased = withAliases(host.layout, host.devices);
  const aliasedDev = aliased.find((d) => d.id === dev.id) ?? dev;
  // A momentary plug button only fires an activation; macOS always sends `.power(true)`,
  // even when Home Assistant still reports the button as on (#9).
  const isMomentaryPlug =
    dev.kind.kind === "plug" && dev.kind.switchEntityId.startsWith("button.");
  const nextOn = isMomentaryPlug || !isDeviceActiveOn(dev);
  const powerIntent: DeviceIntent = { targetId: dev.id, operation: { kind: "power", isOn: nextOn } };
  const cmds = IntentValidator.commandsForIntent(powerIntent, dev);
  const firstCmd = cmds[0];
  if (!firstCmd) return;
  const summary = t(nextOn ? "已打开{name}" : "已关闭{name}", { name: aliasedDev.name });
  // Every manual toggle goes through the hazard table: a heater, plug, camera, vacuum or
  // generic card asks exactly like macOS `togglePrimary`. Stopping a moving cover is the one
  // cover de-escalation and never asks (#298, #143).
  const stopsMovingCover =
    dev.kind.kind === "cover" &&
    dev.kind.motion !== "stopped" &&
    dev.kind.pauseDescription !== null &&
    firstCmd.kind === "setSelectOption" &&
    firstCmd.option === dev.kind.pauseDescription;
  const hazard =
    dev.kind.kind === "cover"
      ? !stopsMovingCover &&
        coverMotorRequiresConfirmation(dev.kind.subtype, nextOn ? "open" : "close")
      : !stopsMovingCover &&
        ManualControlPolicy.requiresConfirmation(powerIntent, aliased);
  if (
    hazard &&
    !confirmHighRiskForHost(
      host,
      dev.id,
      firstCmd,
      t(nextOn ? "打开{name}" : "关闭{name}", { name: aliasedDev.name }),
      undefined,
      undefined,
      { command: firstCmd, summary, intent: powerIntent },
    )
  ) {
    return;
  }
  host.poppedDeviceId = dev.id;
  const waitsForCloud = host.settings.connectionMode !== "demo";
  if (waitsForCloud) {
    host.waitingDeviceIds.add(id);
    host.render();
  }
  void host.executeSingleCommand(
    dev,
    firstCmd,
    summary,
    powerIntent,
    waitsForCloud,
  ).finally(() => {
    if (!waitsForCloud) return;
    host.waitingDeviceIds.delete(id);
    host.render();
  });
}

function splitControlId(raw: string | undefined): [string, string] | null {
  if (!raw) return null;
  const sep = raw.indexOf("|");
  if (sep <= 0) return null;
  return [raw.slice(0, sep), raw.slice(sep + 1)];
}

function splitChoice(raw: string | undefined): [string, string, string] | null {
  if (!raw) return null;
  const first = raw.indexOf("|");
  const second = first < 0 ? -1 : raw.indexOf("|", first + 1);
  if (first <= 0 || second <= 0) return null;
  return [raw.slice(0, first), raw.slice(first + 1, second), raw.slice(second + 1)];
}

function matchDeviceColonAttrForHost(
  host: MenuMijiaWindowsApp,
  raw: string | undefined,
): { dev: SmartDevice; rest: string } | null {
  if (!raw) return null;
  let best: SmartDevice | null = null;
  for (const candidate of host.devices) {
    if (
      raw.startsWith(`${candidate.id}:`) &&
      raw.length > candidate.id.length + 1 &&
      (!best || candidate.id.length > best.id.length)
    ) {
      best = candidate;
    }
  }
  return best ? { dev: best, rest: raw.slice(best.id.length + 1) } : null;
}

function openCameraPrimary(host: MenuMijiaWindowsApp, id: string): void {
  const dev = host.devices.find((d) => d.id === id);
  if (!dev || dev.kind.kind !== "camera" || !dev.isOnline || !cameraSupportsLiveView(dev.kind)) return;
  if (!host.settings.blockControlWhileLocked || !window.__TAURI_INTERNALS__?.invoke) {
    if (deviceCanTogglePower(dev) && !dev.kind.isOn) toggleDeviceForHost(host, id);
    host.cameraLive.openCameraLiveView(id);
    return;
  }
  void (async () => {
    if (await rejectIfControlBlockedWhileLocked(host)) {
      const latestLocked = host.devices.find((d) => d.id === id);
      if (latestLocked && latestLocked.kind.kind === "camera" && latestLocked.isOnline && cameraSupportsLiveView(latestLocked.kind)) {
        host.cameraLive.openCameraLiveView(id, { alreadyCountedLockBlock: true });
      }
      return;
    }
    const latest = host.devices.find((d) => d.id === id);
    if (!latest || latest.kind.kind !== "camera" || !latest.isOnline || !cameraSupportsLiveView(latest.kind)) return;
    if (deviceCanTogglePower(latest) && !latest.kind.isOn) toggleDeviceForHost(host, id);
    host.cameraLive.openCameraLiveView(id);
  })();
}

function facetForHost(
  host: MenuMijiaWindowsApp,
  deviceId: string,
  controlId: string,
): { dev: SmartDevice; control: FacetControl } | null {
  const dev = host.devices.find((d) => d.id === deviceId);
  const control = host.deviceFacets[deviceId]?.find((item) => item.id === controlId);
  return dev && control ? { dev, control } : null;
}

function writeFacetForHost(
  host: MenuMijiaWindowsApp,
  deviceId: string,
  controlId: string,
  value: unknown,
): void {
  const found = facetForHost(host, deviceId, controlId);
  if (!found) return;
  const { dev, control } = found;
  if (!facetWriteEnabled(control, host.settings.allowAdvancedFacetWrites, dev.isOnline)) return;
  const target = control.target;
  if (!target) return;
  const isFeedAction =
    target.kind === "action" &&
    (control.portionArgumentIndex !== undefined ||
      control.fedToday !== undefined ||
      control.name.toLowerCase() === "pet-food-out");
  const portion =
    target.kind === "action" && (control.arguments?.length ?? 0) > 0
      ? selectedPortionForControl(deviceId, control)
      : null;
  const args = target.kind === "action" ? facetActionArguments(control, portion) : undefined;
  const command: DeviceCommand =
    target.kind === "action"
      ? {
          kind: "pressButton",
          entityId: target.entityId,
          ...(args && args.length > 0 ? { arguments: args } : {}),
        }
      : { kind: "setMiotProperty", entityId: target.entityId, piid: target.piid, value };
  const bannerOverride = isFeedAction
    ? feedingConfirmationBannerText(dev.name, control, portion)
    : undefined;
  const aliasedDev = withAliases(host.layout, [dev])[0] ?? dev;
  if (
    ManualControlPolicy.facetRequiresConfirmation(control, value, aliasedDev) &&
    !confirmHighRiskForHost(host, dev.id, command, facetTitle(control), undefined, bannerOverride)
  ) {
    return;
  }
  if (target.kind === "action") {
    const summary =
      isFeedAction && portion !== null
        ? t("已向{name}投喂 {count}", {
            name: dev.name,
            count: t("{count} 份", { count: portion }),
          })
        : t("已执行{name}的{control}", { name: dev.name, control: facetTitle(control) });
    void host.executeSingleCommand(dev, command, summary);
    return;
  }
  void host.executeSingleCommand(
    dev,
    command,
    t("已设置{name}的{control}为 {value}", {
      name: dev.name,
      control: facetTitle(control),
      value: facetValue({ ...control, value }),
    }),
  );
}

const DELEGATED_BUTTON_IDS = [
  "#btn-quick-drawer-toggle",
  "#btn-done-editing",
  "#btn-home-menu",
  "#btn-record-hotkey",
  "#btn-reset-hotkey",
  "#btn-retry-hotkey",
  "#btn-settings-quit",
  "#btn-toggle-grid",
  "#btn-toggle-hide-offline",
  "#btn-show-offline",
  "#btn-show-all-devices",
  "#btn-filter-active",
  "#btn-refresh", "#btn-footer-qr", "#btn-dismiss-banner", "#btn-diff-confirm", "#btn-diff-cancel",
  "#btn-empty-resync", "#btn-empty-reauth", "#btn-empty-switch-region", "#btn-empty-confirm-mi-home",
  "#btn-empty-copy-diagnostics", "#btn-empty-ha-reenable", "#btn-empty-ha-stop-retry", "#btn-empty-settings",
  "#btn-empty-all-homes", "#btn-settings", "#btn-undo",
  "#btn-prompt-save", "#btn-prompt-reset", "#btn-connection-status", "#btn-connection-action",
];

const DELEGATED_CLICK_SELECTOR = [
  ...DELEGATED_BUTTON_IDS,
  "[data-activity-mi-expiry-action]", "[data-toggle-device]", "[data-open-camera]", "[data-camera-live]",
  "[data-expand-device]", "[data-reveal-device]", "[data-body-device]", "[data-lighteffect]",
  "[data-acstep]", "[data-acfan]", "[data-acswing]", "[data-acmode]", "[data-fanpreset]", "[data-fanosc]",
  "[data-speakermute]", "[data-speakersleep]", "[data-speakerplaymusic]", "[data-speakerstopalarm]",
  "[data-cameramotion]", "[data-cameranight]", "[data-fridgemode]", "[data-fridgestep]",
  "[data-appliancetemp]", "[data-appliancemode]", "[data-appliancefan]", "[data-appliancelight]",
  "[data-applianceaction]", "[data-vacuumaction]", "[data-facet-toggle]", "[data-facet-select]",
  "[data-facet-action]", "[data-appearance]", "[data-interface-language]", "[data-temperature-unit]",
  "[data-panel-height]", "[data-panel-anchor]", "[data-long-tail-toggle]",
  "[data-home]", "[data-collapse]", "[data-set-size]", "[data-rename-device]",
  "[data-mark-switch-light]", "[data-unmark-switch-light]", "[data-start-editing]", "[data-prompt-cancel]",
  "[data-close-connection-details]", "[data-connection-settings]", "[data-connection-retry]",
  "[data-suggestion-id]", "[data-scene-cmd]", "[data-ha-scene]", "[data-proactive-id]",
  "[data-browse-room-id]", "[data-offline-drawer-toggle]", "[data-room]", "[data-kind]",
  "[data-home-summary-capsule]", "[data-mi-scene-answer]", "[data-high-risk-confirm]",
].join(",");

const delegatedHostsByRoot = new WeakMap<HTMLElement, { host: MenuMijiaWindowsApp; dispose: () => void }>();

function ensureDelegatedControlEvents(host: MenuMijiaWindowsApp): void {
  const existing = delegatedHostsByRoot.get(host.root);
  if (existing) {
    if (existing.host === host) return;
    existing.dispose();
  }
  const root = host.root;
  const confirmHighRisk = (
    deviceId: string,
    command: DeviceCommand,
    label: string,
    explicit?: { readonly summary: string; readonly intent: DeviceIntent },
    bannerOverride?: string,
  ): boolean => confirmHighRiskForHost(host, deviceId, command, label, explicit, bannerOverride);
  const applianceFor = (id: string) => {
    const dev = host.devices.find((d) => d.id === id);
    return dev && dev.kind.kind === "appliance" ? dev : null;
  };

  const readDelegatedSlider = (slider: HTMLInputElement) => {
    if (slider.dataset.brightness) {
      const dev = host.devices.find((d) => d.id === slider.dataset.brightness);
      if (!dev || dev.kind.kind !== "light") return null;
      const percent = Number(slider.value);
      return {
        slotKey: `${dev.id}.brightness`,
        dev,
        value: percent,
        command: { kind: "setLightBrightness", entityId: dev.kind.entityId, percent } as DeviceCommand,
        summary: t("已将{name}亮度设为 {percent}%", { name: dev.name, percent }),
        intent: { targetId: dev.id, operation: { kind: "brightness", percent } } as DeviceIntent,
      };
    }
    if (slider.dataset.colortemp) {
      const dev = host.devices.find((d) => d.id === slider.dataset.colortemp);
      if (!dev || dev.kind.kind !== "light") return null;
      const kelvin = Number(slider.value);
      return {
        slotKey: `${dev.id}.colortemp`,
        dev,
        value: kelvin,
        command: { kind: "setLightColorTemp", entityId: dev.kind.entityId, kelvin } as DeviceCommand,
        summary: t("已将{name}色温设为 {kelvin}K", { name: dev.name, kelvin }),
        intent: { targetId: dev.id, operation: { kind: "colorTemperature", kelvin } } as DeviceIntent,
      };
    }
    if (slider.dataset.fanpercent) {
      const dev = host.devices.find((d) => d.id === slider.dataset.fanpercent);
      if (!dev || dev.kind.kind !== "fan") return null;
      const percent = Math.max(1, Math.min(100, Math.round(Number(slider.value))));
      return {
        slotKey: `${dev.id}.fanpercent`,
        dev,
        value: percent,
        command: { kind: "setFanPercentage", entityId: dev.kind.entityId, percent } as DeviceCommand,
        summary: t("已将{name}风速设为 {speed}", { name: dev.name, speed: `${percent}%` }),
      };
    }
    if (slider.dataset.volume) {
      const dev = host.devices.find((d) => d.id === slider.dataset.volume);
      if (!dev || (dev.kind.kind !== "speaker" && dev.kind.kind !== "tv") || !dev.kind.volumeWritable) return null;
      const percent = Math.max(0, Math.min(100, Math.round(Number(slider.value))));
      return {
        slotKey: `${dev.id}.volume`,
        dev,
        value: percent,
        command: { kind: "mediaSetVolume", entityId: dev.kind.mediaEntityId, level: percent / 100 } as DeviceCommand,
        summary: t("已将{name}音量设为 {percent}%", { name: dev.name, percent }),
      };
    }
    return null;
  };

  const clearSearchQuery = (): void => {
    host.panelSearch.query = "";
    host.panelSearch.selectedDeviceId = null;
    host.panelSearch.explicitSelection = false;
    const searchInput = root.querySelector<HTMLInputElement>("#command-input");
    if (searchInput) searchInput.value = "";
  };
  const startQrLogin = (): void => {
    host.openSettingsSheet("connection");
    void host.startXiaomiQRLogin();
  };
  const setConnectionDetails = (open: boolean): void => {
    host.connectionDetailsOpen = open;
    host.render();
    if (open) root.querySelector<HTMLElement>("#cc-connection-details [data-close-connection-details]")?.focus();
    else root.querySelector<HTMLButtonElement>("#btn-connection-status")?.focus();
  };
  const runConnectionAction = (kind: string | undefined): void => {
    setConnectionDetails(false);
    if (kind === "qr") startQrLogin();
    else if (kind === "retryIdentity") void host.retryIdentityMigration();
    else if (kind === "retry") {
      if (host.identityMigrationDiagnostic) void host.retryIdentityMigration();
      else void host.refreshDevices(false, true);
    } else if (kind === "leaveDemo") leaveDemoHome(host);
    else if (!hasAnyConnectedOrSelectedDataSource(host) && host.settings.connectionMode !== "demo" && !host.settings.hasCompletedOnboarding) {
      host.activeSheet = "onboarding";
      invokeTauriVoid("set_pin_popover", { pin: host.shouldKeepPopoverPinned() });
      host.render();
    } else host.openSettingsSheet("connection");
  };
  const checkWriteGate = (intents: readonly DeviceIntent[], clearSuggestions = false): boolean => {
    if (host.settings.connectionMode === "demo" && !isDualSourceEnabled(host)) return true;
    const gateMsg = evaluateIntentsWriteGate({ intents, context: buildHostCapabilityContext(host), languagePreference: host.settings.interfaceLanguage });
    if (gateMsg === null) return true;
    if (clearSuggestions) host.pendingSuggestions = [];
    host.replyBanner = { text: gateMsg, source: t("控制失败"), isError: true };
    host.render();
    return false;
  };
  const saveAutoSetting = (after?: () => void): void => {
    syncSettingsSaveHint(host, "auto-saved");
    host.saveSettings();
    after?.();
    host.render();
  };

  const buttonHandlers: Readonly<Record<string, (btn: HTMLElement) => void>> = {
    "btn-quick-drawer-toggle": () => togglePanelQuickDrawer(host),
    "btn-done-editing": () => host.stopEditing(),
    "btn-home-menu": () => {
      host.isHomeMenuOpen = !host.isHomeMenuOpen;
      invokeTauriVoid("set_pin_popover", { pin: shouldKeepPopoverPinned(host) });
      host.render();
    },
    "btn-record-hotkey": () => { host.isRecordingHotkey = !host.isRecordingHotkey; host.hotkeyNeedsHint = false; host.render(); },
    "btn-reset-hotkey": () => {
      host.isRecordingHotkey = false;
      host.hotkeyNeedsHint = false;
      host.settings.globalHotkey = DEFAULT_GLOBAL_SHORTCUT;
      saveAutoSetting(() => { void host.applyGlobalHotkey(); });
    },
    "btn-retry-hotkey": () => { void host.applyGlobalHotkey(); },
    "btn-settings-quit": () => invokeTauriVoid("quit_app"),
    "btn-toggle-grid": () => { host.settings.isCompactGridMode = !host.settings.isCompactGridMode; host.saveSettings(); host.render(); },
    "btn-toggle-hide-offline": () => { host.settings.hideOfflineDevices = !host.settings.hideOfflineDevices; host.saveSettings(); host.render(); },
    "btn-show-offline": () => { host.settings.hideOfflineDevices = false; host.saveSettings(); host.render(); },
    "btn-show-all-devices": () => { host.selectRoom(null); host.animateEntrance = true; host.expandedDeviceId = null; host.render(); },
    "btn-filter-active": () => {
      if (normalizeSearch(host.panelSearch.query)) clearSearchQuery();
      host.toggleActiveFilter();
      host.animateEntrance = true;
      host.expandedDeviceId = null;
      host.render();
    },
    "btn-refresh": () => {
      if (host.settings.connectionMode === "homeAssistant" || (host.settings.connectionMode === "xiaomiCloud" && host.settings.miSession)) void host.refreshDevices(false, true);
      else host.render();
    },
    "btn-footer-qr": startQrLogin,
    "btn-empty-reauth": startQrLogin,
    "btn-dismiss-banner": () => { host.replyBanner = null; host.render(); },
    "btn-diff-confirm": () => { void confirmPendingDiffPreview(host); },
    "btn-diff-cancel": () => cancelPendingDiffPreview(host),
    "btn-empty-resync": () => { void host.refreshDevices(false, true); },
    "btn-empty-switch-region": () => host.openSettingsSheet("connection", "miCloudRegion"),
    "btn-empty-confirm-mi-home": () => host.openSettingsSheet("connection", "miAccount"),
    "btn-empty-copy-diagnostics": () => { void copyDiagnosticsReportOnHost(host); },
    "btn-empty-ha-reenable": () => { void setHaConnectionEnabledOnHost(host, true); },
    "btn-empty-ha-stop-retry": () => retryTimedOutHaStopOnHost(host),
    "btn-empty-settings": () => host.openSettingsSheet("connection"),
    "btn-empty-all-homes": () => host.selectHome(null),
    "btn-settings": (b) => { host.pipeline.recordTriggerOrigin(b); host.openSettingsSheet(); },
    "btn-undo": () => { void host.performUndo(); },
    "btn-prompt-save": () => host.savePrompt(root.querySelector<HTMLInputElement>("#prompt-input")?.value ?? ""),
    "btn-prompt-reset": () => host.savePrompt(""),
    "btn-connection-status": () => setConnectionDetails(!host.connectionDetailsOpen),
    "btn-connection-action": (b) => runConnectionAction(b.dataset.connectionAction),
  };

  const onClick = (event: Event): void => {
    const rawTarget = event.target as Element | null;
    if (!rawTarget || typeof rawTarget.closest !== "function") return;
    if (host.connectionDetailsOpen && rawTarget.closest(".cc-popover") && !rawTarget.closest("#cc-connection-details, #btn-connection-status")) {
      host.connectionDetailsOpen = false;
      host.render();
    }
    const btn = rawTarget.closest<HTMLElement>(DELEGATED_CLICK_SELECTOR);
    if (!btn || !root.contains(btn)) {
      if (host.isRoomBrowseMenuOpen && !rawTarget.closest(".cc-room-browse-wrap, [data-browse-room-menu]")) {
        host.isRoomBrowseMenuOpen = false;
        host.render();
      }
      return;
    }

    const ds = btn.dataset;
    if (ds.toggleDevice !== undefined) {
      event.stopPropagation();
      if (ds.toggleDevice) toggleDeviceForHost(host, ds.toggleDevice);
      return;
    }
    if (ds.openCamera !== undefined) {
      event.stopPropagation();
      host.pipeline.recordTriggerOrigin(btn);
      if (ds.openCamera) openCameraPrimary(host, ds.openCamera);
      return;
    }
    if (ds.cameraLive !== undefined) {
      event.stopPropagation();
      if (ds.cameraLive) host.cameraLive.openCameraLiveView(ds.cameraLive);
      return;
    }
    if (ds.expandDevice !== undefined) {
      event.stopPropagation();
      host.pipeline.recordTriggerOrigin(btn);
      const id = ds.expandDevice || null;
      const dev = id
        ? (host.devices.find((d) => d.id === id) ?? host.presentationDevices.find((d) => d.id === id))
        : null;
      if (!id || !dev || !dev.isOnline) return;
      host.expandedDeviceId = host.expandedDeviceId === id ? null : id;
      host.render();
      return;
    }
    if (ds.revealDevice !== undefined) {
      event.stopPropagation();
      const id = ds.revealDevice || null;
      if (!id) return;
      if (host.isEditingLayout) host.stopEditing();
      if (host.panelSearch.isComposing) finishPanelComposition(host);
      if (!host.presentationDevices.some((d) => d.id === id) && normalizeSearch(host.panelSearch.query)) clearSearchQuery();
      if (!host.presentationDevices.some((d) => d.id === id)) host.selectRoom(null);
      if (!host.presentationDevices.some((d) => d.id === id)) return;
      host.expandedDeviceId = id;
      host.render();
      root.querySelector<HTMLElement>(`[data-tile-id="${CSS.escape(id)}"]`)?.scrollIntoView?.({ block: "nearest" });
      return;
    }
    if (ds.longTailToggle !== undefined) {
      event.stopPropagation();
      host.isLongTailExpanded = !host.isLongTailExpanded;
      host.isRoomBrowseMenuOpen = false;
      host.render();
      root.querySelector<HTMLElement>("[data-long-tail-toggle]")?.focus({ preventScroll: true });
      return;
    }
    if (ds.offlineDrawerToggle !== undefined) {
      event.stopPropagation();
      host.isOfflineDrawerExpanded = !host.isOfflineDrawerExpanded;
      host.render();
      root.querySelector<HTMLElement>("[data-offline-drawer-toggle]")?.focus({ preventScroll: true });
      return;
    }
    if (ds.browseRoomId !== undefined) {
      event.stopPropagation();
      const roomId = ds.browseRoomId ?? null;
      host.isRoomBrowseMenuOpen = false;
      host.selectRoom(roomId, ds.browseRoomName || roomId || undefined);
      host.animateEntrance = true;
      host.expandedDeviceId = null;
      host.render();
      const activePill = root.querySelector<HTMLElement>(".cc-room-pill.is-active");
      activePill?.scrollIntoView({ inline: "center", block: "nearest", behavior: "smooth" });
      activePill?.focus({ preventScroll: true });
      return;
    }
    if (host.isRoomBrowseMenuOpen && !rawTarget.closest(".cc-room-browse-wrap, [data-browse-room-menu]")) {
      host.isRoomBrowseMenuOpen = false;
      host.render();
    }
    if (ds.activityMiExpiryAction !== undefined) {
      if (ds.activityMiExpiryAction === "accounts") host.openSettingsSheet("connection", "miMultiAccounts");
      else startQrLogin();
      return;
    }
    const idHandler = btn.id ? buttonHandlers[btn.id] : undefined;
    if (idHandler) { idHandler(btn); return; }
    if (ds.closeConnectionDetails !== undefined) { setConnectionDetails(false); return; }
    if (ds.connectionSettings !== undefined) { runConnectionAction("settings"); return; }
    if (ds.connectionRetry !== undefined) { runConnectionAction("retry"); return; }
    if (ds.promptCancel !== undefined) { host.closePrompt(); return; }
    if (ds.startEditing !== undefined) { host.ctxMenu = null; host.startEditing(); return; }
    if (ds.home !== undefined) {
      host.selectHome(ds.home || null);
      invokeTauriVoid("set_pin_popover", { pin: shouldKeepPopoverPinned(host) });
      return;
    }
    if (ds.collapse !== undefined) {
      const key = scopedKey(host.pageKey, ds.collapse);
      const set = new Set(host.layout.collapsed);
      if (set.has(key)) set.delete(key); else set.add(key);
      host.layout.collapsed = [...set];
      host.saveLayout();
      host.animateEntrance = !set.has(key);
      host.render();
      return;
    }
    if (ds.setSize !== undefined) {
      const sep = ds.setSize.lastIndexOf(":");
      const id = sep > 0 ? ds.setSize.slice(0, sep) : "";
      const size = sep > 0 ? ds.setSize.slice(sep + 1) : "";
      if (!id || !size) return;
      host.layout.tileSizes[scopedKey(host.pageKey, id)] = normalizeTileSize(size);
      host.saveLayout();
      host.ctxMenu = null;
      invokeTauriVoid("set_pin_popover", { pin: shouldKeepPopoverPinned(host) });
      host.render();
      return;
    }
    if (ds.renameDevice !== undefined) { host.openPrompt({ kind: "renameDevice", deviceId: ds.renameDevice }); return; }
    if (ds.markSwitchLight !== undefined) {
      const id = ds.markSwitchLight;
      const armed = host.pendingHighRisk;
      if (!id || !armed?.primaryPower || armed.deviceId !== id) return;
      const expired = armed.expiresAtMs <= Date.now();
      const stale = armed.sourceRevision !== host.sourceRevision;
      host.clearPendingHighRisk();
      if (expired) host.replyBanner = { text: t("确认已过期，请重新操作"), source: t("需要确认") };
      if (expired || stale) { host.render(); return; }
      const dev = host.devices.find((d) => d.id === id);
      const aliasedDev = withAliases(host.layout, host.devices).find((d) => d.id === id);
      if (!dev || !aliasedDev || !ManualControlPolicy.wallSwitchMayControlLight(aliasedDev) || host.waitingDeviceIds.has(id)) {
        host.render();
        return;
      }
      markSwitchAsLight(id);
      host.replyBanner = null;
      host.poppedDeviceId = dev.id;
      const waitsForCloud = host.settings.connectionMode !== "demo";
      if (waitsForCloud) host.waitingDeviceIds.add(id);
      host.render();
      void host.executeSingleCommand(dev, armed.primaryPower.command, armed.primaryPower.summary, armed.primaryPower.intent, waitsForCloud).finally(() => {
        if (!waitsForCloud) return;
        host.waitingDeviceIds.delete(id);
        host.render();
      });
      return;
    }
    if (ds.unmarkSwitchLight !== undefined) {
      if (!ds.unmarkSwitchLight) return;
      host.ctxMenu = null;
      unmarkSwitchAsLight(ds.unmarkSwitchLight);
      host.replyBanner = { text: t("已撤销标记，恢复二次确认"), source: t("需要确认") };
      host.render();
      return;
    }
    if (ds.suggestionId !== undefined) {
      const suggestion = host.pendingSuggestions.find((s) => s.id === ds.suggestionId);
      if (!suggestion) return;
      host.pendingDiffPreview = null;
      host.pendingSuggestions = host.pendingSuggestions.filter((s) => s.id !== suggestion.id);
      if (!checkWriteGate(suggestion.intents, true)) return;
      const aliasedDevices = withAliases(host.layout, host.devices);
      const intents = IntentValidator.sanitize(suggestion.intents, aliasedDevices, host.scenes);
      if (suggestion.id.startsWith("bare:on:") && intents.some((intent) => ManualControlPolicy.requiresConfirmation(intent, aliasedDevices))) {
        host.pendingSuggestions = ModelActionPolicy.chips(intents, null, "confirm:bare", aliasedDevices, host.scenes, true);
        const hint = ManualControlPolicy.wallSwitchLightHintForIntents(intents, aliasedDevices);
        host.replyBanner = { text: t("「{action}」属于高风险设备，再点一次确认执行", { action: IntentReply.describe(intents, aliasedDevices, host.scenes).replace(/^已/, "") }), source: t("需要确认"), ...(hint ? { hint } : {}) };
        host.render();
        return;
      }
      void host.executeIntents(intents, IntentReply.describe(intents, aliasedDevices, host.scenes), t("已确认"), { recordHabits: true });
      return;
    }
    if (ds.sceneCmd !== undefined) { if (ds.sceneCmd) void host.handleNaturalCommand(ds.sceneCmd); return; }
    if (ds.haScene !== undefined) {
      const sceneId = ds.haScene;
      if (!sceneId) return;
      const scene = host.scenes.find((item) => item.id === sceneId);
      if (!scene) {
        if (host.settings.connectionMode !== "demo" || isDualSourceEnabled(host)) {
          const gateMsg = evaluateDeviceEntityWriteGate({ targetKind: "scene", targetIdOrEntityId: sceneId, resolvedActiveDeviceId: null, context: buildHostCapabilityContext(host), rejectUnknown: true, languagePreference: host.settings.interfaceLanguage });
          if (gateMsg !== null) { host.replyBanner = { text: gateMsg, source: t("控制失败"), isError: true }; host.render(); }
        }
        return;
      }
      const intents: DeviceIntent[] = [{ targetId: scene.id, operation: { kind: "activateScene" } }];
      void host.executeIntents(intents, IntentReply.describe(intents, host.devices, host.scenes), t("本地直达"), { recordHabits: true });
      return;
    }
    if (ds.proactiveId !== undefined) {
      const suggestion = host.currentProactiveSuggestions().find((s) => s.id === ds.proactiveId);
      if (!suggestion || !checkWriteGate(suggestion.intents)) return;
      const aliasedDevices = withAliases(host.layout, host.devices);
      const intents = IntentValidator.sanitize(suggestion.intents, aliasedDevices, host.scenes);
      if (intents.length > 0) void host.executeIntents(intents, IntentReply.describe(intents, aliasedDevices, host.scenes), tr3("最近常用", "最近常用", "Recently Used"), { recordHabits: true });
      return;
    }
    if (ds.room !== undefined) {
      host.selectRoom(ds.roomId ?? null, ds.room);
      host.animateEntrance = true;
      host.expandedDeviceId = null;
      host.render();
      root.querySelector(".cc-room-pill.is-active")?.scrollIntoView({ inline: "center", block: "nearest", behavior: "smooth" });
      return;
    }
    if (ds.kind !== undefined) {
      const tag = host.kindTagFromDataset(ds.kind);
      if (!tag) return;
      host.selectDeviceKind(tag);
      host.animateEntrance = true;
      host.expandedDeviceId = null;
      host.render();
      root.querySelector(`[data-kind="${tag}"]`)?.scrollIntoView({ inline: "center", block: "nearest", behavior: "smooth" });
      return;
    }
    if (ds.homeSummaryCapsule !== undefined) {
      const tag = host.kindTagFromDataset(ds.homeSummaryTag);
      const targetDeviceId = ds.homeSummaryDevice?.trim() || null;
      if (ds.homeSummaryCapsule === "alerts") {
        if (host.activityCenter) host.activityCenter.isExpanded = true;
        if (targetDeviceId) {
          if (host.listCut.kind !== "all") host.selectRoom(null);
          host.expandedDeviceId = targetDeviceId;
          host.render();
          root.querySelector(`[data-device-id="${CSS.escape(targetDeviceId)}"]`)?.scrollIntoView({ block: "center", behavior: "smooth" });
        } else host.render();
      } else if (tag) {
        if (host.listCut.kind === "deviceKind" && host.listCut.tag === tag) host.selectRoom(null);
        else host.selectDeviceKind(tag);
        host.animateEntrance = true;
        host.expandedDeviceId = null;
        host.render();
      } else if (targetDeviceId) {
        host.expandedDeviceId = targetDeviceId;
        host.render();
      }
      return;
    }
    if (ds.miSceneAnswer !== undefined) {
      finishMiSceneConfirmation(host, ds.miSceneAnswer === "confirm");
      host.clearPendingHighRisk();
      host.replyBanner = null;
      host.render();
      return;
    }
    if (ds.highRiskConfirm !== undefined) {
      const id = ds.highRiskConfirm;
      if (!id) return;
      const armed = host.pendingHighRisk;
      if (host.settings.connectionMode !== "demo" || isDualSourceEnabled(host)) {
        const activeId = host.devices.some((d) => d.id === id) ? id : null;
        const gateMsg = evaluateDeviceEntityWriteGate({
          targetKind: armed?.confirm?.command.kind === "activateScene" ? "scene" : "device",
          targetIdOrEntityId: armed?.confirm?.command.entityId ?? id,
          resolvedActiveDeviceId: activeId,
          context: buildHostCapabilityContext(host),
          rejectUnknown: true,
          languagePreference: host.settings.interfaceLanguage,
        });
        if (gateMsg !== null) { host.clearPendingHighRisk(); host.replyBanner = { text: gateMsg, source: t("控制失败"), isError: true }; host.render(); return; }
      }
      if (!armed?.confirm || armed.deviceId !== id) return;
      const expired = armed.expiresAtMs <= Date.now();
      const stale = armed.sourceRevision !== host.sourceRevision;
      host.clearPendingHighRisk();
      if (expired) host.replyBanner = { text: t("确认已过期，请重新操作"), source: t("需要确认") };
      host.render();
      if (expired || stale) return;
      const dev = host.devices.find((d) => d.id === id);
      if (dev) void host.executeSingleCommand(dev, armed.confirm.command, armed.confirm.summary, armed.confirm.intent);
      return;
    }
    if (ds.bodyDevice !== undefined) {
      host.pipeline.recordTriggerOrigin(btn);
      const id = ds.bodyDevice;
      const dev = id
        ? (host.devices.find((d) => d.id === id) ?? host.presentationDevices.find((d) => d.id === id))
        : null;
      if (!id || !dev || !dev.isOnline) return;
      const facets = host.deviceFacets[id] ?? [];
      const actionLayout = resolveDeviceTileActionLayout(dev, facets, getUnsupportedLightEffects(host, id));
      if (actionLayout.kind === "readOnly") return;
      if (actionLayout.kind === "primaryOnly") {
        if (actionLayout.primary === "openCamera") openCameraPrimary(host, id); else toggleDeviceForHost(host, id);
        return;
      }
      if (actionLayout.kind === "adjustOnly") {
        if (hasDetailDrawer(dev, facets)) { host.expandedDeviceId = host.expandedDeviceId === id ? null : id; host.render(); }
        return;
      }
      if (hasDetailDrawer(dev, facets)) { host.expandedDeviceId = host.expandedDeviceId === id ? null : id; host.render(); }
      else if (actionLayout.primary === "openCamera") openCameraPrimary(host, id);
      else if (deviceCanTogglePower(dev)) toggleDeviceForHost(host, id);
      return;
    }
    if (ds.lighteffect !== undefined) {
      const dev = host.devices.find((d) => d.id === ds.lighteffect);
      const effect = ds.effect;
      if (dev && dev.kind.kind === "light" && effect) {
        void host.executeSingleCommand(dev, { kind: "setLightEffect", entityId: dev.kind.entityId, effect }, t("已切换{name}灯光模式", { name: dev.name }), { targetId: dev.id, operation: { kind: "lightEffect", effect } });
      }
      return;
    }
    if (ds.acstep !== undefined) {
      const matched = matchDeviceColonAttrForHost(host, ds.acstep);
      if (!matched) return;
      const { dev, rest: dir } = matched;
      if (dev.kind.kind !== "climate") return;
      const k = dev.kind;
      const step = stepCelsius(k.step || 1);
      const temperature = Math.min(k.maxTemp, Math.max(k.minTemp, Number((Math.round((k.targetTemperature + Number(dir) * step) / step) * step).toFixed(2))));
      const command: DeviceCommand = { kind: "setClimateTemperature", entityId: k.entityId, temperature };
      const intent: DeviceIntent = { targetId: dev.id, operation: { kind: "targetTemperature", celsius: temperature } };
      if (ManualControlPolicy.requiresConfirmation(intent, host.devices) && !confirmHighRisk(dev.id, command, t("设为 {temp}", { temp: formatTemperature(temperature) }))) return;
      void host.executeSingleCommand(dev, command, t("已将{name}设为 {temp}", { name: dev.name, temp: formatTemperature(temperature) }), intent);
      return;
    }
    if (ds.acfan !== undefined) {
      const matched = matchDeviceColonAttrForHost(host, ds.acfan);
      if (!matched) return;
      const { dev, rest: fanMode } = matched;
      if (dev.kind.kind !== "climate") return;
      const command: DeviceCommand = { kind: "setClimateFanMode", entityId: dev.kind.entityId, fanMode };
      const intent: DeviceIntent = { targetId: dev.id, operation: { kind: "fanSpeed", speed: fanMode } };
      if (ManualControlPolicy.requiresConfirmation(intent, host.devices) && !confirmHighRisk(dev.id, command, `${t("风速")} ${localizeFanMode(fanMode)}`)) return;
      void host.executeSingleCommand(dev, command, t("已将{name}风速设为 {speed}", { name: dev.name, speed: localizeFanMode(fanMode) }), intent);
      return;
    }
    if (ds.acswing !== undefined) {
      const matched = matchDeviceColonAttrForHost(host, ds.acswing);
      if (!matched || !matched.rest) return;
      const { dev, rest: swingMode } = matched;
      if (dev.kind.kind !== "climate") return;
      const command: DeviceCommand = { kind: "setSelectOption", entityId: dev.kind.entityId, option: swingMode };
      const intent: DeviceIntent = { targetId: dev.id, operation: { kind: "oscillation", enabled: swingMode.toLowerCase() !== "off" } };
      const localized = localizeSwingMode(swingMode);
      if (ManualControlPolicy.requiresConfirmation(intent, host.devices) && !confirmHighRisk(dev.id, command, `${t("摆风")} ${localized}`)) return;
      void host.executeSingleCommand(dev, command, t("已将{name}摆风设为 {mode}", { name: dev.name, mode: localized }), intent);
      return;
    }
    if (ds.acmode !== undefined) {
      const matched = matchDeviceColonAttrForHost(host, ds.acmode);
      if (!matched || !matched.rest) return;
      const { dev, rest: hvacMode } = matched;
      if (dev.kind.kind !== "climate") return;
      const command: DeviceCommand = { kind: "setClimateMode", entityId: dev.kind.entityId, hvacMode };
      const intent: DeviceIntent = { targetId: dev.id, operation: { kind: "hvacMode", mode: hvacMode } };
      if (ManualControlPolicy.requiresConfirmation(intent, host.devices) && !confirmHighRisk(dev.id, command, t("切换到{mode}", { mode: localizeHvacMode(hvacMode) }))) return;
      void host.executeSingleCommand(dev, command, t("已切换{name}模式", { name: dev.name }), intent);
      return;
    }
    if (ds.fanpreset !== undefined) {
      const matched = matchDeviceColonAttrForHost(host, ds.fanpreset);
      if (!matched || !matched.rest) return;
      const { dev, rest: presetMode } = matched;
      if (dev.kind.kind !== "fan") return;
      void host.executeSingleCommand(dev, { kind: "setFanPresetMode", entityId: dev.kind.entityId, presetMode }, t("已将{name}设为 {speed}", { name: dev.name, speed: IntentReply.fanSpeedLabel(presetMode) }), { targetId: dev.id, operation: { kind: "fanSpeed", speed: presetMode } });
      return;
    }
    if (ds.fanosc !== undefined) {
      const dev = host.devices.find((d) => d.id === ds.fanosc);
      if (!dev || dev.kind.kind !== "fan") return;
      const nextOsc = !dev.kind.isOscillating;
      void host.executeSingleCommand(dev, { kind: "setFanOscillating", entityId: dev.kind.entityId, oscillating: nextOsc }, t("已{action}{name}摇头", { action: nextOsc ? t("开启") : t("关闭"), name: dev.name }), { targetId: dev.id, operation: { kind: "oscillation", enabled: nextOsc } });
      return;
    }
    if (ds.speakermute !== undefined) {
      const dev = host.devices.find((d) => d.id === ds.speakermute);
      if (!dev || (dev.kind.kind !== "speaker" && dev.kind.kind !== "tv") || !dev.kind.muteSwitchEntityId) return;
      const next = !dev.kind.isMuted;
      void host.executeSingleCommand(dev, { kind: "setSwitch", entityId: dev.kind.muteSwitchEntityId, isOn: next }, t("已{action}{name}静音", { action: next ? t("开启") : t("关闭"), name: dev.name }));
      return;
    }
    if (ds.speakersleep !== undefined) {
      const dev = host.devices.find((d) => d.id === ds.speakersleep);
      if (!dev || dev.kind.kind !== "speaker" || !dev.kind.sleepModeEntityId) return;
      const next = !dev.kind.isSleepMode;
      void host.executeSingleCommand(dev, { kind: "setSwitch", entityId: dev.kind.sleepModeEntityId, isOn: next }, t("已{action}{name}睡眠模式", { action: next ? t("开启") : t("关闭"), name: dev.name }));
      return;
    }
    if (ds.speakerplaymusic !== undefined) {
      const dev = host.devices.find((d) => d.id === ds.speakerplaymusic);
      if (dev && dev.kind.kind === "speaker" && dev.kind.playMusicButtonId) void host.executeSingleCommand(dev, { kind: "pressButton", entityId: dev.kind.playMusicButtonId }, t("已触发：{action}", { action: t("播放音乐") }));
      return;
    }
    if (ds.speakerstopalarm !== undefined) {
      const dev = host.devices.find((d) => d.id === ds.speakerstopalarm);
      if (dev && dev.kind.kind === "speaker" && dev.kind.stopAlarmButtonId) void host.executeSingleCommand(dev, { kind: "pressButton", entityId: dev.kind.stopAlarmButtonId }, t("已触发：{action}", { action: t("停止闹钟") }));
      return;
    }
    if (ds.cameramotion !== undefined) {
      const dev = host.devices.find((d) => d.id === ds.cameramotion);
      if (!dev || dev.kind.kind !== "camera" || !dev.kind.motionDetectionEntityId) return;
      const nextMotion = !dev.kind.isMotionDetectionOn;
      void host.executeSingleCommand(dev, { kind: "setSwitch", entityId: dev.kind.motionDetectionEntityId, isOn: nextMotion }, t("已{action}{name}移动侦测", { action: nextMotion ? t("开启") : t("关闭"), name: dev.name }));
      return;
    }
    if (ds.cameranight !== undefined) {
      const matched = matchDeviceColonAttrForHost(host, ds.cameranight);
      if (matched && matched.rest && matched.dev.kind.kind === "camera") void host.executeSingleCommand(matched.dev, { kind: "setSelectOption", entityId: matched.dev.kind.entityId, option: matched.rest }, t("已将{name}设为{mode}", { name: matched.dev.name, mode: localizeNightShot(matched.rest) }));
      return;
    }
    if (ds.fridgemode !== undefined) {
      const matched = matchDeviceColonAttrForHost(host, ds.fridgemode);
      if (matched && matched.rest && matched.dev.kind.kind === "fridge" && matched.dev.kind.modeEntityId) void host.executeSingleCommand(matched.dev, { kind: "setSelectOption", entityId: matched.dev.kind.modeEntityId, option: matched.rest }, t("已将{name}设为{mode}", { name: matched.dev.name, mode: localizeFridgeMode(matched.rest) }));
      return;
    }
    if (ds.fridgestep !== undefined) {
      const matched = matchDeviceColonAttrForHost(host, ds.fridgestep);
      if (!matched || matched.dev.kind.kind !== "fridge") return;
      const [zone, deltaStr] = matched.rest.split(":");
      const delta = Number(deltaStr);
      if (!zone || !Number.isFinite(delta)) return;
      const isFreezer = zone === "freezer";
      const entityId = isFreezer ? matched.dev.kind.freezerTargetEntityId : matched.dev.kind.fridgeTargetEntityId;
      if (!entityId) return;
      const next = isFreezer ? Math.max(-24, Math.min(-15, matched.dev.kind.freezerTargetTemp + delta)) : Math.max(2, Math.min(8, matched.dev.kind.fridgeTargetTemp + delta));
      void host.executeSingleCommand(matched.dev, { kind: "setNumberValue", entityId, value: next }, t("已将{name}设为 {temp}", { name: matched.dev.name, temp: formatTemperature(next) }));
      return;
    }
    if (ds.appliancetemp !== undefined) {
      const pair = splitControlId(ds.appliancetemp);
      const dev = pair ? applianceFor(pair[0]) : null;
      if (!pair || !dev || dev.kind.kind !== "appliance" || !dev.kind.temperatureWritable || dev.kind.targetTemperature === null) return;
      const spec = dev.kind;
      const currentTemp = spec.targetTemperature;
      if (currentTemp === null) return;
      const step = stepCelsius(spec.step > 0 ? spec.step : 1);
      const next = Math.min(spec.maxTemp, Math.max(spec.minTemp, Number((Math.round((currentTemp + Number(pair[1]) * step) / step) * step).toFixed(2))));
      if (next === currentTemp) return;
      const command: DeviceCommand = { kind: "setClimateTemperature", entityId: spec.temperatureEntityId, temperature: next };
      if (spec.heats && next > currentTemp && !confirmHighRisk(dev.id, command, t("设为 {temp}", { temp: formatTemperature(next) }))) return;
      void host.executeSingleCommand(dev, command, t("已将{name}设为 {temp}", { name: dev.name, temp: formatTemperature(next) }));
      return;
    }
    if (ds.appliancemode !== undefined) {
      const pair = splitControlId(ds.appliancemode);
      const dev = pair ? applianceFor(pair[0]) : null;
      if (!pair || !dev || dev.kind.kind !== "appliance" || !dev.kind.modeWritable) return;
      const command: DeviceCommand = { kind: "setSelectOption", entityId: dev.kind.modeEntityId, option: pair[1] };
      if (dev.kind.heats && !dev.kind.isOn && applianceModeStartsHeating(pair[1]) && !confirmHighRisk(dev.id, command, t("切换到{mode}", { mode: localizeApplianceMode(pair[1]) }))) return;
      void host.executeSingleCommand(dev, command, t("已将{name}设为{mode}", { name: dev.name, mode: localizeApplianceMode(pair[1]) }));
      return;
    }
    if (ds.appliancefan !== undefined) {
      const pair = splitControlId(ds.appliancefan);
      const dev = pair ? applianceFor(pair[0]) : null;
      if (pair && dev && dev.kind.kind === "appliance" && dev.kind.fanLevel?.writable) void host.executeSingleCommand(dev, { kind: "setClimateFanMode", entityId: dev.kind.fanLevel.entityId, fanMode: pair[1] }, t("已将{name}风速调为 {level}", { name: dev.name, level: localizeApplianceFanLevel(pair[1]) }));
      return;
    }
    if (ds.appliancelight !== undefined) {
      const dev = ds.appliancelight ? applianceFor(ds.appliancelight) : null;
      if (!dev || dev.kind.kind !== "appliance" || !dev.kind.light?.writable) return;
      const isOn = !dev.kind.light.isOn;
      void host.executeSingleCommand(dev, { kind: "setSwitch", entityId: dev.kind.light.entityId, isOn }, isOn ? t("已打开{name}的灯光", { name: dev.name }) : t("已关闭{name}的灯光", { name: dev.name }));
      return;
    }
    if (ds.applianceaction !== undefined) {
      const pair = splitControlId(ds.applianceaction);
      const dev = pair ? applianceFor(pair[0]) : null;
      if (!pair || !dev || dev.kind.kind !== "appliance") return;
      const action = pair[1] === "start" ? dev.kind.startAction : pair[1] === "pause" ? dev.kind.pauseAction : dev.kind.stopAction;
      if (!action) return;
      const command: DeviceCommand = { kind: "pressButton", entityId: action.entityId };
      if (pair[1] === "start" && !confirmHighRisk(dev.id, command, t("开始{name}", { name: dev.name }))) return;
      void host.executeSingleCommand(dev, command, action.kind === "start" ? t("已开始{name}", { name: dev.name }) : action.kind === "pause" ? t("已暂停{name}", { name: dev.name }) : t("已停止{name}", { name: dev.name }));
      return;
    }
    if (ds.vacuumaction !== undefined) {
      const pair = splitControlId(ds.vacuumaction);
      if (!pair || (pair[1] !== "start" && pair[1] !== "pause" && pair[1] !== "returnToBase")) return;
      const dev = host.devices.find((d) => d.id === pair[0]);
      if (!dev || dev.kind.kind !== "vacuum") return;
      const command: DeviceCommand = { kind: "vacuumAction", entityId: dev.kind.entityId, action: pair[1] };
      const intent: DeviceIntent = { targetId: dev.id, operation: { kind: "power", isOn: pair[1] === "start" } };
      if (ManualControlPolicy.requiresConfirmation(intent, host.devices) && !confirmHighRisk(dev.id, command, t("开始清扫"))) return;
      void host.executeSingleCommand(dev, command, pair[1] === "start" ? t("已开始清扫{name}", { name: dev.name }) : pair[1] === "pause" ? t("已暂停{name}", { name: dev.name }) : t("已回充{name}", { name: dev.name }));
      return;
    }
    if (ds.facetToggle !== undefined) {
      const pair = splitControlId(ds.facetToggle);
      const found = pair ? facetForHost(host, pair[0], pair[1]) : null;
      if (pair && found) writeFacetForHost(host, pair[0], pair[1], !(found.control.value === true || found.control.value === 1));
      return;
    }
    if (ds.facetSelect !== undefined) {
      const choice = splitChoice(ds.facetSelect);
      const value = choice ? Number(choice[2]) : NaN;
      if (choice && Number.isFinite(value)) writeFacetForHost(host, choice[0], choice[1], value);
      return;
    }
    if (ds.facetAction !== undefined) {
      const pair = splitControlId(ds.facetAction);
      if (pair) writeFacetForHost(host, pair[0], pair[1], null);
      return;
    }
    if (ds.appearance !== undefined) {
      host.settings.appearance = ds.appearance === "light" || ds.appearance === "dark" ? ds.appearance : "system";
      saveAutoSetting();
    } else if (ds.interfaceLanguage !== undefined) {
      host.settings.interfaceLanguage = ds.interfaceLanguage === "zh-Hans" || ds.interfaceLanguage === "zh-Hant" || ds.interfaceLanguage === "en" ? ds.interfaceLanguage : "system";
      host.applyInterfaceLanguage();
      saveAutoSetting();
    } else if (ds.temperatureUnit !== undefined) {
      host.settings.temperatureUnit = ds.temperatureUnit === "celsius" || ds.temperatureUnit === "fahrenheit" ? ds.temperatureUnit : "system";
      host.applyTemperatureSetting();
      saveAutoSetting();
    } else if (ds.panelHeight !== undefined) {
      host.settings.panelHeight = ds.panelHeight as PanelHeight;
      saveAutoSetting(() => host.applyPanelHeight());
    } else if (ds.panelAnchor !== undefined) {
      const known = PANEL_ANCHORS.find((item) => item.id === ds.panelAnchor);
      if (!known) return;
      host.panelAnchor = known.id;
      syncSettingsSaveHint(host, "auto-saved");
      invokeTauriVoid("set_panel_placement", { anchor: known.id });
      host.render();
    }
  };

  const onInput = (event: Event): void => {
    const target = event.target as HTMLElement | null;
    if (!target || target.tagName !== "INPUT") return;
    const slider = target as HTMLInputElement;
    if (slider.classList.contains("cc-range")) syncRangeFill(slider);
    const next = readDelegatedSlider(slider);
    if (!next) return;
    dispatchLiveLanSlider(host, slider, next.value, next.slotKey, next.dev, next.command, next.summary, next.intent);
  };

  const SETTINGS_BOOL_BY_ID: Readonly<Record<string, "isCompactGridMode" | "climatePanel" | "hideOfflineDevices" | "hideGroupedLights" | "showQuickActionsBar" | "showHomeSummaryRow">> = {
    "settings-compact-grid": "isCompactGridMode",
    "settings-climate-panel": "climatePanel",
    "settings-hide-offline": "hideOfflineDevices",
    "settings-hide-grouped-lights": "hideGroupedLights",
    "settings-quick-actions": "showQuickActionsBar",
    "settings-home-summary-row": "showHomeSummaryRow",
  };

  const onChange = (event: Event): void => {
    const target = event.target as HTMLElement | null;
    if (!target || target.tagName !== "INPUT") return;
    const input = target as HTMLInputElement;
    const settingKey = SETTINGS_BOOL_BY_ID[input.id];
    if (settingKey) {
      host.settings[settingKey] = input.checked;
      syncSettingsSaveHint(host, "auto-saved");
      host.saveSettings();
      host.render();
      return;
    }
    if (input.id === "settings-enable-hotkey") {
      host.settings.enableGlobalHotkey = input.checked;
      host.isRecordingHotkey = false;
      host.hotkeyNeedsHint = false;
      syncSettingsSaveHint(host, "auto-saved");
      host.saveSettings();
      void host.applyGlobalHotkey();
      host.render();
      return;
    }
    if (input.dataset.actemp) {
      const dev = host.devices.find((d) => d.id === input.dataset.actemp);
      if (!dev || dev.kind.kind !== "climate") return;
      const rawCelsius = toCelsius(Number(input.value));
      const clampedCelsius = Math.min(dev.kind.maxTemp, Math.max(dev.kind.minTemp, rawCelsius));
      const temperature = Number(clampedCelsius.toFixed(2));
      const command: DeviceCommand = { kind: "setClimateTemperature", entityId: dev.kind.entityId, temperature };
      const intent: DeviceIntent = { targetId: dev.id, operation: { kind: "targetTemperature", celsius: temperature } };
      const summary = t("已将{name}设为 {temp}", { name: dev.name, temp: formatTemperature(temperature) });
      if (ManualControlPolicy.requiresConfirmation(intent, host.devices) && !confirmHighRisk(dev.id, command, t("设为 {temp}", { temp: formatTemperature(temperature) }), { summary, intent })) return;
      void submitSliderWrite(host, { slotKey: `${dev.id}.actemp`, device: dev, command, summary, intent });
      return;
    }
    if (input.dataset.facetNumber) {
      const pair = splitControlId(input.dataset.facetNumber);
      if (!pair) return;
      const value = Number(input.value);
      if (!Number.isFinite(value)) return;
      writeFacetForHost(host, pair[0], pair[1], value);
      return;
    }
    const next = readDelegatedSlider(input);
    if (!next || consumeSliderLiveValue(input, next.value)) return;
    void submitSliderWrite(host, {
      slotKey: next.slotKey,
      device: next.dev,
      command: next.command,
      summary: next.summary,
      intent: next.intent,
    });
  };

  root.addEventListener("click", onClick);
  root.addEventListener("input", onInput);
  root.addEventListener("change", onChange);
  const dispose = () => {
    root.removeEventListener("click", onClick);
    root.removeEventListener("input", onInput);
    root.removeEventListener("change", onChange);
    if (delegatedHostsByRoot.get(root)?.host === host) {
      delegatedHostsByRoot.delete(root);
    }
  };
  delegatedHostsByRoot.set(root, { host, dispose });
  host.registerDisposer(dispose);
}

export function bindEvents(host: MenuMijiaWindowsApp): void {
  ensureDelegatedControlEvents(host);
  ensureDrawerLifecycleListeners(host);
  bindLiquidGlassSliders(host.root);
  host.root
    .querySelectorAll<HTMLElement>(".cc-room-scroll, .cc-kind-scroll")
    .forEach((track) => {
      track.addEventListener("scroll", () => syncSlidingTabIndicators(track), { passive: true });
    });
  bindConnectionsAndDiagPanelEvents(host);
  bindPanelInput(host);
  host.bindAllOffControl();
  host.root.querySelectorAll<HTMLElement>("[data-close-menus]").forEach((el) => {
    el.addEventListener("pointerdown", (e) => {
      e.preventDefault();
      host.isHomeMenuOpen = false;
      host.ctxMenu = null;
      invokeTauriVoid("set_pin_popover", { pin: shouldKeepPopoverPinned(host) });
      host.render();
    });
  });
  bindRoomOrderEditorEvents(host);

  const promptInput = host.root.querySelector<HTMLInputElement>("#prompt-input");
  if (promptInput) {
    if (document.activeElement !== promptInput) { promptInput.focus(); promptInput.select(); }
    promptInput.addEventListener("keydown", (e) => {
      if (e.isComposing || e.keyCode === 229) return;
      if (e.key === "Enter") { e.preventDefault(); host.savePrompt(promptInput.value); }
      if (e.key === "Escape") { e.stopPropagation(); host.closePrompt(); }
    });
  }

  const opacitySlider = host.root.querySelector<HTMLInputElement>("#settings-panel-opacity");
  if (opacitySlider) {
    const applyOpacity = (): void => {
      host.settings.panelOpacity = normalizePanelOpacity(Number(opacitySlider.value));
      applyPanelOpacity(host.root, host.settings.panelOpacity);
      opacitySlider.setAttribute("aria-valuenow", String(host.settings.panelOpacity));
      const label = host.root.querySelector("#settings-panel-opacity-value");
      if (label) label.textContent = `${host.settings.panelOpacity}%`;
    };
    const showOpacityBadge = (): void => host.pipeline.updateSliderThumbBadge(opacitySlider, `${normalizePanelOpacity(Number(opacitySlider.value))}%`, true);
    const hideOpacityBadge = (): void => host.pipeline.updateSliderThumbBadge(opacitySlider, "", false);
    opacitySlider.addEventListener("pointerdown", showOpacityBadge);
    opacitySlider.addEventListener("input", () => { applyOpacity(); showOpacityBadge(); });
    opacitySlider.addEventListener("pointerup", hideOpacityBadge);
    opacitySlider.addEventListener("pointercancel", hideOpacityBadge);
    opacitySlider.addEventListener("blur", hideOpacityBadge);
    opacitySlider.addEventListener("change", () => { applyOpacity(); hideOpacityBadge(); syncSettingsSaveHint(host, "auto-saved"); host.saveSettings(); });
  }

  host.root.querySelector<HTMLButtonElement>("#btn-connection-status")?.addEventListener("keydown", (event) => {
    if (event.key !== "Enter" && event.key !== " ") return;
    event.preventDefault();
    event.stopPropagation();
    host.connectionDetailsOpen = !host.connectionDetailsOpen;
    host.render();
    if (host.connectionDetailsOpen) host.root.querySelector<HTMLElement>("#cc-connection-details [data-close-connection-details]")?.focus();
    else host.root.querySelector<HTMLButtonElement>("#btn-connection-status")?.focus();
  });

  const browseRoomTrigger = host.root.querySelector<HTMLElement>("[data-browse-room-toggle]");
  const browseRoomMenu = host.root.querySelector<HTMLElement>("[data-browse-room-menu]");
  let pointerDownInsideRoomBrowse = false;
  const markRoomBrowsePointerDown = (): void => {
    pointerDownInsideRoomBrowse = true;
    (host.root.ownerDocument.defaultView ?? window).setTimeout(() => { pointerDownInsideRoomBrowse = false; }, 0);
  };
  const isInsideRoomBrowse = (node: Node | null): boolean =>
    Boolean(node && node.nodeType === 1 && typeof (node as Element).closest === "function" && (node as Element).closest(".cc-room-browse-wrap, [data-browse-room-menu]"));
  const onRoomBrowseFocusOut = (e: FocusEvent): void => {
    if (!host.isRoomBrowseMenuOpen || pointerDownInsideRoomBrowse) return;
    const related = e.relatedTarget as Node | null;
    if (related) {
      if (!isInsideRoomBrowse(related)) { host.isRoomBrowseMenuOpen = false; host.render(); }
      return;
    }
    queueMicrotask(() => {
      if (!host.isRoomBrowseMenuOpen || pointerDownInsideRoomBrowse) return;
      if (!isInsideRoomBrowse(host.root.ownerDocument.activeElement)) { host.isRoomBrowseMenuOpen = false; host.render(); }
    });
  };
  const toggleRoomBrowseMenu = (focusFirstItem: boolean): void => {
    const nextOpen = !host.isRoomBrowseMenuOpen;
    host.isRoomBrowseMenuOpen = nextOpen;
    host.render();
    host.root.querySelector<HTMLElement>(nextOpen && focusFirstItem ? "[data-browse-room-menu] [data-browse-room-id]" : "[data-browse-room-toggle]")?.focus({ preventScroll: true });
  };
  if (browseRoomTrigger) {
    browseRoomTrigger.addEventListener("pointerdown", markRoomBrowsePointerDown);
    browseRoomTrigger.addEventListener("mousedown", markRoomBrowsePointerDown);
    browseRoomTrigger.addEventListener("focusout", onRoomBrowseFocusOut);
    browseRoomTrigger.addEventListener("click", (e) => { e.stopPropagation(); toggleRoomBrowseMenu(true); });
    browseRoomTrigger.addEventListener("keydown", (e) => {
      if (e.key === "ArrowDown" && !host.isRoomBrowseMenuOpen) { e.preventDefault(); e.stopPropagation(); toggleRoomBrowseMenu(true); }
    });
  }
  if (browseRoomMenu) {
    const syncRoomBrowsePosition = (): void => {
      if (host.isRoomBrowseMenuOpen && !positionRoomBrowseMenu(host.root)) { host.isRoomBrowseMenuOpen = false; host.render(); }
    };
    syncRoomBrowsePosition();
    host.root.querySelector<HTMLElement>(".cc-scroll-area")?.addEventListener("scroll", syncRoomBrowsePosition, { passive: true });
    (host.root.ownerDocument.defaultView ?? window).addEventListener("resize", syncRoomBrowsePosition);
    browseRoomMenu.addEventListener("pointerdown", markRoomBrowsePointerDown);
    browseRoomMenu.addEventListener("mousedown", markRoomBrowsePointerDown);
    browseRoomMenu.addEventListener("focusout", onRoomBrowseFocusOut);
    browseRoomMenu.addEventListener("keydown", (e) => {
      const items = Array.from(browseRoomMenu.querySelectorAll<HTMLElement>("[data-browse-room-id]"));
      if (items.length === 0) return;
      const activeIdx = items.indexOf(browseRoomMenu.ownerDocument.activeElement as HTMLElement);
      const nextIdx = e.key === "ArrowDown" ? activeIdx + 1 : e.key === "ArrowUp" ? (activeIdx < 0 ? items.length - 1 : activeIdx - 1) : e.key === "Home" ? 0 : e.key === "End" ? items.length - 1 : -1;
      if (nextIdx === -1) return;
      e.preventDefault();
      e.stopPropagation();
      const normalized = ((nextIdx % items.length) + items.length) % items.length;
      items.forEach((item, idx) => item.setAttribute("tabindex", idx === normalized ? "0" : "-1"));
      items[normalized]?.focus({ preventScroll: true });
    });
  }

  host.root.querySelectorAll<HTMLElement>(".cc-room-scroll").forEach((strip) => {
    strip.addEventListener("wheel", (e) => {
      if (Math.abs(e.deltaY) > Math.abs(e.deltaX) && strip.scrollWidth > strip.clientWidth) {
        e.preventDefault();
        strip.scrollLeft += e.deltaY;
      }
    }, { passive: false });
  });

  bindDetailDrawerEvents(host, {
    splitControlId,
    splitChoice,
    facetFor: (deviceId, controlId) => facetForHost(host, deviceId, controlId),
    confirmHighRisk: (deviceId, command, label) =>
      confirmHighRiskForHost(host, deviceId, command, label),
  });

  host.cameraLive.bindEvents();
  host.bindSettingsEvents();
  bindSensorHistoryEvents(host);
  bindLocalLightGroupEvents(host);
  syncAllRanges(host.root);
}

  function syncRangeFill(slider: HTMLInputElement): void {
    const min = Number(slider.min || 0);
    const max = Number(slider.max || 100);
    const val = Number(slider.value || 0);
    const pct = max > min ? Math.max(0, Math.min(100, ((val - min) / (max - min)) * 100)) : 0;
    slider.style.setProperty("--val", `${pct}%`);
  }

  function syncAllRanges(scope: ParentNode): void {
    scope.querySelectorAll<HTMLInputElement>("input.cc-range").forEach((slider) => {
      syncRangeFill(slider);
    });
  }

