import { t, tr3 } from "../core/i18n.js";
import { trText } from "../core/quickActions.js";
import { normalizeMiCloudRegion } from "../core/miCloudClient.js";
import {
  canConfigureAllOff,
  joinsAllOffByDefault,
  type EnvironmentReading,
  type FacetControl,
  type HomeScene,
  type SmartDevice,
} from "../core/models.js";
import {
  credentialsFromSettings,
  secureStoreDelete,
} from "../core/secureStore.js";
import {
  clearCachedXiaomiTopology,
  clearPersistedMiSessionExpired,
} from "../core/pollingPolicy.js";
import { type HomeOption, type LayoutPrefs } from "./panelPrefs.js";
import type { ConnectionMode, PendingHighRiskConfirmation, PersistedSettings, ReplyBannerState } from "./appTypes.js";
import { demoDevices, demoScenes } from "./demo.js";
import { clearHostSessionAndDualSourceState, submitServiceEndpoints } from "./appLifecycle.js";
import { haCacheIfEnabled, isDualSourceEnabled, isHostHaEnabled } from "./cloudRefresh.js";
import { haConnectionScope, removeDisconnectedHaFromSelection } from "../core/miAccountControl.js";
import { clearConnectionRemovals, pendingConnectionRemovalScopes } from "../core/connectionRemoval.js";
import { clearActiveHaEndpoint, clearHaScopeLifecycle, normalizeHomeAssistantScopeUrl } from "../core/haTransportGate.js";
import type { MenuMijiaWindowsApp } from "./app.js";
import {
  mountOnboardingGuide,
  type OnboardingRenderViewHost,
} from "./onboardingGuide.js";
import { writeSettingsForStorage } from "./settings.js";
import { setPendingMiVaultDeletion } from "./speechGuard.js";
import { switchSource, type SourceSwitchHost } from "./sourceSwitch.js";
import { escapeHtmlFallback } from "./dom.js";
import { invokeTauriVoid } from "./transport.js";
import { bindSafetySettingsEvents } from "./safetySettingsView.js";
import { bindConnectionsAndDiagEvents, copyDiagnosticsReportOnHost, type ConnectionsAndDiagHost } from "./connectionsAndDiagView.js";
import {
  clearSettingsHighlight,
  getSettingsTabSpec,
  highlightSettingsAnchor,
  normalizeSettingsTab,
  resolveSettingsAnchorTab,
  type SettingsAnchor,
  type SettingsTab,
} from "./settingsViews.js";
import { normalizeHaEndpoint } from "./haEndpoint.js";
import {
  cancelHomeAssistantDiscovery,
  discoverHomeAssistantOnLan,
  haDiscoveryFailureStatus,
  renderHaDiscoveredCandidates,
  resolveHaDiscoveryOutcome,
  type HaDiscoveredInstance,
} from "./haDiscovery.js";
import type { GitHubRelease } from "../core/updateChecker.js";

export interface SettingsEventsHost extends SourceSwitchHost {
  readonly root: HTMLElement;
  readonly settings: PersistedSettings;
  readonly cameraLive: {
    readonly activeLiveCameraId: string | null;
    closeCameraLiveView(): void;
  };
  devices: SmartDevice[];
  scenes: HomeScene[];
  environmentReadings: EnvironmentReading[];
  homes: HomeOption[];
  readonly layout: LayoutPrefs;
  readonly isStandaloneSettingsWindow?: boolean;
  activeSheet: "none" | "onboarding" | "settings";
  settingsTab: SettingsTab;
  availableUpdate: GitHubRelease | null;
  cloudValuesStale: boolean;
  /** 更多设置 rows from the latest snapshot; a backend switch drops them (#5). */
  deviceFacets: Readonly<Record<string, readonly FacetControl[]>>;
  /** A high-risk write armed by its first tap; a backend switch disarms it. */
  pendingHighRisk: PendingHighRiskConfirmation | null;
  clearPendingHighRisk(options?: { readonly syncPin?: boolean }): void;
  groupOwnerByMemberDid: Map<string, string>;
  hotkeyNeedsHint: boolean;
  isRecordingHotkey: boolean;
  replyBanner: ReplyBannerState | null;
  selectRoom(roomId: string | null, roomName?: string): void;
  checkForAppUpdate(manual: boolean): Promise<void>;
  handleNaturalCommand(raw: string): Promise<void>;
  openSettingsSheet(tab?: SettingsTab, anchor?: SettingsAnchor): void;
  openUpdatePage(): void;
  refreshDevices(silent?: boolean): Promise<void>;
  refreshHADevices(silent?: boolean): Promise<void>;
  render(): void;
  saveSettings(force?: boolean, onboardingProof?: string): void;
  shouldKeepPopoverPinned(): boolean;
  signOutXiaomiAccount(): void;
  startUpdateInstall(): Promise<void>;
  startXiaomiQRLogin(options?: { enableDualSource?: boolean }): Promise<void>;
  escapeHtml?(value: string): string;
  /** False while startup credential hydration is still reading the vault. */
  readonly timerCredentialsReady?: boolean;
}

interface SettingsUiSessionState {
  launchAtLoginSynced: boolean;
  haDiscovering: boolean;
  haDiscoverGeneration: number;
  haDiscoverResults: readonly HaDiscoveredInstance[];
  haDiscoverStatus: { text: string; isError: boolean } | null;
}

const settingsSessionByHost = new WeakMap<object, SettingsUiSessionState>();

function getSettingsSession(host: object): SettingsUiSessionState {
  let state = settingsSessionByHost.get(host);
  if (!state) {
    state = {
      launchAtLoginSynced: false,
      haDiscovering: false,
      haDiscoverGeneration: 0,
      haDiscoverResults: [],
      haDiscoverStatus: null,
    };
    settingsSessionByHost.set(host, state);
  }
  return state;
}

function cancelSettingsHaDiscovery(session: SettingsUiSessionState, clearResults: boolean): void {
  session.haDiscoverGeneration += 1;
  if (session.haDiscovering) {
    session.haDiscovering = false;
    cancelHomeAssistantDiscovery();
  }
  if (clearResults) {
    session.haDiscoverResults = [];
    session.haDiscoverStatus = null;
  }
}

function escapeSettingsHtml(host: SettingsEventsHost, raw: string): string {
  const hostEscape = (host as { escapeHtml?: (value: string) => string }).escapeHtml;
  if (typeof hostEscape === "function") return hostEscape(raw);
  return escapeHtmlFallback(raw);
}

function syncSettingsHaDiscoveryUi(host: SettingsEventsHost, session: SettingsUiSessionState): void {
  const discoverBtn = host.root.querySelector<HTMLButtonElement>("#btn-settings-discover-ha");
  if (discoverBtn) {
    discoverBtn.disabled = session.haDiscovering;
    discoverBtn.textContent = session.haDiscovering ? t("正在查找…") : t("在局域网中查找");
  }
  const statusEl = host.root.querySelector<HTMLElement>("#settings-ha-discover-status");
  if (statusEl) {
    if (session.haDiscoverStatus) {
      statusEl.hidden = false;
      statusEl.textContent = session.haDiscoverStatus.text;
      statusEl.classList.toggle("is-error", session.haDiscoverStatus.isError);
    } else {
      statusEl.hidden = true;
      statusEl.textContent = "";
      statusEl.classList.remove("is-error");
    }
  }
  const candidatesEl = host.root.querySelector<HTMLElement>("#settings-ha-candidates");
  if (candidatesEl) {
    if (session.haDiscoverResults.length > 0) {
      candidatesEl.hidden = false;
      candidatesEl.innerHTML = renderHaDiscoveredCandidates(
        session.haDiscoverResults,
        (value) => escapeSettingsHtml(host, value),
        "data-settings-ha-candidate",
      );
    } else {
      candidatesEl.hidden = true;
      candidatesEl.innerHTML = "";
    }
  }
}

export async function syncLaunchAtLoginFromSystem(host: SettingsEventsHost): Promise<boolean> {
  const invoke = typeof window !== "undefined" ? window.__TAURI_INTERNALS__?.invoke : undefined;
  if (!invoke) return host.settings.launchAtLogin;
  try {
    const actual = await invoke<unknown>("get_launch_at_login");
    if (typeof actual === "boolean" && actual !== host.settings.launchAtLogin) {
      host.settings.launchAtLogin = actual;
      host.saveSettings();
      const box = host.root.querySelector<HTMLInputElement>("#settings-launch-at-login");
      if (box) {
        box.checked = actual;
        box.defaultChecked = actual;
      }
    }
    return host.settings.launchAtLogin;
  } catch {
    return host.settings.launchAtLogin;
  }
}

export function hasUnsavedSettingsChanges(host: SettingsEventsHost): boolean {
  const root = host.root;
  if (!root.querySelector(".cc-settings-sheet")) return false;

  const haUrl = root.querySelector<HTMLInputElement>("#settings-ha-url");
  if (haUrl && normalizeHaEndpoint(haUrl.value) !== normalizeHaEndpoint(host.settings.haBaseURL)) {
    return true;
  }

  const haRemoteUrl = root.querySelector<HTMLInputElement>("#settings-ha-remote-url");
  if (haRemoteUrl && normalizeHaEndpoint(haRemoteUrl.value) !== normalizeHaEndpoint(host.settings.haRemoteURL ?? "")) {
    return true;
  }

  const haToken = root.querySelector<HTMLInputElement>("#settings-ha-token");
  if (haToken && haToken.value.trim() !== host.settings.haToken.trim()) {
    return true;
  }

  return false;
}

function clearRevokedCredentialInputs(root: HTMLElement): void {
  for (const selector of ["#settings-ha-url", "#settings-ha-remote-url", "#settings-ha-token"]) {
    const field = root.querySelector<HTMLInputElement>(selector);
    if (field) {
      field.value = "";
      field.defaultValue = "";
    }
  }
}

export async function signOutAndRevokeAll(host: SettingsEventsHost): Promise<void> {
  setPendingMiVaultDeletion(true);
  // Revoke-all supersedes any single-connection removal: everything is being wiped here, and a
  // stale record would keep a later sign-in disabled by the removal overlay (P2c-W).
  clearConnectionRemovals();
  if (host.cameraLive.activeLiveCameraId !== null) {
    host.cameraLive.closeCameraLiveView();
  }
  switchSource(host, "settings-sign-out-revoke-all");
  host.clearPendingHighRisk();

  host.settings.miSession = null;
  host.settings.cachedXiaomiDevices = [];
  host.settings.selectedHomeId = null;
  (host as { miSessionExpired?: boolean }).miSessionExpired = false;
  (host as { miLoginRefusedAccountIds?: Set<string> }).miLoginRefusedAccountIds?.clear();
  clearPersistedMiSessionExpired();
  clearCachedXiaomiTopology(host);
  host.cloudValuesStale = false;
  (host as { expandedDeviceId?: string | null }).expandedDeviceId = null;
  (host as { waitingDeviceIds?: Set<string> }).waitingDeviceIds?.clear();
  (host as { unresolvedRoomDids?: Set<string> }).unresolvedRoomDids?.clear();
  (host as { qrTicket?: unknown }).qrTicket = null;
  (host as { qrPhase?: string }).qrPhase = "idle";
  (host as { qrStatusText?: string }).qrStatusText = t(
    "点击下方按钮获取安全二维码，用手机「米家 App → 扫一扫」即可同步真实全屋设备。",
  );

  const oldHaScope = haConnectionScope(host.settings.haBaseURL, host.settings.haToken);
  clearHaScopeLifecycle(oldHaScope);
  removeDisconnectedHaFromSelection(null);

  host.settings.haBaseURL = "";
  host.settings.haRemoteURL = "";
  host.settings.haToken = "";
  host.settings.cachedHAHome = null;

  const session = getSettingsSession(host);
  cancelSettingsHaDiscovery(session, true);

  host.settings.connectionMode = "demo";
  host.devices = demoDevices();
  host.scenes = demoScenes();
  host.environmentReadings = [];
  host.homes = [];
  host.groupOwnerByMemberDid = new Map();
  host.deviceFacets = {};
  host.selectRoom(null);

  const appHost = host as unknown as MenuMijiaWindowsApp;
  const vault = (host as unknown as Partial<MenuMijiaWindowsApp>).credentialVault;
  const revokeMultiAndDualPromise = clearHostSessionAndDualSourceState(appHost, { revokeAll: true });

  const successBanner: ReplyBannerState = {
    text: tr3(
      "已退出所有账号并清除全部密钥",
      "已登出所有帳號並清除全部金鑰",
      "Signed out of all accounts and cleared all saved credentials",
    ),
    source: tr3("安全清理", "安全清理", "Security"),
  };
  host.replyBanner = successBanner;

  writeSettingsForStorage(host.settings);
  if (typeof (host as unknown as Partial<MenuMijiaWindowsApp>).noteServiceEndpointFailure === "function") {
    submitServiceEndpoints(appHost, true);
  } else if (!vault) {
    host.saveSettings(true);
  }
  clearRevokedCredentialInputs(host.root);
  host.render();

  try {
    await revokeMultiAndDualPromise;
    if (vault) {
      await vault.persist(credentialsFromSettings(host.settings));
      await vault.deleteMiSession();
    }
    const slotNames = ["mi_session" as const, "ha_token" as const];
    const results = await Promise.allSettled(slotNames.map((slot) => secureStoreDelete(slot)));
    const failure = results.find(
      (result): result is PromiseRejectedResult => result.status === "rejected",
    );
    if (failure) throw failure.reason;

    setPendingMiVaultDeletion(false);
    host.replyBanner = successBanner;
    clearRevokedCredentialInputs(host.root);
    host.render();
  } catch (error: unknown) {
    const detail = error instanceof Error && error.message.trim() ? ` (${error.message.trim()})` : "";
    host.replyBanner = {
      text: `${tr3(
        "无法从系统凭据库完全清除密钥，请检查系统凭据设置后重试",
        "無法從系統憑據庫完全清除金鑰，請檢查系統憑據設定後重試",
        "Could not remove all credentials from the OS credential vault; please retry",
      )}${detail}`,
      source: t("出错提示"),
      isError: true,
    };
    clearRevokedCredentialInputs(host.root);
    host.render();
  }
}

function closeSettingsSheetImmediate(host: SettingsEventsHost): void {
  cancelSettingsHaDiscovery(getSettingsSession(host), true);
  syncSettingsSaveHint(host, "reset");
  clearSettingsHighlight(host.root);
  const hasRealTauriWindow =
    typeof window !== "undefined" &&
    Boolean((window as { __TAURI_INTERNALS__?: { metadata?: unknown } }).__TAURI_INTERNALS__?.metadata);
  if (host.isStandaloneSettingsWindow && hasRealTauriWindow) {
    invokeTauriVoid("close_settings_window");
    return;
  }
  host.activeSheet = "none";
  host.isRecordingHotkey = false;
  host.hotkeyNeedsHint = false;
  invokeTauriVoid("set_pin_popover", { pin: host.shouldKeepPopoverPinned() });
  host.render();
}

function settingsUnsavedConfirm(host: SettingsEventsHost): HTMLElement | null {
  return host.root.querySelector<HTMLElement>("#settings-unsaved-confirm");
}

function keepEditingSettings(host: SettingsEventsHost): boolean {
  const unsavedBar = settingsUnsavedConfirm(host);
  if (!unsavedBar || unsavedBar.hidden) return false;
  unsavedBar.hidden = true;
  return true;
}

export function requestCloseSettingsSheet(host: SettingsEventsHost): boolean {
  if (hasUnsavedSettingsChanges(host)) {
    const unsavedBar = settingsUnsavedConfirm(host);
    if (unsavedBar) {
      unsavedBar.hidden = false;
      return false;
    }
  }
  closeSettingsSheetImmediate(host);
  return true;
}

export function handleSettingsSheetEscape(host: SettingsEventsHost): void {
  if (keepEditingSettings(host)) return;
  requestCloseSettingsSheet(host);
}

export function applyHostConnectionModeSwitch(
  host: SettingsEventsHost,
  mode: ConnectionMode,
  sourceTag: string,
  options: { readonly syncPin?: boolean; readonly markAutoSaved?: boolean } = {},
): void {
  if (host.cameraLive.activeLiveCameraId !== null) host.cameraLive.closeCameraLiveView();
  switchSource(host, sourceTag);
  host.environmentReadings = [];
  host.homes = [];
  host.groupOwnerByMemberDid = new Map();
  host.deviceFacets = {};
  host.clearPendingHighRisk();
  if (options.syncPin) invokeTauriVoid("set_pin_popover", { pin: host.shouldKeepPopoverPinned() });
  host.replyBanner = null;
  host.settings.connectionMode = mode;
  if (mode !== "xiaomiCloud") host.cloudValuesStale = false;
  host.selectRoom(null);
  if (mode === "demo") {
    host.devices = demoDevices();
    host.scenes = demoScenes();
  } else if (mode === "xiaomiCloud") {
    host.devices = structuredClone(host.settings.cachedXiaomiDevices);
    host.scenes = [];
    if (host.settings.miSession) void host.refreshDevices(false);
  } else if (mode === "homeAssistant") {
    const inspectable = host as unknown as MenuMijiaWindowsApp;
    const cache = haCacheIfEnabled(inspectable, { requireIdentityMatch: true });
    host.devices = cache ? structuredClone(cache.home.devices) : [];
    host.scenes = cache ? structuredClone(cache.home.scenes) : [];
    host.environmentReadings = cache ? structuredClone(cache.home.environmentReadings) : [];
    host.deviceFacets = cache ? structuredClone(cache.home.deviceFacets ?? {}) : {};
    if (isHostHaEnabled(inspectable) && host.settings.haBaseURL && host.settings.haToken) {
      void host.refreshHADevices(false);
    }
  }
  if (options.markAutoSaved) syncSettingsSaveHint(host, "auto-saved");
  host.saveSettings();
}

export function applyLaunchAtLoginToggle(
  host: SettingsEventsHost,
  enabled: boolean,
  markAutoSaved = false,
): void {
  host.settings.launchAtLogin = enabled;
  if (markAutoSaved) syncSettingsSaveHint(host, "auto-saved");
  host.saveSettings();
  const invoke = window.__TAURI_INTERNALS__?.invoke;
  if (!invoke) {
    host.render();
    return;
  }
  void invoke("set_launch_at_login", { enabled })
    .then(() => host.render())
    .catch(() => {
      host.settings.launchAtLogin = !enabled;
      host.saveSettings();
      host.replyBanner = { text: t("无法修改开机自启设置，请检查系统权限后重试"), source: t("控制失败"), isError: true };
      host.render();
    });
}

function commitSettingsSave(host: SettingsEventsHost): void {
  const haUrl = host.root.querySelector<HTMLInputElement>("#settings-ha-url");
  const haRemoteUrl = host.root.querySelector<HTMLInputElement>("#settings-ha-remote-url");
  const haToken = host.root.querySelector<HTMLInputElement>("#settings-ha-token");

  const prevHaBaseURL = host.settings.haBaseURL;
  const prevHaRemoteURL = host.settings.haRemoteURL ?? "";
  const prevHaScope = haConnectionScope(host.settings.haBaseURL, host.settings.haToken);

  if (haToken && haToken.value.trim() !== "" && pendingConnectionRemovalScopes("ha").length > 0) {
    host.replyBanner = {
      text: tr3("有一个 Home Assistant 连接还没移除完，请先重试清理再保存连接", "有一個 Home Assistant 連線還沒移除完，請先重試清理再儲存連線", "A Home Assistant removal is still unfinished; retry the cleanup before saving this connection"),
      source: tr3("连接管理", "連線管理", "Connections"),
      isError: true,
    };
    host.render();
    return;
  }

  const normalizedRemoteEndpoint = haRemoteUrl ? normalizeHaEndpoint(haRemoteUrl.value) : null;
  if (
    normalizedRemoteEndpoint !== null &&
    normalizedRemoteEndpoint !== "" &&
    normalizeHomeAssistantScopeUrl(normalizedRemoteEndpoint) === null
  ) {
    host.replyBanner = {
      text: tr3(
        "远程备用地址格式无效，请输入有效的 http:// 或 https:// 地址",
        "遠端備用位址格式無效，請輸入有效的 http:// 或 https:// 位址",
        "Invalid remote fallback URL. Enter a valid http:// or https:// address.",
      ),
      source: t("服务地址未生效"),
      isError: true,
    };
    host.render();
    return;
  }

  const resetHaView = (reason: string): void => {
    switchSource(host, reason);
    host.settings.cachedHAHome = null;
    if (host.settings.connectionMode === "homeAssistant") {
      host.devices = [];
      host.scenes = [];
      host.environmentReadings = [];
      host.deviceFacets = {};
    }
  };
  if (haUrl) {
    const endpoint = normalizeHaEndpoint(haUrl.value);
    if (endpoint !== host.settings.haBaseURL) resetHaView("settings-ha-endpoint-changed");
    host.settings.haBaseURL = endpoint;
  }
  if (normalizedRemoteEndpoint !== null) {
    host.settings.haRemoteURL = normalizedRemoteEndpoint;
  }
  if (haToken) {
    const token = haToken.value.trim();
    if (token !== host.settings.haToken) resetHaView("settings-ha-token-changed");
    host.settings.haToken = token;
  }

  const nextHaScope = haConnectionScope(host.settings.haBaseURL, host.settings.haToken);
  const nextHaToken = host.settings.haToken.trim();
  const haRemoteChanged = prevHaRemoteURL.trim() !== (host.settings.haRemoteURL ?? "").trim();
  const appHost = host as unknown as MenuMijiaWindowsApp;
  if (prevHaScope && (prevHaScope !== nextHaScope || nextHaToken === "")) {
    clearHaScopeLifecycle(prevHaScope);
    removeDisconnectedHaFromSelection(prevHaScope);
  } else if (haRemoteChanged) {
    clearActiveHaEndpoint(host.settings.haBaseURL);
  }
  if (prevHaBaseURL.trim() !== host.settings.haBaseURL.trim() || prevHaScope !== nextHaScope || nextHaToken === "") {
    const maybeConnSession = (host as { connDiagSession?: { haDisableError: string | null } }).connDiagSession;
    if (maybeConnSession) {
      const prevErr = maybeConnSession.haDisableError;
      maybeConnSession.haDisableError = null;
      if (prevErr && host.replyBanner?.text === prevErr) host.replyBanner = null;
    }
  }

  host.saveSettings(true);
  if (isDualSourceEnabled(appHost) && (prevHaBaseURL.trim() !== host.settings.haBaseURL.trim() || haRemoteChanged) && isHostHaEnabled(appHost)) {
    void host.refreshDevices(false);
  } else if (host.settings.connectionMode === "homeAssistant" && isHostHaEnabled(appHost)) {
    void host.refreshHADevices();
  }
  closeSettingsSheetImmediate(host);
}

const settingsSaveModeByHost = new WeakMap<SettingsEventsHost, "clean" | "dirty" | "saved">();

export function hasUnsavedSettingsDraft(host: SettingsEventsHost): boolean {
  const root = host.root;
  const haUrl = root.querySelector<HTMLInputElement>("#settings-ha-url");
  if (haUrl && haUrl.value !== host.settings.haBaseURL) return true;
  const haRemoteUrl = root.querySelector<HTMLInputElement>("#settings-ha-remote-url");
  if (haRemoteUrl && haRemoteUrl.value !== (host.settings.haRemoteURL ?? "")) return true;
  const haToken = root.querySelector<HTMLInputElement>("#settings-ha-token");
  if (haToken && haToken.value !== host.settings.haToken) return true;
  return false;
}

export function syncSettingsSaveHint(
  host: SettingsEventsHost,
  trigger?: "draft" | "auto-saved" | "reset",
): void {
  const dirty = host.activeSheet === "settings" && hasUnsavedSettingsDraft(host);
  if (trigger === "reset" || host.activeSheet !== "settings") {
    settingsSaveModeByHost.set(host, "clean");
  } else if (dirty) {
    settingsSaveModeByHost.set(host, "dirty");
  } else if (trigger === "auto-saved") {
    settingsSaveModeByHost.set(host, "saved");
  } else if (trigger === "draft") {
    settingsSaveModeByHost.set(host, "clean");
  }
  const hint = host.root.querySelector<HTMLElement>(".cc-settings-save-hint");
  if (!hint) return;
  const mode = dirty ? "dirty" : (settingsSaveModeByHost.get(host) ?? "clean");
  hint.dataset.saveState = mode;
  hint.textContent =
    mode === "dirty"
      ? trText("有未保存文本", "Unsaved text")
      : mode === "saved"
        ? trText("已自动保存", "Auto-saved")
        : trText("开关已即时生效", "Toggles auto-save");
}

export function bindSettingsEvents(host: SettingsEventsHost): void {
  mountOnboardingGuide(host as OnboardingRenderViewHost);

  const session = getSettingsSession(host);
  if (host.activeSheet !== "settings") {
    session.launchAtLoginSynced = false;
    cancelSettingsHaDiscovery(session, true);
    clearSettingsHighlight(host.root);
  } else if (!session.launchAtLoginSynced) {
    session.launchAtLoginSynced = true;
    void syncLaunchAtLoginFromSystem(host);
  }

  syncSettingsSaveHint(host);

  if (host.activeSheet === "onboarding") {
    bindSafetySettingsEvents(host);
    return;
  }

  const autoSaveAndRender = (): void => {
    syncSettingsSaveHint(host, "auto-saved");
    host.saveSettings();
    host.render();
  };
  const onClick = (sel: string, fn: () => void): void => {
    host.root.querySelector(sel)?.addEventListener("click", fn);
  };
  const setHidden = (sel: string, hidden: boolean): void => {
    const el = host.root.querySelector<HTMLElement>(sel);
    if (el) el.hidden = hidden;
  };

  host.root.querySelectorAll<HTMLInputElement>("[data-alloff-device]").forEach((box) => {
    box.addEventListener("change", () => {
      const id = box.dataset.alloffDevice ?? "";
      const device = host.devices.find((d) => d.id === id);
      if (!device || !canConfigureAllOff(device)) return;
      if (box.checked === joinsAllOffByDefault(device)) delete host.settings.allOffOverrides[id];
      else host.settings.allOffOverrides[id] = box.checked;
      autoSaveAndRender();
    });
  });

  host.root.querySelectorAll<HTMLSelectElement>("[data-mi-region]").forEach((select) => {
    select.addEventListener("change", () => {
      host.settings.miCloudRegion = normalizeMiCloudRegion(select.value);
      autoSaveAndRender();
    });
  });

  const autoBoolBindings: ReadonlyArray<readonly [string, "autoCheckUpdates" | "blockControlWhileLocked" | "allowDirectURLControl"]> = [
    ["#settings-auto-update", "autoCheckUpdates"],
    ["#settings-block-while-locked", "blockControlWhileLocked"],
    ["#settings-allow-direct-url", "allowDirectURLControl"],
  ];
  for (const [sel, key] of autoBoolBindings) {
    host.root.querySelector<HTMLInputElement>(sel)?.addEventListener("change", (event) => {
      host.settings[key] = (event.target as HTMLInputElement).checked;
      autoSaveAndRender();
    });
  }

  host.root.querySelector<HTMLInputElement>("#settings-launch-at-login")?.addEventListener("change", (event) => {
    applyLaunchAtLoginToggle(host, (event.target as HTMLInputElement).checked, true);
  });

  const advBox = host.root.querySelector<HTMLInputElement>("#settings-allow-advanced-facets");
  if (advBox) {
    advBox.checked = host.settings.allowAdvancedFacetWrites;
    advBox.addEventListener("change", () => {
      if (advBox.checked && !host.settings.allowAdvancedFacetWrites) {
        advBox.checked = false;
        setHidden("#settings-advanced-facets-confirm", false);
      } else if (!advBox.checked && host.settings.allowAdvancedFacetWrites) {
        setHidden("#settings-advanced-facets-confirm", true);
        host.settings.allowAdvancedFacetWrites = false;
        autoSaveAndRender();
      }
    });
  }

  const commitAnchorJump = (anchor: SettingsAnchor) => {
    const targetTab = resolveSettingsAnchorTab(anchor, host.availableUpdate !== null);
    host.settingsTab = targetTab;
    showSettingsTab(host.root, targetTab);
    highlightSettingsAnchor(host.root, anchor);
  };

  onClick("#btn-cancel-advanced-facets", () => {
    setHidden("#settings-advanced-facets-confirm", true);
    const box = host.root.querySelector<HTMLInputElement>("#settings-allow-advanced-facets");
    if (box) box.checked = false;
  });
  onClick("#btn-confirm-advanced-facets", () => {
    setHidden("#settings-advanced-facets-confirm", true);
    host.settings.allowAdvancedFacetWrites = true;
    autoSaveAndRender();
  });
  onClick("#btn-revoke-all-credentials", () => setHidden("#settings-revoke-all-confirm", false));
  onClick("#btn-cancel-revoke-all", () => setHidden("#settings-revoke-all-confirm", true));
  onClick("#btn-confirm-revoke-all", () => { setHidden("#settings-revoke-all-confirm", true); void signOutAndRevokeAll(host); });
  onClick("#btn-reopen-onboarding", () => {
    clearSettingsHighlight(host.root);
    host.isRecordingHotkey = false;
    host.hotkeyNeedsHint = false;
    host.activeSheet = "onboarding";
    invokeTauriVoid("set_pin_popover", { pin: host.shouldKeepPopoverPinned() });
    host.render();
  });
  onClick("#btn-check-update", () => { void host.checkForAppUpdate(true); });
  onClick("#btn-install-update", () => { void host.startUpdateInstall(); });
  onClick("#btn-open-update", () => host.openUpdatePage());
  onClick("#btn-footer-update", () => host.openSettingsSheet(host.availableUpdate ? "general" : "about"));
  onClick("#btn-about-open-update-general", () => commitAnchorJump("softwareUpdate"));
  onClick("#btn-copy-diagnostics", () => { void copyDiagnosticsReportOnHost(host as unknown as ConnectionsAndDiagHost); });
  onClick("#btn-start-qr", () => { void host.startXiaomiQRLogin(); });
  onClick("#btn-signout-mi", () => host.signOutXiaomiAccount());
  onClick("#btn-close-settings", () => requestCloseSettingsSheet(host));
  onClick("#btn-cancel-close-settings", () => keepEditingSettings(host));
  onClick("#btn-discard-settings", () => closeSettingsSheetImmediate(host));
  onClick("#btn-confirm-save-settings", () => commitSettingsSave(host));

  host.root.querySelectorAll<HTMLElement>("[data-settings-tab]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const rawTab = btn.dataset.settingsTab;
      if (rawTab !== "general" && rawTab !== "connection" && rawTab !== "safety" && rawTab !== "about" && rawTab !== "system") return;
      const tab = normalizeSettingsTab(rawTab);
      clearSettingsHighlight(host.root);
      if (tab === host.settingsTab) return;
      host.settingsTab = tab;
      showSettingsTab(host.root, tab);
    });
  });

  host.root.querySelectorAll<HTMLElement>("[data-conn-mode]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const mode = btn.dataset.connMode as ConnectionMode | undefined;
      if (!mode) return;
      applyHostConnectionModeSwitch(host, mode, "settings-connection-mode", { syncPin: true, markAutoSaved: true });
      host.render();
    });
  });

  for (const selector of ["#settings-ha-url", "#settings-ha-remote-url", "#settings-ha-token"]) {
    host.root.querySelector<HTMLInputElement>(selector)?.addEventListener("input", () => syncSettingsSaveHint(host, "draft"));
  }

  bindSafetySettingsEvents(host);
  bindConnectionsAndDiagEvents(host);
  syncSettingsHaDiscoveryUi(host, session);

  onClick("#btn-settings-discover-ha", () => {
    if (session.haDiscovering) return;
    const gen = ++session.haDiscoverGeneration;
    session.haDiscovering = true;
    session.haDiscoverResults = [];
    session.haDiscoverStatus = { text: t("正在查找…"), isError: false };
    syncSettingsHaDiscoveryUi(host, session);
    const capturedToken = host.sourceEpoch.capture();
    const applyOutcome = (results: readonly HaDiscoveredInstance[], status: { text: string; isError: boolean }) => {
      if (getSettingsSession(host) !== session || host.activeSheet !== "settings" || session.haDiscoverGeneration !== gen || !capturedToken.isCurrent()) return;
      session.haDiscovering = false;
      session.haDiscoverResults = results;
      session.haDiscoverStatus = status;
      syncSettingsHaDiscoveryUi(host, session);
    };
    void discoverHomeAssistantOnLan()
      .then((found) => { const outcome = resolveHaDiscoveryOutcome(found); applyOutcome(outcome.results, outcome.status); })
      .catch(() => applyOutcome([], haDiscoveryFailureStatus()));
  });

  host.root.querySelector<HTMLElement>("#settings-ha-candidates")?.addEventListener("click", (event) => {
    const pickedUrl = (event.target as HTMLElement | null)?.closest<HTMLButtonElement>("[data-settings-ha-candidate]")?.dataset.settingsHaCandidate?.trim();
    const haInput = pickedUrl ? host.root.querySelector<HTMLInputElement>("#settings-ha-url") : null;
    if (!pickedUrl || !haInput) return;
    haInput.value = pickedUrl;
    haInput.dispatchEvent(new Event("input", { bubbles: true }));
    session.haDiscoverStatus = { text: t("已填入地址：{url}", { url: pickedUrl }), isError: false };
    syncSettingsHaDiscoveryUi(host, session);
    haInput.focus({ preventScroll: true });
  });

  onClick("#btn-save-settings", () => commitSettingsSave(host));
}

/**
 * Switches the visible Settings panel without a re-render. All four panels stay mounted behind
 * `hidden`, so typed drafts and the scroll offset of the body survive the switch (#78).
 */
export function showSettingsTab(root: HTMLElement, tab: SettingsTab): void {
  const resolvedTab = normalizeSettingsTab(tab);
  root.querySelectorAll<HTMLElement>("[data-settings-tab]").forEach((button) => {
    const active = button.dataset.settingsTab === resolvedTab;
    button.classList.toggle("is-active", active);
    button.setAttribute("aria-selected", String(active));
  });
  root.querySelectorAll<HTMLElement>("[data-settings-panel]").forEach((panel) => {
    panel.hidden = panel.dataset.settingsPanel !== resolvedTab;
  });
  const spec = getSettingsTabSpec(resolvedTab);
  const paneIcon = root.querySelector<HTMLElement>("#settings-pane-icon");
  const paneTitle = root.querySelector<HTMLElement>("#settings-pane-title");
  const paneSubtitle = root.querySelector<HTMLElement>("#settings-pane-subtitle");
  if (paneIcon) {
    paneIcon.innerHTML = spec.icon;
    paneIcon.style.setProperty("--tile-bg", spec.color);
  }
  if (paneTitle) paneTitle.textContent = t(spec.title);
  if (paneSubtitle) paneSubtitle.textContent = spec.subtitle();
  const body = root.querySelector<HTMLElement>(".cc-sheet-body");
  if (body) body.scrollTop = 0;
}
