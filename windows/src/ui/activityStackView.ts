import { renderMiSceneConfirmation } from "./sceneConfirmation.js";
import {
  DoorbellCameraCoordinator,
  DoorbellDetector,
  type DoorbellCoordinatorScheduler,
  type DoorbellResponse,
  type DoorbellRing,
  type HASnapshotLike,
} from "../core/doorbell.js";
import { homeAssistantIdentity } from "../core/homeAssistant.js";
import { speechLocale, t } from "../core/i18n.js";
import { miSessionExpiryState } from "../core/miCloud/session.js";
import { normalizeMiCloudRegion } from "../core/miCloudClient.js";
import {
  OfflineHistory,
  SafetyMonitor,
  WeeklyHealthReportSchedule,
  buildWeeklyHealthReport,
  defaultSafetyStorage,
  loadSensorAlertPolicy,
  renderWeeklyHealthMarkdown,
  sensorAlertEnabledByDefault,
  sensorAlertIsHazard,
  tr3,
  weeklyHealthNotificationSummary,
  type HealthClimateRange,
  type HealthEnergyDayTotal,
  type HealthEnergyDeviceTotal,
  type KeyValueStorageLike,
  type RecordedSafetyAlert,
  type SafetyAlert,
  type SensorAlertKind,
  type SensorAlertPolicy,
  type SensorObservation,
  type WeeklyHealthReport,
} from "../core/safetyAndHealth.js";
import { ManualControlPolicy } from "../core/assistant.js";
import { sensorAlertSeverity, type AlertSeverity } from "../core/alertSeverity.js";
import { isSwitchMarkedAsLight } from "../core/switchLightMarks.js";
import { getScopedEnergyHistory } from "../core/energyHistory.js";
import { resolveSensorHistoryScope, sharedSensorHistoryStore } from "../core/sensorHistory.js";
import { cameraSupportsLiveView, isDeviceActiveOn, type DeviceCommand, type FacetControl, type SmartDevice } from "../core/models.js";
import type { MenuMijiaWindowsApp } from "./app.js";
import type { ReplyBannerState } from "./appTypes.js";
import { SF_ICONS } from "./appConstants.js";
import { filterSafetyAlertsByGuardPrefs, loadSafetyGuardPrefs } from "./safetySettingsView.js";
import { getHostDualSourceState, getHostMiAccountsState, haCacheIfEnabled, isDualSourceEnabled, safetyRetainedHADeviceFacets, safetyRetainedHADevices } from "./cloudRefresh.js";
import { energyScopeForHost } from "./energySettingsView.js";
import { withAliases } from "./panelPrefs.js";
import { resetPanelSplitTransientState } from "./panelSplitTiles.js";
import {
  isUndoHoverPaused,
  rejectIfControlBlockedWhileLocked,
} from "./speechGuard.js";
import { proactiveSignature, renderProactiveInlinePill } from "./proactive.js";
import {
  isWorkstationLocked,
  isWorkstationLockBlockingControl,
} from "./transport.js";
import { computeUndoAvailability, undoTrackerFor } from "./undoTracker.js";

export const MAX_RECENT_SAFETY_ALERTS = 10;
const MAX_PENDING_NOTIFICATION_ACTIONS = 32;

export interface DesktopNotificationAction {
  readonly label: string;
  readonly arguments: string;
}

export interface PendingNotificationActionRecord {
  readonly alert: SafetyAlert;
  readonly scope: string;
  readonly createdMs: number;
}

export interface DesktopNotificationRecord {
  readonly id: string;
  readonly title: string;
  readonly body: string;
  readonly actions?: readonly DesktopNotificationAction[];
  readonly channel: "tauri" | "web" | "panel-only";
  readonly timestampMs: number;
}

export interface WeeklyReportNoticeCard {
  readonly id: string;
  readonly slotMs: number;
  readonly scope: string;
  readonly summary: string;
  readonly report: WeeklyHealthReport;
  readonly createdAtMs: number;
}

export interface ActivityFeedItem {
  readonly id: string;
  readonly kind: "miExpiry" | "weeklyReport" | "safety" | "doorbell";
  readonly badge: string;
  readonly title: string;
  readonly subtitle: string;
  readonly tone: "warning" | "danger" | "accent" | "neutral";
  readonly actionLabel?: string;
  readonly actionAttr?: string;
  readonly actionValue?: string;
  readonly actionElementId?: string;
  readonly isMiExpiryNotice?: boolean;
}

export interface HostActivityCenter {
  readonly storage: KeyValueStorageLike;
  scopeKey: string;
  lastSourceRevision: number;
  hasObservedNonEmptyDevices: boolean;
  isExpanded: boolean;
  /** Ordinary (offline, low battery) reminders only; safety tiering never folds into this list. */
  ordinaryExpanded: boolean;
  recentSafetyAlerts: RecordedSafetyAlert[];
  weeklyReportCard: WeeklyReportNoticeCard | null;
  readonly dismissedActivityIds: Set<string>;
  readonly dispatchedNotifications: DesktopNotificationRecord[];
  readonly pendingNotificationActions: Map<string, PendingNotificationActionRecord>;
  readonly safetyMonitor: SafetyMonitor;
  readonly offlineHistory: OfflineHistory;
  readonly doorbellDetector: DoorbellDetector;
  doorbellCoordinator: DoorbellCameraCoordinator;
  sensorPolicyOverride: SensorAlertPolicy | null;
  observationsOverride: Readonly<Record<string, readonly SensorObservation[]>> | null;
  lastEvaluatedAtMs: number;
  lockPollInFlight: boolean;
  lastSampledLockState: boolean | null;
  lastClipboardMarkdown: string | null;
  dismissedProactiveSignature?: string | null;
}

type HostWithActivity = MenuMijiaWindowsApp & {
  activityCenter?: HostActivityCenter | null;
  /** Owns the window-level hide listeners so they never outlive the host that bound them. */
  activityWindowLifecycleAbort?: AbortController | null;
};

export function isFullPanelHost(host: unknown): host is MenuMijiaWindowsApp {
  if (!host || typeof host !== "object") return false;
  const candidate = host as Partial<MenuMijiaWindowsApp>;
  return (
    Array.isArray(candidate.devices) &&
    candidate.settings !== undefined &&
    typeof candidate.settings === "object" &&
    typeof candidate.queueBackgroundRender === "function"
  );
}

function aliasedHostDevices(host: MenuMijiaWindowsApp): SmartDevice[] {
  const prefs = host.layout ?? host.settings?.layout;
  const base = prefs ? withAliases(prefs, host.devices) : [...host.devices];
  const staleIds = getHostMiAccountsState(host)?.merged?.staleDeviceIds;
  if (!staleIds || staleIds.size === 0) return base;
  const dualRoutes = isDualSourceEnabled(host) ? getHostDualSourceState(host)?.routes : undefined;
  return base.map((dev) => {
    if (dev.telemetryStale) return dev;
    const route = dualRoutes?.[dev.id];
    const backend = route?.backend ?? dev.sourceBackend;
    if (backend === "homeAssistant") return dev;
    const miId = backend === "xiaomiCloud" ? (route?.sourceDeviceId ?? dev.id) : dev.id;
    return staleIds.has(miId) ? { ...dev, telemetryStale: true } : dev;
  });
}

/**
 * Cards whose category is turned off but whose enabled alerts still need their signal (P3a-W,
 * P3b-W). They are read and synthesized by the refresh but never enter `host.devices`, so they can
 * only reach alert evaluation — never a card, a search hit, an AI target or a control entry. A source
 * that is no longer live drops them, so a signed-out account or a removed Home Assistant connection
 * cannot keep alerting from stale data.
 */
function safetyRetainedDeviceIds(host: MenuMijiaWindowsApp): Set<string> {
  const mi = host.safetyRetainedDevices ?? [];
  const ha = host.safetyRetainedHADevices ?? [];
  // Nothing retained at all is the common case: skip the scope checks that prove it is still live.
  if (mi.length === 0 && ha.length === 0) return new Set<string>();
  const ids = new Set<string>();
  if (host.settings.connectionMode === "xiaomiCloud" || isDualSourceEnabled(host)) {
    for (const device of mi) ids.add(device.id);
  }
  // The Home Assistant half already answers for its own connection: an endpoint or mode change
  // drops it, so a removed connection cannot keep alerting from its last snapshot (P3b-W).
  for (const device of safetyRetainedHADevices(host)) ids.add(device.id);
  return ids;
}

/** Cards plus the alert-only devices, and the facets of both, for `SafetyMonitor` only. */
function safetyEvaluationDevices(host: MenuMijiaWindowsApp, cards: readonly SmartDevice[]): {
  readonly devices: SmartDevice[];
  readonly facets: Readonly<Record<string, readonly FacetControl[]>>;
} {
  const retainedIds = safetyRetainedDeviceIds(host);
  if (retainedIds.size === 0) return { devices: [...cards], facets: host.deviceFacets };
  const retained = [
    ...(host.safetyRetainedDevices ?? []),
    ...safetyRetainedHADevices(host),
  ].filter((device) => retainedIds.has(device.id));
  const prefs = host.layout ?? host.settings?.layout;
  return {
    devices: [...cards, ...(prefs ? withAliases(prefs, retained) : retained)],
    facets: {
      ...host.deviceFacets,
      ...(host.safetyRetainedDeviceFacets ?? {}),
      ...safetyRetainedHADeviceFacets(host),
    },
  };
}

/** Ids the alert feed may still show: the visible cards plus their alert-only siblings. */
function alertDeviceIds(host: MenuMijiaWindowsApp, devices: readonly SmartDevice[]): Set<string> {
  const ids = new Set(devices.map((device) => device.id));
  for (const id of safetyRetainedDeviceIds(host)) ids.add(id);
  return ids;
}

function deviceTelemetrySignature(devices: readonly SmartDevice[]): string {
  return devices
    .map((d) => `${d.id}:${d.isOnline ? 1 : 0}:${d.kind.kind === "plug" ? (d.kind.powerWatts ?? "") : ""}`)
    .join("|");
}

function isLiveSnapshotReadyForTelemetry(host: MenuMijiaWindowsApp): boolean {
  const mode = host.settings.connectionMode;
  if (mode === "demo") return false;
  // A home whose kept types are all turned off has no cards left, yet its retained sensors must
  // still be evaluated, so an alert-only snapshot counts as live (P3a-W).
  if (host.devices.length === 0 && safetyRetainedDeviceIds(host).size === 0) return false;
  if (host.valuesAreStale) return false;
  if (mode === "homeAssistant" && Boolean(host.haConnectionError)) return false;
  if (mode === "xiaomiCloud" && Boolean(host.miSessionExpired)) return false;

  const hostWithTimer = host as MenuMijiaWindowsApp & {
    readonly timerSnapshot?: { readonly sourceRevision?: number };
  };
  if ((hostWithTimer.timerSnapshot?.sourceRevision ?? -1) !== (host.sourceRevision ?? 0)) {
    const cached =
      mode === "xiaomiCloud"
        ? host.settings.cachedXiaomiDevices
        : haCacheIfEnabled(host)?.home?.devices;
    if (
      Array.isArray(cached) &&
      cached.length > 0 &&
      deviceTelemetrySignature(cached) === deviceTelemetrySignature(host.devices)
    ) {
      return false;
    }
  }
  return true;
}

export function computeActivityScopeKey(
  host: {
    readonly settings: MenuMijiaWindowsApp["settings"];
    readonly miAccountsOverride?: MenuMijiaWindowsApp["miAccountsOverride"] | undefined;
    readonly multiAccountState?: MenuMijiaWindowsApp["multiAccountState"] | undefined;
    readonly dualSourceEnabledOverride?: boolean | null | undefined;
  },
): string {
  const s = host.settings;
  const mode = s.connectionMode;
  if (mode === "demo") {
    return `demo:${s.selectedHomeId ?? "all"}`;
  }
  const fullHost = host as MenuMijiaWindowsApp;
  const accounts = host.miAccountsOverride ?? getHostMiAccountsState(fullHost)?.accounts ?? [];
  const accountIds = accounts.map((a) => a.id.trim()).filter(Boolean);
  const multiSuffix = accountIds.length > 1 ? `:${accountIds.join("+")}` : "";
  const userId = s.miSession?.userId ?? (accountIds[0] ?? "signed-out");
  const region = normalizeMiCloudRegion(s.miSession?.region ?? s.miCloudRegion ?? "cn");
  const homeId = s.selectedHomeId ?? "all";
  const miKey = `mi:${userId}:${region}:${homeId}${multiSuffix}`;
  const haKey = `ha:${homeAssistantIdentity(s.haBaseURL ?? "", s.haToken ?? "") ?? "unconfigured"}`;
  if (isDualSourceEnabled(fullHost)) {
    return `dual:${miKey}|${haKey}`;
  }
  if (mode === "xiaomiCloud") {
    return miKey;
  }
  if (mode === "homeAssistant") {
    return haKey;
  }
  return `demo:${s.selectedHomeId ?? "all"}`;
}

function createHostActivityCenter(
  host: MenuMijiaWindowsApp,
  storage: KeyValueStorageLike = defaultSafetyStorage(),
  doorbellScheduler?: DoorbellCoordinatorScheduler,
): HostActivityCenter {
  const scopeKey = computeActivityScopeKey(host);
  return {
    storage,
    scopeKey,
    lastSourceRevision: host.sourceRevision ?? 0,
    hasObservedNonEmptyDevices: host.devices.length > 0,
    isExpanded: false,
    ordinaryExpanded: false,
    recentSafetyAlerts: [],
    weeklyReportCard: null,
    dismissedActivityIds: new Set<string>(),
    dispatchedNotifications: [],
    pendingNotificationActions: new Map<string, PendingNotificationActionRecord>(),
    safetyMonitor: new SafetyMonitor(storage, scopeKey),
    offlineHistory: new OfflineHistory(storage),
    doorbellDetector: new DoorbellDetector(),
    doorbellCoordinator: new DoorbellCameraCoordinator(doorbellScheduler),
    sensorPolicyOverride: null,
    observationsOverride: null,
    lastEvaluatedAtMs: 0,
    lockPollInFlight: false,
    lastSampledLockState: null,
    lastClipboardMarkdown: null,
    dismissedProactiveSignature: null,
  };
}

export function getHostActivityCenter(
  host: MenuMijiaWindowsApp,
  options?: {
    readonly storage?: KeyValueStorageLike;
    readonly doorbellScheduler?: DoorbellCoordinatorScheduler;
  },
): HostActivityCenter {
  const hostWithActivity = host as HostWithActivity;
  let center = hostWithActivity.activityCenter ?? undefined;
  if (!center) {
    center = createHostActivityCenter(host, options?.storage, options?.doorbellScheduler);
    hostWithActivity.activityCenter = center;
    return center;
  }
  if (options?.doorbellScheduler) {
    center.doorbellCoordinator = new DoorbellCameraCoordinator(options.doorbellScheduler);
  }
  syncSingleOwnerLifecycle(host, center);
  return center;
}

export function syncSingleOwnerLifecycle(
  host: MenuMijiaWindowsApp,
  center = (host as HostWithActivity).activityCenter ?? undefined,
): boolean {
  if (!center) return false;
  const currentScope = computeActivityScopeKey(host);
  const currentRev = host.sourceRevision ?? 0;
  if (center.scopeKey === currentScope && center.lastSourceRevision === currentRev) {
    return false;
  }

  center.scopeKey = currentScope;
  center.lastSourceRevision = currentRev;
  center.hasObservedNonEmptyDevices = host.devices.length > 0;
  clearCenterActivities(center);
  // A source/home switch invalidates the footer dialog's platform list, so it closes with the rest.
  host.connectionDetailsOpen = false;
  resetPanelSplitTransientState(host);
  return true;
}

function clearCenterActivities(center: HostActivityCenter): void {
  center.isExpanded = false;
  center.ordinaryExpanded = false;
  center.recentSafetyAlerts = [];
  center.weeklyReportCard = null;
  center.dismissedActivityIds.clear();
  center.pendingNotificationActions.clear();
  center.doorbellCoordinator.clearAll();
  center.doorbellDetector.reset();
  center.safetyMonitor.resetSessionState(center.scopeKey);
  center.lastSampledLockState = null;
  center.dismissedProactiveSignature = null;
}

export function clearHostActivitiesOnSignOut(host: unknown): void {
  if (!isFullPanelHost(host)) return;
  const center = (host as HostWithActivity).activityCenter;
  if (!center) return;
  center.safetyMonitor.resetSessionState();
  center.scopeKey = computeActivityScopeKey(host);
  center.lastSourceRevision = host.sourceRevision ?? 0;
  center.hasObservedNonEmptyDevices = false;
  center.offlineHistory.clear();
  clearCenterActivities(center);
  // The footer connection dialog is panel state too: a sign-out must not leave it mounted.
  host.connectionDetailsOpen = false;
  resetPanelSplitTransientState(host);
}

/**
 * Hiding the panel must also drop the DOM a keyboard/menu surface left mounted, otherwise the next open shows
 * `#cc-connection-details` or an expanded reminder list that the state already forgot (WP5b-1 review).
 */
function hideActivitySurfaces(host: MenuMijiaWindowsApp): void {
  if (collapseActivityStackOnHide(host)) host.render();
}

/** Unbinds the window-level hide listeners; `dispose` calls it so a re-created panel never stacks duplicates. */
export function releaseActivityWindowLifecycle(host: unknown): void {
  if (!isFullPanelHost(host)) return;
  const hostWithActivity = host as HostWithActivity;
  hostWithActivity.activityWindowLifecycleAbort?.abort();
  hostWithActivity.activityWindowLifecycleAbort = null;
}

export function collapseActivityStackOnHide(host: unknown): boolean {
  if (!isFullPanelHost(host)) return false;
  const center = (host as HostWithActivity).activityCenter;
  const splitWasOpen = Boolean(
    host.isLongTailExpanded || host.isOfflineDrawerExpanded || host.isRoomBrowseMenuOpen,
  );
  resetPanelSplitTransientState(host);
  if (!center) return splitWasOpen;
  const wasOpen =
    center.isExpanded || center.ordinaryExpanded || host.connectionDetailsOpen || splitWasOpen;
  center.isExpanded = false;
  center.ordinaryExpanded = false;
  host.connectionDetailsOpen = false;
  return wasOpen;
}

export function pruneOrphanedDeviceActivities(
  host: MenuMijiaWindowsApp,
  nowMs = Date.now(),
): boolean {
  const center = getHostActivityCenter(host);
  let changed = false;

  if (host.devices.length > 0) {
    center.hasObservedNonEmptyDevices = true;
  }
  if (!center.hasObservedNonEmptyDevices && host.devices.length === 0) {
    return changed;
  }

  const presentIds = alertDeviceIds(host, host.devices);
  const keptSafety: RecordedSafetyAlert[] = [];
  for (const entry of center.recentSafetyAlerts) {
    if (entry.scope !== center.scopeKey || !presentIds.has(entry.alert.deviceId)) {
      center.dismissedActivityIds.delete(`safety:${entry.alert.id}`);
      center.dismissedActivityIds.delete(entry.alert.id);
      changed = true;
    } else {
      keptSafety.push(entry);
    }
  }
  if (keptSafety.length !== center.recentSafetyAlerts.length) {
    center.recentSafetyAlerts = keptSafety;
  }

  for (const dismissedId of [...center.dismissedActivityIds]) {
    const raw = dismissedId.startsWith("safety:") ? dismissedId.slice(7) : dismissedId;
    if (raw.startsWith("longrun:") || raw.startsWith("battery:")) {
      const devId = raw.slice(raw.indexOf(":") + 1);
      if (!presentIds.has(devId)) {
        center.dismissedActivityIds.delete(dismissedId);
      }
    } else if (raw.startsWith("offline:")) {
      const rest = raw.slice("offline:".length);
      const lastColon = rest.lastIndexOf(":");
      const devId = lastColon > 0 ? rest.slice(0, lastColon) : rest;
      if (!presentIds.has(devId)) {
        center.dismissedActivityIds.delete(dismissedId);
      }
    }
  }

  if (center.doorbellCoordinator.pruneMissingDevices(presentIds)) {
    changed = true;
  }

  if (changed && buildActivityFeed(host, nowMs).length <= 1) {
    center.isExpanded = false;
  }
  return changed;
}

function generateNotificationActionToken(): string {
  const bytes = new Uint8Array(16);
  if (typeof globalThis.crypto?.getRandomValues === "function") {
    globalThis.crypto.getRandomValues(bytes);
    return Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");
  }
  if (typeof globalThis.crypto?.randomUUID === "function") {
    return globalThis.crypto.randomUUID().replace(/-/g, "");
  }
  return `${Date.now().toString(36)}${Math.random().toString(36).slice(2).padEnd(16, "0")}`.slice(0, 32);
}

function rememberPendingNotificationAction(
  center: HostActivityCenter,
  token: string,
  entry: PendingNotificationActionRecord,
): void {
  center.pendingNotificationActions.set(token, entry);
  while (center.pendingNotificationActions.size > MAX_PENDING_NOTIFICATION_ACTIONS) {
    const oldestKey = center.pendingNotificationActions.keys().next().value;
    if (!oldestKey) break;
    center.pendingNotificationActions.delete(oldestKey);
  }
}

export async function dispatchDesktopNotification(
  host: MenuMijiaWindowsApp,
  payload: {
    readonly id: string;
    readonly title: string;
    readonly body: string;
    readonly kind?: "doorbell" | "safety" | "leak" | "smoke" | "gas";
    readonly deviceId?: string;
    readonly actions?: readonly DesktopNotificationAction[];
  },
  nowMs = Date.now(),
): Promise<DesktopNotificationRecord> {
  const center = getHostActivityCenter(host);
  let channel: DesktopNotificationRecord["channel"] = "panel-only";
  const boundedActions = payload.actions
    ?.filter((a) => a.label.trim().length > 0 && a.arguments.startsWith("menumijia://notification/"))
    .slice(0, 2);

  try {
    const invoke = typeof window !== "undefined" ? window.__TAURI_INTERNALS__?.invoke : undefined;
    if (typeof invoke === "function") {
      try {
        await invoke("send_desktop_notification", {
          title: payload.title,
          body: payload.body,
          kind: payload.kind,
          deviceId: payload.deviceId,
          ...(boundedActions && boundedActions.length > 0 ? { actions: boundedActions } : {}),
        });
        channel = "tauri";
      } catch {
        try {
          const granted = await invoke<boolean>("plugin:notification|is_permission_granted");
          if (granted) {
            await invoke("plugin:notification|notify", {
              options: { title: payload.title, body: payload.body },
            });
            channel = "tauri";
          }
        } catch {
        }
      }
    }

    if (channel === "panel-only" && typeof globalThis.Notification === "function") {
      let permission = globalThis.Notification.permission;
      if (permission === "default" && typeof globalThis.Notification.requestPermission === "function") {
        try {
          permission = await globalThis.Notification.requestPermission();
        } catch {
          permission = globalThis.Notification.permission;
        }
      }
      if (permission === "granted") {
        new globalThis.Notification(payload.title, {
          body: payload.body,
          silent: false,
        });
        channel = "web";
      }
    }
  } catch {
    channel = "panel-only";
  }

  const record: DesktopNotificationRecord = {
    id: payload.id,
    title: payload.title,
    body: payload.body,
    ...(boundedActions && boundedActions.length > 0 ? { actions: boundedActions } : {}),
    channel,
    timestampMs: nowMs,
  };
  center.dispatchedNotifications.unshift(record);
  if (center.dispatchedNotifications.length > 20) {
    center.dispatchedNotifications.length = 20;
  }
  return record;
}

export function recordSafetyAlerts(
  host: MenuMijiaWindowsApp,
  alerts: readonly SafetyAlert[],
  nowMs = Date.now(),
): boolean {
  if (alerts.length === 0) return false;
  const center = getHostActivityCenter(host);
  const scope = center.scopeKey;
  const pref = host.settings.interfaceLanguage;

  for (const alert of alerts) {
    center.dismissedActivityIds.delete(`safety:${alert.id}`);
    center.dismissedActivityIds.delete(alert.id);

    const entry: RecordedSafetyAlert = { alert, scope, dateMs: nowMs };
    center.recentSafetyAlerts = [
      entry,
      ...center.recentSafetyAlerts.filter((existing) => existing.alert.id !== alert.id),
    ].slice(0, MAX_RECENT_SAFETY_ALERTS);

    if (alert.priority === "high") {
      const toastKind = alert.sensorKind && sensorAlertIsHazard(alert.sensorKind) ? alert.sensorKind : "safety";
      const actions: DesktopNotificationAction[] = [];
      if (alert.turnOffCommand) {
        const token = generateNotificationActionToken();
        rememberPendingNotificationAction(center, token, { alert, scope, createdMs: nowMs });
        actions.push({
          label: tr3("立即关闭", "立即關閉", "Turn Off Now", undefined, pref),
          arguments: `menumijia://notification/action/${token}`,
        });
      }
      if (alert.deviceId) {
        actions.push({
          label: tr3("查看", "查看", "View", undefined, pref),
          arguments: `menumijia://notification/${toastKind}/${alert.deviceId}`,
        });
      }
      void dispatchDesktopNotification(
        host,
        {
          id: alert.id,
          title: alert.title,
          body: alert.body,
          kind: toastKind,
          deviceId: alert.deviceId,
          actions,
        },
        nowMs,
      );
    }
  }
  return true;
}

export async function executeNotificationActionToken(
  host: MenuMijiaWindowsApp,
  token: string,
): Promise<"executed" | "blocked" | "stale"> {
  if (await rejectIfControlBlockedWhileLocked(host)) {
    return "blocked";
  }
  const center = getHostActivityCenter(host);
  const pending = center.pendingNotificationActions.get(token);
  const currentScope = computeActivityScopeKey(host);
  const pref = host.settings.interfaceLanguage;
  if (!pending || pending.scope !== currentScope || !pending.alert.turnOffCommand) {
    center.pendingNotificationActions.delete(token);
    host.replyBanner = {
      text: tr3(
        "该提醒已不适用于当前家居，未关闭设备",
        "該提醒已不適用於目前家居，未關閉設備",
        "This alert no longer applies to the current home; no device was turned off",
        undefined,
        pref,
      ),
      source: tr3("安全守护", "安全守護", "Safety Guard", undefined, pref),
      isError: true,
    };
    host.render();
    return "stale";
  }

  // Ensure the alert record is present for `executeSafetyTurnOffAction` even if evicted from the visible 10-card slice.
  if (!center.recentSafetyAlerts.some((r) => r.alert.id === pending.alert.id)) {
    center.recentSafetyAlerts = [
      { alert: pending.alert, scope: pending.scope, dateMs: pending.createdMs },
      ...center.recentSafetyAlerts,
    ].slice(0, MAX_RECENT_SAFETY_ALERTS);
  }
  const ok = await executeSafetyTurnOffAction(host, pending.alert.id);
  if (ok) {
    center.pendingNotificationActions.delete(token);
    return "executed";
  }
  if (await isWorkstationLockBlockingControl(host)) {
    return "blocked";
  }
  center.pendingNotificationActions.delete(token);
  return "stale";
}

function buildReportEnergyAndClimateInputs(
  host: MenuMijiaWindowsApp,
  aliased: readonly SmartDevice[],
  nowMs: number,
): {
  readonly dailyEnergy: readonly HealthEnergyDayTotal[];
  readonly energyByDevice: readonly HealthEnergyDeviceTotal[];
  readonly climate: Readonly<Record<string, HealthClimateRange>>;
} {
  const nowDate = new Date(nowMs);
  const energyHistory = getScopedEnergyHistory(energyScopeForHost(host));
  const dailyEnergy: HealthEnergyDayTotal[] = energyHistory
    .dailyTotals(14, nowDate)
    .map((day) => ({ kwh: day.kwh, isObserved: day.isObserved }));
  const energyByDevice: HealthEnergyDeviceTotal[] = energyHistory
    .deviceTotals(7, aliased, nowDate)
    .map((entry) => ({
      id: entry.deviceId,
      name: entry.roomName.trim() ? `${entry.roomName} · ${entry.name}` : entry.name,
      kwh: entry.kwh,
    }));

  const sensorStore = sharedSensorHistoryStore();
  const accounts = host.miAccountsOverride ?? getHostMiAccountsState(host)?.accounts ?? [];
  sensorStore.setConnectionScope(
    resolveSensorHistoryScope({
      connectionMode: host.settings.connectionMode,
      haBaseURL: host.settings.haBaseURL ?? "",
      miSession: host.settings.miSession ?? null,
      dualSourceEnabled: isDualSourceEnabled(host),
      activeAccountIds: accounts.map((a) => a.id),
    }),
  );
  const climate: Record<string, HealthClimateRange> = {};
  for (const dev of aliased) {
    const temp = sensorStore.summary(dev.id, "7d", "temperature", nowMs);
    const hum = sensorStore.summary(dev.id, "7d", "humidity", nowMs);
    if (temp || hum) {
      climate[dev.id] = {
        ...(temp ? { temperature: { min: temp.min, max: temp.max } } : {}),
        ...(hum ? { humidity: { min: hum.min, max: hum.max } } : {}),
      };
    }
  }
  return { dailyEnergy, energyByDevice, climate };
}

export function deliverWeeklyHealthReport(
  host: MenuMijiaWindowsApp,
  nowMs = Date.now(),
  options?: {
    readonly report?: WeeklyHealthReport;
    readonly storage?: KeyValueStorageLike;
  },
): WeeklyReportNoticeCard {
  const center = getHostActivityCenter(host, { storage: options?.storage });
  const slotMs = WeeklyHealthReportSchedule.latestSlotMs(nowMs);
  const aliased = aliasedHostDevices(host);
  const inputs = options?.report ? null : buildReportEnergyAndClimateInputs(host, aliased, nowMs);
  const report =
    options?.report ??
    buildWeeklyHealthReport({
      devices: aliased,
      dailyEnergy: inputs?.dailyEnergy,
      energyByDevice: inputs?.energyByDevice,
      climate: inputs?.climate,
      offlineHistory: center.offlineHistory,
      nowMs,
    });
  const summary = weeklyHealthNotificationSummary(report, host.settings.interfaceLanguage);
  const id = `notice:weeklyHealth:${slotMs}`;
  center.dismissedActivityIds.delete(id);
  const card: WeeklyReportNoticeCard = {
    id,
    slotMs,
    scope: center.scopeKey,
    summary,
    report,
    createdAtMs: nowMs,
  };
  center.weeklyReportCard = card;
  WeeklyHealthReportSchedule.markDelivered(nowMs, options?.storage ?? center.storage);
  return card;
}

export async function copyWeeklyHealthMarkdown(host: MenuMijiaWindowsApp, nowMs = Date.now()): Promise<string> {
  const center = getHostActivityCenter(host);
  const aliased = aliasedHostDevices(host);
  const inputs = center.weeklyReportCard?.report
    ? null
    : buildReportEnergyAndClimateInputs(host, aliased, nowMs);
  const report =
    center.weeklyReportCard?.report ??
    buildWeeklyHealthReport({
      devices: aliased,
      dailyEnergy: inputs?.dailyEnergy,
      energyByDevice: inputs?.energyByDevice,
      climate: inputs?.climate,
      offlineHistory: center.offlineHistory,
      nowMs,
    });
  const markdown = renderWeeklyHealthMarkdown(report, host.settings.interfaceLanguage);
  center.lastClipboardMarkdown = markdown;

  try {
    if (typeof globalThis.navigator?.clipboard?.writeText === "function") {
      await globalThis.navigator.clipboard?.writeText(markdown);
    }
  } catch {
  }

  host.replyBanner = {
    text: tr3(
      "已复制家庭健康周报 Markdown",
      "已複製家庭健康週報 Markdown",
      "Copied Weekly Home Health Report Markdown",
      undefined,
      host.settings.interfaceLanguage,
    ),
    source: tr3("健康周报", "健康週報", "Health Report", undefined, host.settings.interfaceLanguage),
  };
  host.render();
  return markdown;
}

export async function executeSafetyTurnOffAction(
  host: MenuMijiaWindowsApp,
  alertId: string,
): Promise<boolean> {
  if (await rejectIfControlBlockedWhileLocked(host)) {
    return false;
  }

  const center = getHostActivityCenter(host);
  const recorded = center.recentSafetyAlerts.find((r) => r.alert.id === alertId);
  const pref = host.settings.interfaceLanguage;
  if (!recorded || !recorded.alert.turnOffCommand) {
    return false;
  }

  const currentScope = computeActivityScopeKey(host);
  const aliased = aliasedHostDevices(host);
  const targetDevice = aliased.find((d) => d.id === recorded.alert.deviceId);
  if (recorded.scope !== currentScope || !targetDevice) {
    center.recentSafetyAlerts = center.recentSafetyAlerts.filter((r) => r.alert.id !== alertId);
    center.dismissedActivityIds.delete(`safety:${alertId}`);
    host.replyBanner = {
      text: tr3(
        "该提醒已不适用于当前家居，未关闭设备",
        "該提醒已不適用於目前家居，未關閉設備",
        "This alert no longer applies to the current home; no device was turned off",
        undefined,
        pref,
      ),
      source: tr3("安全守护", "安全守護", "Safety Guard", undefined, pref),
      isError: true,
    };
    host.render();
    return false;
  }

  const ok = await host.applyCommand(recorded.alert.turnOffCommand);
  if (ok) {
    center.recentSafetyAlerts = center.recentSafetyAlerts.filter((r) => r.alert.id !== alertId);
    center.dismissedActivityIds.add(`safety:${alertId}`);
    if (buildActivityFeed(host).length <= 1) {
      center.isExpanded = false;
    }
    host.replyBanner = {
      text: tr3(
        "已关闭「{name}」",
        "已關閉「{name}」",
        "Turned off \"{name}\"",
        { name: targetDevice.name },
        pref,
      ),
      source: tr3("安全守护", "安全守護", "Safety Guard", undefined, pref),
    };
    host.render();
    return true;
  }

  host.render();
  return false;
}

/**
 * True when restoring `step` would escalate the hazard of its device. A facet row carries the
 * meaning of its own restore (an auxiliary switch turned back on, a mode restored away from off),
 * so it is judged by the same table the original tap used, mirroring macOS `confirmUndoTargets`.
 * A cover restore is judged by the direction it actually moves: a garage door returning to its
 * close word or to position 0 is as hazardous as one returning to open, while a curtain restore
 * and a window opener closing stay direct.
 */
export function doesUndoStepActivateHighRiskDevice(
  step: { readonly deviceId: string; readonly commands: readonly DeviceCommand[] },
  devices: readonly SmartDevice[],
  kindSnapshots?: ReadonlyMap<string, SmartDevice["kind"]>,
  facetsById?: Readonly<Record<string, readonly FacetControl[]>>,
): boolean {
  const dev = devices.find((d) => d.id === step.deviceId);
  if (!dev) return false;
  const facets = facetsById?.[dev.id] ?? [];
  const primaryPowerRequiresConfirmation = ManualControlPolicy.requiresConfirmation(
    { targetId: dev.id, operation: { kind: "power", isOn: true } },
    devices,
  );
  const coverRestoreNeedsConfirmation = (restoredOpen: boolean): boolean =>
    ManualControlPolicy.requiresConfirmation(
      { targetId: dev.id, operation: { kind: "power", isOn: restoredOpen } },
      devices,
    );

  let hasNonFacetCommand = false;
  for (const cmd of step.commands) {
    const facetVerdict = facetRestoreNeedsConfirmation(dev, cmd, facets, devices);
    if (facetVerdict !== null) {
      if (facetVerdict) return true;
      continue;
    }
    hasNonFacetCommand = true;
    if (!primaryPowerRequiresConfirmation) continue;
    switch (cmd.kind) {
      case "setSwitch":
        if (cmd.isOn) return true;
        break;
      case "setClimatePower":
        if (cmd.isOn) return true;
        break;
      case "setClimateMode":
        if (cmd.hvacMode.trim().toLowerCase() !== "off") return true;
        break;
      case "setSelectOption":
        if (dev.kind.kind === "camera" || dev.kind.kind === "fridge") break;
        if (dev.kind.kind === "cover") {
          if (coverRestoreNeedsConfirmation(cmd.option === dev.kind.openDescription)) return true;
          break;
        }
        if (cmd.option.trim().toLowerCase() !== "off") return true;
        break;
      case "setNumberValue":
        if (dev.kind.kind === "cover" && coverRestoreNeedsConfirmation(cmd.value > 0)) return true;
        break;
      case "vacuumAction":
        if (cmd.action === "start") return true;
        break;
      case "pressButton":
        if (dev.kind.kind === "appliance" ? dev.kind.startAction?.entityId === cmd.entityId : true) return true;
        break;
      default:
        break;
    }
  }

  if (primaryPowerRequiresConfirmation && (hasNonFacetCommand || step.commands.length === 0)) {
    const snapKind = kindSnapshots?.get(step.deviceId);
    if (snapKind && !isDeviceActiveOn(dev) && isDeviceActiveOn({ ...dev, kind: snapKind })) return true;
  }
  return false;
}

function facetControlForCommand(
  cmd: DeviceCommand,
  facets: readonly FacetControl[],
): { readonly control: FacetControl; readonly value: unknown } | null {
  switch (cmd.kind) {
    case "setMiotProperty": {
      const control = facets.find(
        (item) =>
          item.target?.kind === "property" &&
          item.target.entityId === cmd.entityId &&
          item.target.piid === cmd.piid,
      );
      return control ? { control, value: cmd.value } : null;
    }
    case "setSwitch": {
      const control = facets.find(
        (item) =>
          item.target?.kind === "property" &&
          (item.target.entityId === cmd.entityId || item.target.entityId === `${cmd.entityId}#power`),
      );
      return control ? { control, value: cmd.isOn } : null;
    }
    case "setSelectOption": {
      const control = facets.find(
        (item) =>
          item.target?.kind === "property" &&
          (item.target.entityId === cmd.entityId || item.target.entityId === `${cmd.entityId}#source`),
      );
      return control ? { control, value: cmd.option } : null;
    }
    case "setNumberValue": {
      const control = facets.find(
        (item) =>
          item.target?.kind === "property" &&
          (item.target.entityId === cmd.entityId || item.target.entityId === `${cmd.entityId}#position`),
      );
      return control ? { control, value: cmd.value } : null;
    }
    case "pressButton": {
      const control = facets.find(
        (item) => item.target?.kind === "action" && item.target.entityId === cmd.entityId,
      );
      return control ? { control, value: null } : null;
    }
    default:
      return null;
  }
}

/**
 * The hazard a facet or auxiliary-switch restore carries, judged by the table the original write
 * used. Returns `null` when `cmd` targets the card's own primary control rather than a facet or
 * auxiliary channel.
 */
function facetRestoreNeedsConfirmation(
  dev: SmartDevice,
  cmd: DeviceCommand,
  facets: readonly FacetControl[],
  devices: readonly SmartDevice[],
): boolean | null {
  if (cmd.kind === "setSwitch") {
    if (dev.kind.kind === "plug" && dev.kind.childLockEntityId === cmd.entityId) return false;
    if (dev.kind.kind === "appliance" && dev.kind.light?.entityId === cmd.entityId) return false;
    if (ManualControlPolicy.isPrimaryPowerEntity(dev, cmd.entityId)) return null;
    const matched = facetControlForCommand(cmd, facets);
    if (matched) return ManualControlPolicy.facetRequiresConfirmation(matched.control, matched.value, dev);
    if (!cmd.isOn) return false;
    // Auxiliary switch restore without a cached facet row still ignores the primary-power light mark.
    return ManualControlPolicy.requiresConfirmation(
      { targetId: dev.id, operation: { kind: "power", isOn: true } },
      devices,
      new Set(),
      cmd.entityId,
    );
  }
  const matched = facetControlForCommand(cmd, facets);
  if (matched) return ManualControlPolicy.facetRequiresConfirmation(matched.control, matched.value, dev);
  if (cmd.kind === "pressButton" && dev.kind.kind === "plug" && !ManualControlPolicy.isPrimaryPowerEntity(dev, cmd.entityId)) {
    return true;
  }
  if (cmd.kind === "setMiotProperty") {
    // No row explains this property: only the unmarked device-level hazard can speak.
    return ManualControlPolicy.requiresConfirmation(
      { targetId: dev.id, operation: { kind: "power", isOn: true } },
      devices,
      new Set(),
    );
  }
  return null;
}

type HighRiskUndoRestoreDirection = "open" | "close" | "restore";

function classifyHighRiskUndoStepDirection(
  step: { readonly deviceId: string; readonly commands: readonly DeviceCommand[] },
  devices: readonly SmartDevice[],
  kindSnapshots?: ReadonlyMap<string, SmartDevice["kind"]>,
  facetsById?: Readonly<Record<string, readonly FacetControl[]>>,
): HighRiskUndoRestoreDirection {
  const dev = devices.find((d) => d.id === step.deviceId);
  if (!dev) return "restore";
  const facets = facetsById?.[dev.id] ?? [];
  const directions = new Set<HighRiskUndoRestoreDirection>();
  const primaryPowerRequiresConfirmation = ManualControlPolicy.requiresConfirmation(
    { targetId: dev.id, operation: { kind: "power", isOn: true } },
    devices,
  );
  const coverRestoreNeedsConfirmation = (restoredOpen: boolean): boolean =>
    ManualControlPolicy.requiresConfirmation(
      { targetId: dev.id, operation: { kind: "power", isOn: restoredOpen } },
      devices,
    );

  let hasNonFacetCommand = false;
  for (const cmd of step.commands) {
    const facetVerdict = facetRestoreNeedsConfirmation(dev, cmd, facets, devices);
    if (facetVerdict !== null) {
      if (!facetVerdict) continue;
      if (cmd.kind === "setMiotProperty") {
        if (dev.kind.kind === "cover" && typeof cmd.value === "number") {
          directions.add(cmd.value > 0 ? "open" : "close");
          continue;
        }
        if (dev.kind.kind === "cover" && typeof cmd.value === "string") {
          const normalized = cmd.value.trim().toLowerCase();
          if (cmd.value === dev.kind.closeDescription || normalized === "close") {
            directions.add("close");
            continue;
          }
          if (cmd.value === dev.kind.openDescription || normalized === "open") {
            directions.add("open");
            continue;
          }
        }
        const control = facets.find(
          (item) =>
            item.target?.kind === "property" &&
            item.target.entityId === cmd.entityId &&
            item.target.piid === cmd.piid,
        );
        if (!control) {
          directions.add("open");
          continue;
        }
        if (
          cmd.value === false ||
          cmd.value === 0 ||
          (typeof cmd.value === "string" && cmd.value.trim().toLowerCase() === "off")
        ) {
          directions.add("close");
        } else if (cmd.value === true || cmd.value === 1) {
          directions.add("open");
        } else {
          directions.add("restore");
        }
      } else if (cmd.kind === "setSwitch") {
        directions.add(cmd.isOn ? "open" : "close");
      } else if (cmd.kind === "setSelectOption") {
        directions.add(cmd.option.trim().toLowerCase() === "off" ? "close" : "open");
      } else if (cmd.kind === "pressButton") {
        directions.add("open");
      } else if (cmd.kind === "setNumberValue") {
        directions.add("restore");
      }
      continue;
    }
    hasNonFacetCommand = true;
    if (!primaryPowerRequiresConfirmation) continue;
    switch (cmd.kind) {
      case "setSwitch":
        if (cmd.isOn) directions.add("open");
        break;
      case "setClimatePower":
        if (cmd.isOn) directions.add("open");
        break;
      case "setClimateMode":
        if (cmd.hvacMode.trim().toLowerCase() !== "off") directions.add("open");
        break;
      case "setSelectOption":
        if (dev.kind.kind === "camera" || dev.kind.kind === "fridge") break;
        if (dev.kind.kind === "cover") {
          const restoredOpen = cmd.option === dev.kind.openDescription;
          if (coverRestoreNeedsConfirmation(restoredOpen)) {
            if (cmd.option === dev.kind.closeDescription) {
              directions.add("close");
            } else if (restoredOpen) {
              directions.add("open");
            } else {
              directions.add("restore");
            }
          }
          break;
        }
        if (cmd.option.trim().toLowerCase() !== "off") directions.add("open");
        break;
      case "setNumberValue":
        if (dev.kind.kind === "cover" && coverRestoreNeedsConfirmation(cmd.value > 0)) {
          directions.add(cmd.value > 0 ? "open" : "close");
        }
        break;
      case "vacuumAction":
        if (cmd.action === "start") directions.add("open");
        break;
      case "pressButton":
        if (dev.kind.kind === "appliance" ? dev.kind.startAction?.entityId === cmd.entityId : true) {
          directions.add("open");
        }
        break;
    }
  }

  if (primaryPowerRequiresConfirmation && (hasNonFacetCommand || step.commands.length === 0)) {
    const snapKind = kindSnapshots?.get(step.deviceId);
    if (directions.size === 0 && snapKind && !isDeviceActiveOn(dev) && isDeviceActiveOn({ ...dev, kind: snapKind })) {
      directions.add("open");
    }
  }
  return mergeHighRiskUndoDirections(directions);
}

function mergeHighRiskUndoDirections(
  directions: Iterable<HighRiskUndoRestoreDirection>,
): HighRiskUndoRestoreDirection {
  const unique = new Set(directions);
  if (unique.size === 1) {
    return [...unique][0]!;
  }
  return "restore";
}

export function partitionUndoStepsByHighRiskConfirmation<
  T extends { readonly deviceId: string; readonly commands: readonly DeviceCommand[] },
>(
  host: MenuMijiaWindowsApp,
  steps: readonly T[],
  options: { readonly kindSnapshots?: ReadonlyMap<string, SmartDevice["kind"]>; readonly isArmed: boolean; readonly arm: () => void; readonly disarm: () => void },
): { readonly approvedSteps: T[]; readonly skippedHighRiskSteps: T[]; readonly abortedAllHighRisk: boolean; readonly armedPromptText?: string } {
  const aliased = aliasedHostDevices(host);
  const pref = host.settings.interfaceLanguage;
  const highRiskSet = new Set(
    steps.filter((s) =>
      doesUndoStepActivateHighRiskDevice(s, aliased, options.kindSnapshots, host.deviceFacets),
    ),
  );
  if (highRiskSet.size === 0 || (typeof host.manualControlConfirmationHandler !== "function" && options.isArmed)) {
    options.disarm();
    return { approvedSteps: [...steps], skippedHighRiskSteps: [], abortedAllHighRisk: false };
  }
  const directionForDevice = (deviceId: string): HighRiskUndoRestoreDirection =>
    mergeHighRiskUndoDirections(
      steps
        .filter((s) => s.deviceId === deviceId && highRiskSet.has(s))
        .map((s) => classifyHighRiskUndoStepDirection(s, aliased, options.kindSnapshots, host.deviceFacets)),
    );
  const handler = host.manualControlConfirmationHandler;
  if (typeof handler === "function") {
    options.disarm();
    const decisions = new Map<string, boolean>();
    const approvedSteps: T[] = [];
    const skippedHighRiskSteps: T[] = [];
    const declinedNames: string[] = [];
    for (const step of steps) {
      if (!highRiskSet.has(step)) {
        approvedSteps.push(step);
        continue;
      }
      let allowed = decisions.get(step.deviceId);
      if (allowed === undefined) {
        const name = aliased.find((d) => d.id === step.deviceId)?.name ?? step.deviceId;
        const direction = directionForDevice(step.deviceId);
        const prompt =
          direction === "close"
            ? {
                title: tr3("确定要恢复关闭「{name}」吗？", "確定要恢復關閉「{name}」嗎？", 'Restore "{name}" to closed?', { name }, pref),
                message: tr3("撤销操作将关闭高风险设备「{name}」，请确认现场安全。", "撤銷操作將關閉高風險設備「{name}」，請確認現場安全。", 'Undoing will close high-risk device "{name}". Please confirm it is safe.', { name }, pref),
                confirmTitle: tr3("恢复关闭", "恢復關閉", "Restore Closed", undefined, pref),
                cancelTitle: tr3("跳过", "跳過", "Skip", undefined, pref),
              }
            : direction === "open"
              ? {
                  title: tr3("确定要恢复开启「{name}」吗？", "確定要恢復開啟「{name}」嗎？", 'Restore "{name}" to ON?', { name }, pref),
                  message: tr3("撤销操作将重新开启高风险设备「{name}」，请确认现场安全。", "撤銷操作將重新開啟高風險設備「{name}」，請確認現場安全。", 'Undoing will turn high-risk device "{name}" back on. Please confirm it is safe.', { name }, pref),
                  confirmTitle: tr3("恢复开启", "恢復開啟", "Restore ON", undefined, pref),
                  cancelTitle: tr3("跳过", "跳過", "Skip", undefined, pref),
                }
              : {
                  title: tr3("确定要恢复「{name}」之前的状态吗？", "確定要恢復「{name}」之前的狀態嗎？", 'Restore "{name}" to its previous state?', { name }, pref),
                  message: tr3("撤销操作将恢复高风险设备「{name}」之前的状态，请确认现场安全。", "撤銷操作將恢復高風險設備「{name}」之前的狀態，請確認現場安全。", 'Undoing will restore high-risk device "{name}" to its previous state. Please confirm it is safe.', { name }, pref),
                  confirmTitle: tr3("确认恢复", "確認恢復", "Confirm Restore", undefined, pref),
                  cancelTitle: tr3("跳过", "跳過", "Skip", undefined, pref),
                };
        allowed = handler(prompt);
        decisions.set(step.deviceId, allowed);
        if (!allowed) declinedNames.push(name);
      }
      (allowed ? approvedSteps : skippedHighRiskSteps).push(step);
    }
    const names = declinedNames.join(pref === "en" ? ", " : "、");
    return {
      approvedSteps,
      skippedHighRiskSteps,
      abortedAllHighRisk: approvedSteps.length === 0,
      ...(declinedNames.length > 0 ? { armedPromptText: tr3("已取消恢复高风险设备「{names}」", "已取消恢復高風險設備「{names}」", 'Skipped restoring high-risk device "{names}"', { names }, pref) } : {}),
    };
  }
  options.arm();
  const seenIds = new Set<string>();
  const highRiskNames: string[] = [];
  const highRiskDirections: HighRiskUndoRestoreDirection[] = [];
  for (const step of steps) {
    if (!highRiskSet.has(step) || seenIds.has(step.deviceId)) continue;
    seenIds.add(step.deviceId);
    highRiskNames.push(aliased.find((d) => d.id === step.deviceId)?.name ?? step.deviceId);
    highRiskDirections.push(directionForDevice(step.deviceId));
  }
  const names = highRiskNames.join(pref === "en" ? ", " : "、");
  const batchDirection = mergeHighRiskUndoDirections(highRiskDirections);
  const armedPromptText =
    batchDirection === "close"
      ? tr3("撤销将关闭高风险设备「{names}」，再点一次「撤销」确认执行", "撤銷將關閉高風險設備「{names}」，再點一次「撤銷」確認執行", 'Undo will close high-risk device "{names}"; click Undo again to confirm', { names }, pref)
      : batchDirection === "open"
        ? tr3("撤销将重新开启高风险设备「{names}」，再点一次「撤销」确认执行", "撤銷將重新開啟高風險設備「{names}」，再點一次「撤銷」確認執行", 'Undo will turn high-risk device "{names}" back on; click Undo again to confirm', { names }, pref)
        : tr3("撤销将恢复高风险设备「{names}」之前的状态，再点一次「撤销」确认执行", "撤銷將恢復高風險設備「{names}」之前的狀態，再點一次「撤銷」確認執行", 'Undo will restore high-risk device "{names}" to its previous state; click Undo again to confirm', { names }, pref);
  const approvedSteps = steps.filter((s) => !highRiskSet.has(s));
  const skippedHighRiskSteps = steps.filter((s) => highRiskSet.has(s));
  return { approvedSteps, skippedHighRiskSteps, abortedAllHighRisk: approvedSteps.length === 0, armedPromptText };
}

export async function ingestHostHASnapshotForDoorbell(
  host: MenuMijiaWindowsApp,
  snapshot: HASnapshotLike,
  options: {
    readonly nowMs?: number;
    readonly isLocked?: boolean;
    readonly playChime?: boolean;
  } = {},
): Promise<DoorbellResponse[]> {
  const startingRevision = host.sourceRevision ?? 0;
  const startingScope = computeActivityScopeKey(host);
  const center = getHostActivityCenter(host);
  const aliased = aliasedHostDevices(host);
  const rings: DoorbellRing[] = center.doorbellDetector.ingestHASnapshot(snapshot, aliased);
  if (rings.length === 0) return [];

  const isLocked = options.isLocked ?? (await isWorkstationLocked());
  if (
    (host.sourceRevision ?? 0) !== startingRevision ||
    computeActivityScopeKey(host) !== startingScope ||
    (host as HostWithActivity).activityCenter !== center ||
    center.scopeKey !== startingScope ||
    center.lastSourceRevision !== startingRevision
  ) {
    syncSingleOwnerLifecycle(host);
    return [];
  }
  const nowMs = options.nowMs ?? Date.now();
  for (const ring of rings) {
    center.dismissedActivityIds.delete(`doorbell:${ring.key}`);
  }

  const guardPrefs = loadSafetyGuardPrefs(center.storage);
  const responses = center.doorbellCoordinator.handleRings({
    rings,
    devices: aliased,
    isLocked,
    scope: center.scopeKey,
    nowMs,
    playChime: options.playChime ?? guardPrefs.doorbellChime,
  });

  for (const ring of rings) {
    const camDev = aliased.find((d) => d.id === ring.deviceId);
    const camName =
      camDev?.name ??
      tr3("门口门铃", "門口門鈴", "Doorbell", undefined, host.settings.interfaceLanguage);
    const canOpenLive = camDev?.kind.kind === "camera" && cameraSupportsLiveView(camDev.kind);
    void dispatchDesktopNotification(
      host,
      {
        id: `doorbell:${ring.key}`,
        kind: "doorbell",
        deviceId: ring.deviceId,
        title: tr3(
          "{name} 有人按铃",
          "{name} 有人按鈴",
          "{name} Doorbell Rang",
          { name: camName },
          host.settings.interfaceLanguage,
        ),
        body: canOpenLive
          ? tr3(
              "点击面板查看门口实时画面",
              "點擊面板查看門口即時畫面",
              "Open the panel to view live doorway video",
              undefined,
              host.settings.interfaceLanguage,
            )
          : tr3(
              "门口有人按铃",
              "門口有人按鈴",
              "Someone rang the doorbell",
              undefined,
              host.settings.interfaceLanguage,
            ),
        actions: canOpenLive
          ? [
              {
                label: tr3("查看画面", "查看畫面", "View Live", undefined, host.settings.interfaceLanguage),
                arguments: `menumijia://notification/doorbell/${ring.deviceId}`,
              },
            ]
          : [],
      },
      nowMs,
    );
  }

  host.queueBackgroundRender();
  return responses;
}

export function nextBackgroundActivityCadenceMs(host: unknown): number | null {
  if (!isFullPanelHost(host)) return null;
  const center = getHostActivityCenter(host);
  const baseSensorPolicy =
    center.sensorPolicyOverride ??
    loadSensorAlertPolicy(center.storage, center.lastSampledLockState ?? false);
  const needsLockSampling =
    typeof window !== "undefined" &&
    Boolean(window.__TAURI_INTERNALS__?.invoke) &&
    baseSensorPolicy.onlyWhenAway;
  if (needsLockSampling) {
    return 10_000;
  }
  if (isLiveSnapshotReadyForTelemetry(host)) {
    const guardPrefs = loadSafetyGuardPrefs(center.storage);
    if (guardPrefs.enableSafetyAlerts || guardPrefs.enableWeeklyHealthReport) {
      return 60_000;
    }
  }
  return null;
}

export function tickSafetyAndHealth(
  host: unknown,
  nowMs = Date.now(),
): boolean {
  if (!isFullPanelHost(host)) return false;

  const center = getHostActivityCenter(host);
  let needsRender = pruneOrphanedDeviceActivities(host, nowMs);

  const baseSensorPolicy =
    center.sensorPolicyOverride ??
    loadSensorAlertPolicy(center.storage, center.lastSampledLockState ?? false);
  const needsLockSampling =
    typeof window !== "undefined" &&
    Boolean(window.__TAURI_INTERNALS__?.invoke) &&
    baseSensorPolicy.onlyWhenAway;

  if (needsLockSampling && !center.lockPollInFlight) {
    center.lockPollInFlight = true;
    void isWorkstationLocked()
      .then((locked) => {
        center.lockPollInFlight = false;
        if (!isFullPanelHost(host)) return;
        center.lastSampledLockState = locked;
      })
      .catch(() => {
        center.lockPollInFlight = false;
      });
  }

  const isLockedSnapshot = center.lastSampledLockState ?? false;

  if (isLiveSnapshotReadyForTelemetry(host)) {
    const aliased = aliasedHostDevices(host);
    const evaluation = safetyEvaluationDevices(host, aliased);
    const guardPrefs = loadSafetyGuardPrefs(center.storage);
    const effectivePolicy: SensorAlertPolicy = {
      ...baseSensorPolicy,
      includesAway: baseSensorPolicy.includesAway || isLockedSnapshot,
    };
    const rawFavorites = new Set<string>([
      ...(host.layout?.pinnedDeviceIds ?? []),
      ...(host.settings.layout?.pinnedDeviceIds ?? []),
    ]);
    const favorites =
      guardPrefs.enableSafetyAlerts && guardPrefs.favoriteOffline ? rawFavorites : new Set<string>();
    const rawAlerts = center.safetyMonitor.evaluate({
      devices: evaluation.devices,
      favorites,
      sensorPolicy: effectivePolicy,
      nowMs,
      scope: center.scopeKey,
      deviceFacets: evaluation.facets,
      observationsByDeviceId: center.observationsOverride ?? undefined,
      language: host.settings.interfaceLanguage,
    });
    const newAlerts = filterSafetyAlertsByGuardPrefs(rawAlerts, evaluation.devices, guardPrefs);
    if (recordSafetyAlerts(host, newAlerts, nowMs)) {
      needsRender = true;
    }

    center.offlineHistory.record(aliased, nowMs);

    if (guardPrefs.enableWeeklyHealthReport) {
      const lastDelivered = WeeklyHealthReportSchedule.loadLastDeliveredAtMs(center.storage);
      if (WeeklyHealthReportSchedule.isDue(nowMs, lastDelivered)) {
        deliverWeeklyHealthReport(host, nowMs, { storage: center.storage });
        needsRender = true;
      }
    }
  }

  center.lastEvaluatedAtMs = nowMs;
  return needsRender;
}

export function buildActivityFeed(
  host: MenuMijiaWindowsApp,
  nowMs = Date.now(),
): ActivityFeedItem[] {
  const center = getHostActivityCenter(host);
  pruneOrphanedDeviceActivities(host, nowMs);
  const pref = host.settings.interfaceLanguage;
  const items: ActivityFeedItem[] = [];

  if (
    host.settings.connectionMode === "xiaomiCloud" &&
    host.settings.miSession &&
    !host.miSessionExpired
  ) {
    const expiry = miSessionExpiryState(host.settings.miSession, nowMs);
    if (expiry.kind === "expiringSoon") {
      const noticeId = `notice:miExpiringSoon:${expiry.expiresAtMs}`;
      if (!center.dismissedActivityIds.has(noticeId)) {
        const dateText = new Intl.DateTimeFormat(speechLocale(), {
          month: "short",
          day: "numeric",
        }).format(new Date(expiry.expiresAtMs));
        items.push({
          id: noticeId,
          kind: "miExpiry",
          badge: tr3("即将过期", "即將過期", "Expiring Soon", undefined, pref),
          title: tr3(
            "米家登录将在 {date} 到期",
            "米家登入將在 {date} 到期",
            "Xiaomi Home sign-in expires {date}",
            { date: dateText },
            pref,
          ),
          subtitle: "",
          tone: "warning",
          actionLabel: tr3("重新扫码", "重新掃碼", "Re-scan", undefined, pref),
          actionElementId: "btn-footer-qr",
          isMiExpiryNotice: true,
        });
      }
    }
  }

  const aliased = aliasedHostDevices(host);
  const presentIds = alertDeviceIds(host, aliased);
  // A device of a turned-off type is only read for its alert: it has no card, so "立即关闭" would
  // name a control the panel no longer offers (architecture.md §D).
  const controllableIds = new Set(aliased.map((device) => device.id));
  for (const entry of center.doorbellCoordinator.recentRings) {
    if (entry.scope !== center.scopeKey || !presentIds.has(entry.ring.deviceId)) continue;
    const itemId = `doorbell:${entry.ring.key}`;
    if (center.dismissedActivityIds.has(itemId)) continue;
    const dev = aliased.find((d) => d.id === entry.ring.deviceId);
    const camName = dev?.name ?? entry.ring.entityId;
    const canOpenLive = dev?.kind.kind === "camera" && cameraSupportsLiveView(dev.kind);
    items.push({
      id: itemId,
      kind: "doorbell",
      badge: tr3("门铃按响", "門鈴按響", "Doorbell", undefined, pref),
      title: tr3(
        "{name} 刚刚有人按门铃",
        "{name} 剛剛有人按門鈴",
        "Someone rang {name}",
        { name: camName },
        pref,
      ),
      subtitle: dev?.roomName ?? "",
      tone: "accent",
      ...(canOpenLive
        ? {
            actionLabel: tr3("查看画面", "查看畫面", "View Live", undefined, pref),
            actionAttr: "data-activity-open-doorbell",
            actionValue: entry.ring.key,
          }
        : {}),
    });
  }

  for (const recorded of center.recentSafetyAlerts) {
    if (recorded.scope !== center.scopeKey) continue;
    if (center.hasObservedNonEmptyDevices && !presentIds.has(recorded.alert.deviceId)) continue;
    const itemId = `safety:${recorded.alert.id}`;
    if (
      center.dismissedActivityIds.has(itemId) ||
      center.dismissedActivityIds.has(recorded.alert.id)
    ) {
      continue;
    }
    const isDanger = alertItemSeverity(recorded.alert) === "alert";
    items.push({
      id: itemId,
      kind: "safety",
      badge:
        recorded.alert.category === "sensor"
          ? tr3("安防告警", "安防告警", "Security Alert", undefined, pref)
          : tr3("安全守护", "安全守護", "Safety Guard", undefined, pref),
      title: recorded.alert.title,
      subtitle: recorded.alert.body,
      tone: isDanger ? "danger" : "warning",
      ...(recorded.alert.turnOffCommand && controllableIds.has(recorded.alert.deviceId)
        ? {
            actionLabel: tr3("立即关闭", "立即關閉", "Turn Off Now", undefined, pref),
            actionAttr: "data-activity-safety-off",
            actionValue: recorded.alert.id,
          }
        : {}),
    });
  }

  if (center.weeklyReportCard && center.weeklyReportCard.scope === center.scopeKey) {
    const card = center.weeklyReportCard;
    if (!center.dismissedActivityIds.has(card.id)) {
      items.push({
        id: card.id,
        kind: "weeklyReport",
        badge: tr3("健康周报", "健康週報", "Weekly Health", undefined, pref),
        title: tr3(
          "家庭健康周报已生成",
          "家庭健康週報已產生",
          "Weekly Home Health Report Ready",
          undefined,
          pref,
        ),
        subtitle: card.summary,
        tone: "accent",
        actionLabel: tr3("复制 Markdown", "複製 Markdown", "Copy Markdown", undefined, pref),
        actionAttr: "data-activity-copy-health",
        actionValue: card.id,
      });
    }
  }

  if (items.length <= 1 && host.settings.panelTheme !== "classic") {
    center.isExpanded = false;
  }
  return items;
}

/** Split the activity feed into always-visible safety cards and the foldable ordinary capsule. */
export interface TieredActivityFeed {
  readonly pinned: ActivityFeedItem[];
  readonly ordinary: ActivityFeedItem[];
}

const rawSafetyAlertId = (item: ActivityFeedItem): string =>
  item.id.startsWith("safety:") ? item.id.slice("safety:".length) : item.id;

const sensorKindFromAlertId = (id: string): SensorAlertKind | null => {
  const match = /^sensor:(smoke|gas|leak|contact|motion|vibration|lock):/.exec(id);
  return match ? (match[1] as SensorAlertKind) : null;
};

/** Panel tone reads the shared severity table for sensor alerts; other safety rows keep their priority. */
const alertItemSeverity = (alert: SafetyAlert): AlertSeverity => {
  const kind = alert.sensorKind ?? sensorKindFromAlertId(alert.id);
  if (kind !== null) return sensorAlertSeverity(kind);
  return alert.priority === "high" ? "alert" : "warning";
};

const isAlertSeveritySensorItem = (item: ActivityFeedItem): boolean => {
  if (item.kind !== "safety") return false;
  const kind = sensorKindFromAlertId(rawSafetyAlertId(item));
  return kind !== null && sensorAlertSeverity(kind) === "alert";
};

/**
 * macOS `ActivityStackPolicy` parity: smoke, gas, leak, doorbell, missed timers and long-run alerts
 * never fold. Contact, motion, vibration and lock stay pinned only while their alert setting is on and
 * the away-only policy still covers the current presence sample. Offline and low battery are ordinary.
 */
export function isPinnedActivityItem(host: MenuMijiaWindowsApp, item: ActivityFeedItem): boolean {
  if (item.kind !== "safety") return true;
  const raw = rawSafetyAlertId(item);
  const kind = sensorKindFromAlertId(raw);
  if (kind === null) return raw.startsWith("longrun:") || item.actionAttr === "data-activity-safety-off";
  if (sensorAlertIsHazard(kind)) return true;
  const center = getHostActivityCenter(host);
  const policy = center.sensorPolicyOverride ?? loadSensorAlertPolicy(center.storage, center.lastSampledLockState ?? false);
  const enabled = policy.enabled[kind] ?? sensorAlertEnabledByDefault(kind);
  return enabled && !(policy.onlyWhenAway && !policy.includesAway);
}

export function partitionActivityFeed(host: MenuMijiaWindowsApp, items: readonly ActivityFeedItem[]): TieredActivityFeed {
  const pinnedAlerts: ActivityFeedItem[] = [];
  const pinnedOthers: ActivityFeedItem[] = [];
  const ordinary: ActivityFeedItem[] = [];
  for (const item of items) {
    if (!isPinnedActivityItem(host, item)) {
      ordinary.push(item);
    } else if (isAlertSeveritySensorItem(item)) {
      pinnedAlerts.push(item);
    } else {
      pinnedOthers.push(item);
    }
  }
  // macOS `ActivityStackPolicy.partition` parity: an `alert` sensor draws above every other pinned row.
  return { pinned: [...pinnedAlerts, ...pinnedOthers], ordinary };
}

/**
 * macOS `ActivityStackView.ordinaryCapsuleSummary` parity: a lone reminder is its own title, and the English
 * plural counts the reminders *after* the first one so the leading title is never counted twice.
 */
export function ordinaryCapsuleSummary(host: MenuMijiaWindowsApp, ordinary: readonly ActivityFeedItem[]): string {
  const first = ordinary[0]?.title ?? "";
  if (first === "") return "";
  if (ordinary.length === 1) return first;
  return tr3("{first} 等 {count} 条提醒", "{first} 等 {count} 條提醒", "{first} and {more} more",
    { first, count: ordinary.length, more: ordinary.length - 1 }, host.settings.interfaceLanguage);
}

/**
 * Every ordinary reminder can disappear while the capsule stays open (a device recovers, or the user dismisses
 * each row). A leftover `ordinaryExpanded` would then swallow Escape and leave focus nowhere, so the flag falls
 * with the list (`panelKeyboard.ts` also re-checks the mounted toggle before consuming the key).
 */
function syncOrdinaryExpansion(host: MenuMijiaWindowsApp, ordinary: readonly ActivityFeedItem[]): void {
  if (ordinary.length > 0) return;
  getHostActivityCenter(host).ordinaryExpanded = false;
}

function renderOrdinaryAlertCapsule(host: MenuMijiaWindowsApp, ordinary: readonly ActivityFeedItem[], stackControlsHtml = ""): string {
  const expanded = getHostActivityCenter(host).ordinaryExpanded;
  const pref = host.settings.interfaceLanguage;
  const summary = ordinaryCapsuleSummary(host, ordinary);
  const dismissLabel = tr3("清除全部普通提醒", "清除全部普通提醒", "Dismiss all ordinary alerts", undefined, pref);
  const hintLabel = tr3(expanded ? "收起" : "查看", expanded ? "收起" : "查看", expanded ? "Collapse" : "View", undefined, pref);
  const list = expanded
    ? `<div class="cc-ordinary-list" id="cc-ordinary-alert-list" data-ordinary-list>${ordinary.map((item) => renderSingleActivityRow(host, item, { stackCount: ordinary.length, showStackControls: false })).join("")}</div>`
    : `<div class="cc-ordinary-list" id="cc-ordinary-alert-list" data-ordinary-list hidden></div>`;
  return `<div class="cc-ordinary-alerts" data-ordinary-alerts><div class="cc-ordinary-capsule"><button type="button" class="cc-ordinary-toggle" data-ordinary-alerts-toggle aria-expanded="${expanded}" aria-controls="cc-ordinary-alert-list" title="${host.escapeHtml(summary)}"><span class="cc-ordinary-icon" aria-hidden="true">${SF_ICONS.exclamationTriangleFill}</span><span class="cc-ordinary-summary">${host.escapeHtml(summary)}</span><span class="cc-ordinary-hint">${host.escapeHtml(hintLabel)}</span></button>${stackControlsHtml}<button type="button" class="cc-ordinary-dismiss" data-ordinary-dismiss aria-label="${host.escapeHtml(dismissLabel)}" title="${host.escapeHtml(dismissLabel)}">${SF_ICONS.xmark}</button></div>${list}</div>`;
}

export function dismissOrdinaryActivities(host: MenuMijiaWindowsApp): void {
  for (const item of partitionActivityFeed(host, buildActivityFeed(host)).ordinary) dismissActivityById(host, item.id);
  getHostActivityCenter(host).ordinaryExpanded = false;
}

export const StackedCardGeometry = {
  maxVisible: 3,
  peekReservePx: 15,
  dismissDistanceFraction: 0.4,
  dismissVelocityPxPerSec: 800,
  backplateTransform(depth: number): { readonly scale: number; readonly scaleX: number; readonly offsetY: number; readonly opacity: number } {
    const clamped = Math.min(Math.max(Math.trunc(depth), 0), 2);
    if (clamped === 0) return { scale: 1, scaleX: 1, offsetY: 0, opacity: 1 };
    if (clamped === 1) return { scale: 0.94, scaleX: 0.94, offsetY: 8, opacity: 0.78 };
    return { scale: 0.88, scaleX: 0.88, offsetY: 15, opacity: 0.55 };
  },
  rubberBand(translationPx: number, widthPx: number): number {
    return widthPx <= 0 ? 0 : (translationPx * widthPx * 0.55) / (widthPx + 0.55 * Math.abs(translationPx));
  },
  shouldDismiss(gesture: { readonly translationPx: number; readonly predictedTranslationPx?: number; readonly velocityPxPerSec: number; readonly widthPx: number }): boolean {
    const width = Math.max(1, gesture.widthPx);
    const predicted = gesture.predictedTranslationPx ?? gesture.translationPx + gesture.velocityPxPerSec * 0.12;
    return Math.abs(gesture.translationPx) > width * 0.4 || Math.abs(predicted) > width * 0.4 || Math.abs(gesture.velocityPxPerSec) > 800;
  },
} as const;

export type UpperStackCardKind =
  | "haError" | "miExpiry" | "doorbell" | "safety"
  | "weeklyReport" | "undo" | "reply" | "suggestions" | "proactive"
  | "ordinary";

export interface UpperStackCard {
  readonly id: string;
  readonly kind: UpperStackCardKind;
  readonly isDismissible: boolean;
  readonly html: string;
}

export function structuralActivityStackKey(host: MenuMijiaWindowsApp): string {
  const center = getHostActivityCenter(host);
  const items = buildActivityFeed(host);
  if (items.length === 0) return "";
  return `${center.isExpanded ? 1 : 0}:${items.map((item) => `${item.id}:${item.title}:${item.subtitle}:${item.actionValue ?? ""}`).join("|")}`;
}

function renderSingleActivityRow(
  host: MenuMijiaWindowsApp,
  item: ActivityFeedItem,
  options: { readonly stackCount: number; readonly showStackControls: boolean; readonly isDismissible?: boolean },
): string {
  const pref = host.settings.interfaceLanguage;
  const isDismissible = options.isDismissible ?? true;
  const miAttr = item.isMiExpiryNotice ? " data-mi-expiry-warning" : "";
  const toneClass = item.tone === "danger" ? " is-error" : item.tone === "warning" ? " is-warning" : "";
  const role = item.tone === "danger" ? "alert" : "status";
  const actionButton = item.actionLabel
    ? item.actionElementId
      ? `<button type="button" class="cc-inline-pill" id="${host.escapeHtml(item.actionElementId)}">${host.escapeHtml(item.actionLabel)}</button>`
      : `<button type="button" class="cc-inline-pill" ${item.actionAttr}="${host.escapeHtml(item.actionValue ?? "")}">${host.escapeHtml(item.actionLabel)}</button>`
    : "";
  const stackBadgeButton = options.showStackControls && options.stackCount > 1
    ? `<button type="button" class="cc-inline-pill cc-stack-expand-pill" data-activity-toggle-expand="1" data-upper-toggle-expand="1" aria-expanded="false" title="${host.escapeHtml(tr3("展开全部 {count} 条提醒", "展開全部 {count} 條提醒", "Expand all {count} activities", { count: options.stackCount }, pref))}">+${options.stackCount - 1}</button>`
    : "";
  const dismissLabel = host.escapeHtml(tr3("划掉此条提醒", "劃掉此條提醒", "Dismiss activity", undefined, pref));
  const dismissButton = isDismissible
    ? `<button type="button" class="cc-inline-pill" data-activity-dismiss="${host.escapeHtml(item.id)}" data-upper-dismiss="${host.escapeHtml(item.id)}" aria-label="${dismissLabel}" title="${dismissLabel}">×</button>`
    : "";
  const clearAllLabel = host.escapeHtml(tr3("清空全部提醒", "清空全部提醒", "Clear all activities", undefined, pref));
  const clearAllButton = options.showStackControls && options.stackCount > 1
    ? `<button type="button" class="cc-inline-pill" data-activity-clear-all="1" data-upper-clear-all="1" aria-label="${clearAllLabel}" title="${clearAllLabel}">${host.escapeHtml(tr3("清空", "清空", "Clear", undefined, pref))}</button>`
    : "";
  const textBody = item.subtitle
    ? `${host.escapeHtml(item.title)} · <span style="opacity:0.84;">${host.escapeHtml(item.subtitle)}</span>`
    : host.escapeHtml(item.title);
  return `<div class="win-notif-card cc-feedback-card${toneClass}" role="${role}" data-activity-card="${host.escapeHtml(item.id)}" data-upper-card-id="${host.escapeHtml(item.id)}" data-activity-kind="${item.kind}" data-upper-kind="${item.kind}" data-upper-dismissible="${isDismissible ? "true" : "false"}"${miAttr}>
    <div class="cc-feedback-row" style="display:flex;align-items:center;gap:6px;flex-wrap:wrap;">
      <span class="cc-feedback-badge">${host.escapeHtml(item.badge)}</span>
      <span class="cc-feedback-text" style="flex:1;min-width:120px;">${textBody}</span>
      ${actionButton}${stackBadgeButton}${clearAllButton}${dismissButton}
    </div>
  </div>`;
}

function renderPeekBackplates(totalCount: number): string {
  const visibleDepth = Math.min(totalCount, StackedCardGeometry.maxVisible);
  if (visibleDepth <= 1) return "";
  const plates: string[] = [];
  for (let depth = visibleDepth - 1; depth >= 1; depth -= 1) {
    const tf = StackedCardGeometry.backplateTransform(depth);
    plates.push(`<div class="cc-stack-backplate" data-stack-peek="${depth}" aria-hidden="true" style="--peek-scale:${tf.scaleX};--peek-offset-y:${tf.offsetY}px;--peek-opacity:${tf.opacity};transform:translateY(${tf.offsetY}px) scaleX(${tf.scaleX});opacity:${tf.opacity};"></div>`);
  }
  return plates.join("");
}

export function renderActivityStack(host: MenuMijiaWindowsApp, nowMs = Date.now(), interleavedHtml = ""): string {
  const items = buildActivityFeed(host, nowMs);
  if (items.length === 0) {
    if (interleavedHtml === "") return "";
    return `<section class="cc-activity-stack is-expanded" data-activity-stack data-activity-count="0" data-activity-expanded="false">${interleavedHtml}</section>`;
  }
  const tiered = partitionActivityFeed(host, items);
  syncOrdinaryExpansion(host, tiered.ordinary);
  const pinnedHtml = tiered.pinned
    .map((item) => renderSingleActivityRow(host, item, { stackCount: tiered.pinned.length, showStackControls: false }))
    .join("");
  const ordinaryHtml = tiered.ordinary.length > 0 ? renderOrdinaryAlertCapsule(host, tiered.ordinary) : "";
  if (tiered.pinned.length === 1 && tiered.ordinary.length === 0 && interleavedHtml === "") {
    return `<section class="cc-activity-stack" data-activity-stack data-activity-count="1" data-activity-expanded="false">${pinnedHtml}</section>`;
  }
  const ordinaryExpanded = getHostActivityCenter(host).ordinaryExpanded;
  // Pinned alerts first, then the never-auto-run missed timers, then the foldable ordinary capsule.
  return `<section class="cc-activity-stack is-expanded cc-activity-stack--tiered" data-activity-stack data-activity-count="${items.length}" data-activity-expanded="${ordinaryExpanded}" data-activity-tiered="true">
    ${pinnedHtml ? `<div class="cc-activity-stack-list" style="display:flex;flex-direction:column;gap:6px;">${pinnedHtml}</div>` : ""}
    ${interleavedHtml}
    ${ordinaryHtml}
  </section>`;
}

interface UpperCardFactory {
  readonly id: string;
  readonly kind: UpperStackCardKind;
  readonly isDismissible: boolean;
  readonly render: (opts: { readonly stackCount: number; readonly showStackControls: boolean }) => string;
}

/**
 * #104: returns the aliased wall-switch device when an active, current-revision primary-power
 * `pendingHighRisk` confirmation should offer «这是灯，以后不再询问». Shared by Fluent `liveBanner`
 * and Classic `reply:banner` so both themes apply identical eligibility rules.
 */
export function primaryPowerSwitchLightMarkDevice(
  host: MenuMijiaWindowsApp,
  nowMs = Date.now(),
): SmartDevice | null {
  const armed = host.pendingHighRisk;
  if (
    !armed ||
    !armed.primaryPower ||
    armed.expiresAtMs <= nowMs ||
    armed.sourceRevision !== host.sourceRevision
  ) {
    return null;
  }
  const prefs = host.layout ?? host.settings?.layout;
  const aliased = prefs ? withAliases(prefs, host.devices) : host.devices;
  const device = aliased.find((d) => d.id === armed.deviceId);
  if (!device || isSwitchMarkedAsLight(device.id)) return null;
  return ManualControlPolicy.wallSwitchMayControlLight(device) ? device : null;
}

/** Wall-switch rename guidance under a confirmation, kept when the reply merges into the undo card (#104). */
function feedbackHint(host: MenuMijiaWindowsApp, reply: ReplyBannerState | null, overrideHint?: string | null): string {
  const text = overrideHint ?? reply?.hint;
  return text ? `<p class="cc-feedback-hint">${host.escapeHtml(text)}</p>` : "";
}

function buildUpperCardFactories(host: MenuMijiaWindowsApp, nowMs = Date.now()): UpperCardFactory[] {
  const center = getHostActivityCenter(host);
  const pref = host.settings.interfaceLanguage;
  const dismissLabel = host.escapeHtml(tr3("划掉此条提醒", "劃掉此條提醒", "Dismiss activity", undefined, pref));
  const clearAllLabel = host.escapeHtml(tr3("清空全部提醒", "清空全部提醒", "Clear all activities", undefined, pref));
  const expandStackBtn = (opts: { readonly stackCount: number; readonly showStackControls: boolean }): string =>
    opts.showStackControls && opts.stackCount > 1
      ? `<button type="button" class="cc-inline-pill cc-stack-expand-pill" data-activity-toggle-expand="1" data-upper-toggle-expand="1" aria-expanded="false" title="${host.escapeHtml(tr3("展开全部 {count} 条提醒", "展開全部 {count} 條提醒", "Expand all {count} activities", { count: opts.stackCount }, pref))}">+${opts.stackCount - 1}</button>`
      : "";
  const renderStackBtns = (opts: { readonly stackCount: number; readonly showStackControls: boolean }, cardId: string, isDismissible: boolean, extraDismissId?: string): string => {
    const expandBtn = expandStackBtn(opts);
    const clearBtn = opts.showStackControls && opts.stackCount > 1 ? `<button type="button" class="cc-inline-pill" data-activity-clear-all="1" data-upper-clear-all="1" aria-label="${clearAllLabel}" title="${clearAllLabel}">${host.escapeHtml(tr3("清空", "清空", "Clear", undefined, pref))}</button>` : "";
    const dismissBtn = isDismissible ? `<button type="button" class="cc-inline-pill"${extraDismissId ? ` id="${extraDismissId}"` : ""} data-upper-dismiss="${host.escapeHtml(cardId)}" data-activity-dismiss="${host.escapeHtml(cardId)}" aria-label="${dismissLabel}" title="${dismissLabel}">×</button>` : "";
    return `${expandBtn}${clearBtn}${dismissBtn}`;
  };
  const wrapCard = (id: string, kind: UpperStackCardKind, isDismissible: boolean, cls: string, innerRow: (btns: string) => string, extraAttrs = "", role = "status", extraDismissId?: string): UpperCardFactory => ({
    id, kind, isDismissible,
    render: (opts) => `<div class="win-notif-card ${cls}" role="${role}"${extraAttrs} data-upper-card-id="${id}" data-upper-kind="${kind}" data-upper-dismissible="${isDismissible ? "true" : "false"}">${innerRow(renderStackBtns(opts, id, isDismissible, extraDismissId))}</div>`,
  });

  const factories: UpperCardFactory[] = [];
  if (host.haConnectionError) {
    const errText = host.haConnectionError;
    factories.push(wrapCard("ha:error", "haError", false, "cc-feedback-card is-error", (btns) => `<div class="cc-feedback-row"><span class="cc-feedback-badge">Home Assistant</span><span class="cc-feedback-text">${host.escapeHtml(errText)}</span>${btns}</div>`, " data-ha-error", "alert"));
  }

  const tieredFeed = partitionActivityFeed(host, buildActivityFeed(host, nowMs));
  syncOrdinaryExpansion(host, tieredFeed.ordinary);
  for (const item of tieredFeed.pinned) {
    factories.push({ id: item.id, kind: item.kind, isDismissible: true, render: (opts) => renderSingleActivityRow(host, item, { stackCount: opts.stackCount, showStackControls: opts.showStackControls, isDismissible: true }) });
  }

  if (tieredFeed.ordinary.length > 0) {
    const ordinary = tieredFeed.ordinary;
    factories.push({
      id: "ordinary:alerts",
      kind: "ordinary",
      isDismissible: true,
      // The capsule ignores the stack controls, so a collapsed stack led by it would have no keyboard path to
      // the reminders behind it; hand the +N pill to the capsule row instead (#280 review).
      render: (opts) => `<div class="win-notif-card cc-feedback-card cc-ordinary-card" data-upper-card-id="ordinary:alerts" data-upper-kind="ordinary" data-upper-dismissible="true">${renderOrdinaryAlertCapsule(host, ordinary, expandStackBtn(opts))}</div>`,
    });
  }

  const undoState = computeUndoAvailability(host, nowMs);
  const tracker = undoTrackerFor(host);
  if (!undoState.isAvailable || isUndoHoverPaused(host) || !host.lastUndoAction) {
    tracker.syncAction(null, nowMs);
  } else if (tracker.expiresAtMs !== undoState.expiresAtMs || tracker.summary !== undoState.summary) {
    tracker.syncAction(host.lastUndoAction, nowMs, () => {
      if (host.lastUndoAction && host.lastUndoAction.expiresAtMs <= Date.now()) host.lastUndoAction = null;
      host.queueBackgroundRender();
    });
  }

  const undoDismissKey = host.lastUndoAction ? `undo:${host.lastUndoAction.expiresAtMs}:${host.lastUndoAction.summary}` : "";
  let replyConsumedByUndo = false;
  let manualUndoRendered = false;
  if (undoState.isAvailable && host.lastUndoAction && !center.dismissedActivityIds.has(undoDismissKey)) {
    const reply = host.replyBanner;
    const mergeReply = Boolean(reply && !reply.isError && host.pendingHighRisk === null);
    if (mergeReply) replyConsumedByUndo = true;
    manualUndoRendered = true;
    const badge = mergeReply && reply ? reply.source : t("撤销提示");
    const text = mergeReply && reply ? reply.text : `${host.lastUndoAction.summary} ${t("· 剩余 {remaining}", { remaining: host.formatRemainingMs(Math.max(1000, undoState.remainingMs)) })}`;
    const hint = mergeReply ? feedbackHint(host, reply) : "";
    factories.push(wrapCard("undo:manual", "undo", true, "cc-live-banner cc-feedback-card", (btns) => `<div class="cc-feedback-row"><span class="cc-feedback-badge">${host.escapeHtml(badge)}</span><span class="cc-feedback-text">${host.escapeHtml(text)}</span><button class="cc-inline-pill" id="btn-undo">${t("撤销")}</button>${btns}</div>${hint}`));
  }

  if (host.replyBanner && !replyConsumedByUndo) {
    const reply = host.replyBanner;
    const hasActiveHighRisk = host.pendingHighRisk !== null && host.pendingHighRisk.expiresAtMs > nowMs;
    const isDismissible = !hasActiveHighRisk;
    const markDevice = primaryPowerSwitchLightMarkDevice(host, nowMs);
    const markPill = markDevice
      ? `<button class="cc-inline-pill" data-mark-switch-light="${host.escapeHtml(markDevice.id)}">${t("这是灯，以后不再询问")}</button>`
      : "";
    const hint = feedbackHint(
      host,
      reply,
      markDevice ? ManualControlPolicy.wallSwitchMarkPromptHint(markDevice) : undefined,
    );
    const replyFactory = wrapCard("reply:banner", "reply", isDismissible, `cc-live-banner cc-feedback-card${reply.isError ? " is-error" : ""}`, (btns) => `<div class="cc-feedback-row"><span class="cc-feedback-badge">${host.escapeHtml(reply.source)}</span><span class="cc-feedback-text">${host.escapeHtml(reply.text)}</span>${markPill}${renderMiSceneConfirmation(host)}${!manualUndoRendered && host.undoButtonVisible(nowMs) ? `<button class="cc-inline-pill" id="btn-undo">${t("撤销")}</button>` : ""}${btns}</div>${hint}`, "", reply.isError ? "alert" : "status", "btn-dismiss-banner");
    if (hasActiveHighRisk) factories.unshift(replyFactory);
    else factories.push(replyFactory);
  }
  if (host.pendingSuggestions.length > 0) {
    factories.push(wrapCard("suggestions:pending", "suggestions", true, "cc-feedback-card", (btns) => `<div class="cc-feedback-row"><div class="cc-suggestion-row" style="flex:1;">${host.pendingSuggestions.map((item) => `<button class="cc-inline-pill" data-suggestion-id="${host.escapeHtml(item.id)}">${host.escapeHtml(item.title)}${item.confidencePercent !== null ? ` · ${item.confidencePercent}%` : ""}</button>`).join("")}</div>${btns}</div>`, " data-quick-drawer-item"));
  }
  if (host.pendingSuggestions.length === 0) {
    const items = host.currentProactiveSuggestions();
    if (items.length > 0) {
      const sig = `${proactiveSignature(host)}:${items.map((item) => item.id).join(",")}`;
      if (center.dismissedProactiveSignature !== sig) {
        factories.push(wrapCard("proactive:suggestions", "proactive", true, "cc-feedback-card", (btns) => `<div class="cc-feedback-row"><span class="cc-feedback-badge">${SF_ICONS.sparkles} ${t("猜你想控")}</span><div class="cc-suggestion-row" data-proactive-bar style="flex:1;">${items.map((item) => renderProactiveInlinePill(host, item)).join("")}</div>${btns}</div>`, ' data-quick-drawer-item data-notif-card="proactive"'));
      }
    }
  }
  return factories;
}

export function collectUpperStackCards(host: MenuMijiaWindowsApp, nowMs = Date.now()): UpperStackCard[] {
  const center = getHostActivityCenter(host);
  const factories = buildUpperCardFactories(host, nowMs);
  // Classic keeps the unified stack, but two or more urgent cards may never hide behind the peak card.
  if (classicStackForcedExpanded(host, nowMs)) center.isExpanded = true;
  if (factories.length <= 1) center.isExpanded = false;
  const showCollapsedControls = !center.isExpanded && factories.length > 1;
  return factories.map((f, idx) => ({ id: f.id, kind: f.kind, isDismissible: f.isDismissible, html: f.render({ stackCount: factories.length, showStackControls: showCollapsedControls && idx === 0 }) }));
}

export function classicStackForcedExpanded(host: MenuMijiaWindowsApp, nowMs = Date.now()): boolean {
  const leading = host.haConnectionError ? 1 : 0;
  const pinned = partitionActivityFeed(host, buildActivityFeed(host, nowMs)).pinned.length;
  return leading + pinned > 1;
}

export function renderClassicUnifiedUpperStack(host: MenuMijiaWindowsApp, nowMs = Date.now()): string {
  const center = getHostActivityCenter(host);
  const cards = collectUpperStackCards(host, nowMs);
  if (cards.length === 0) return "";
  const pref = host.settings.interfaceLanguage;
  if (cards.length === 1) return `<section class="cc-upper-stack cc-activity-stack" data-upper-stack data-activity-stack data-activity-count="1" data-activity-expanded="false">${cards[0]!.html}</section>`;
  if (!center.isExpanded) {
    const visibleDepth = Math.min(cards.length, StackedCardGeometry.maxVisible);
    const reservePx = visibleDepth > 1 ? StackedCardGeometry.backplateTransform(visibleDepth - 1).offsetY : 0;
    return `<section class="cc-upper-stack cc-activity-stack is-collapsed" data-upper-stack data-activity-stack data-activity-count="${cards.length}" data-activity-expanded="false" style="position:relative;padding-bottom:${reservePx}px;">${renderPeekBackplates(cards.length)}${cards[0]!.html}</section>`;
  }
  const countTitle = tr3("{count} 条家庭动态", "{count} 條家庭動態", "{count} Home Activities", { count: cards.length }, pref);
  const collapseLabel = tr3("收起", "收起", "Collapse", undefined, pref);
  const clearAllText = tr3("全部忽略", "全部忽略", "Dismiss All", undefined, pref);
  const anyDismissible = cards.some((card) => card.isDismissible);
  const collapseControl = classicStackForcedExpanded(host, nowMs)
    ? ""
    : `<button type="button" class="cc-inline-pill" data-activity-toggle-expand="1" data-upper-toggle-expand="1" aria-expanded="true">${host.escapeHtml(collapseLabel)}</button>`;
  return `<section class="cc-upper-stack cc-activity-stack is-expanded" data-upper-stack data-activity-stack data-activity-count="${cards.length}" data-activity-expanded="true"><div class="cc-activity-stack-header" style="display:flex;align-items:center;justify-content:space-between;padding:2px 6px 4px;font-size:12px;opacity:0.86;"><strong style="display:inline-flex;align-items:center;gap:4px;">${SF_ICONS.sparkles}<span>${host.escapeHtml(countTitle)}</span></strong><div style="display:inline-flex;gap:6px;">${collapseControl}${anyDismissible ? `<button type="button" class="cc-inline-pill" data-activity-clear-all="1" data-upper-clear-all="1">${host.escapeHtml(clearAllText)}</button>` : ""}</div></div><div class="cc-activity-stack-list" style="display:flex;flex-direction:column;gap:6px;">${cards.map((c) => c.html).join("")}</div></section>`;
}

export function dismissActivityById(host: MenuMijiaWindowsApp, activityId: string): void {
  const center = getHostActivityCenter(host);
  const bannerOwnedByPinnedCard = host.pendingHighRisk !== null;
  if (activityId === "ordinary:alerts") {
    dismissOrdinaryActivities(host);
    return;
  }
  if (activityId === "undo:manual") {
    if (host.lastUndoAction) center.dismissedActivityIds.add(`undo:${host.lastUndoAction.expiresAtMs}:${host.lastUndoAction.summary}`);
    host.lastUndoAction = null;
    host.undoBannerUntilMs = 0;
    undoTrackerFor(host).syncAction(null);
    if (host.replyBanner && !host.replyBanner.isError && !bannerOwnedByPinnedCard) host.replyBanner = null;
  } else if (activityId === "proactive:suggestions") {
    const items = host.currentProactiveSuggestions();
    center.dismissedProactiveSignature = items.length > 0 ? `${proactiveSignature(host)}:${items.map((i) => i.id).join(",")}` : proactiveSignature(host);
    center.dismissedActivityIds.add("proactive:suggestions");
  } else if (activityId === "reply:banner") {
    if (!bannerOwnedByPinnedCard) host.replyBanner = null;
  } else if (activityId === "suggestions:pending") {
    host.pendingSuggestions = [];
  } else {
    center.dismissedActivityIds.add(activityId);
    if (activityId.startsWith("safety:")) {
      const rawId = activityId.slice("safety:".length);
      center.recentSafetyAlerts = center.recentSafetyAlerts.filter((r) => r.alert.id !== rawId);
    } else if (activityId.startsWith("doorbell:")) {
      center.doorbellCoordinator.dismissRingKey(activityId.slice("doorbell:".length));
    } else if (center.weeklyReportCard?.id === activityId) {
      center.weeklyReportCard = null;
    }
  }
  const feed = buildActivityFeed(host);
  const remaining = host.settings.panelTheme === "classic" ? collectUpperStackCards(host).length : feed.length;
  if (remaining <= 1) center.isExpanded = false;
  syncOrdinaryExpansion(host, partitionActivityFeed(host, feed).ordinary);
}

export const dismissUpperStackCard = dismissActivityById;

export function dismissAllActivities(host: MenuMijiaWindowsApp): void {
  const center = getHostActivityCenter(host);
  for (const item of buildActivityFeed(host)) {
    center.dismissedActivityIds.add(item.id);
  }
  center.recentSafetyAlerts = [];
  center.weeklyReportCard = null;
  center.doorbellCoordinator.clearAll();
  if (host.settings.panelTheme === "classic") {
    for (const id of ["undo:manual", "proactive:suggestions", "reply:banner", "suggestions:pending"]) dismissActivityById(host, id);
  }
  center.isExpanded = false;
  center.ordinaryExpanded = false;
}

export function bindUnifiedUpperStack(host: MenuMijiaWindowsApp): void {
  const center = getHostActivityCenter(host);
  for (const plate of host.root.querySelectorAll<HTMLElement>(".cc-stack-backplate")) {
    if (plate.closest("[data-exit-ghost]")) continue;
    plate.addEventListener("click", (e) => { e.stopPropagation(); center.isExpanded = true; host.render(); });
  }
  for (const cardEl of host.root.querySelectorAll<HTMLElement>("[data-upper-card-id]")) {
    if (cardEl.closest("[data-exit-ghost]")) continue;
    const cardId = cardEl.dataset.upperCardId ?? cardEl.dataset.activityCard ?? "";
    if (!cardId) continue;
    const isDismissible = cardEl.dataset.upperDismissible !== "false";
    let activePointerId: number | null = null, startX = 0, startY = 0, startTimeMs = 0, lastX = 0, lastTimeMs = 0, velocityPxPerSec = 0, isHorizontalSwipe = false;

    cardEl.addEventListener("pointerdown", (e: PointerEvent) => {
      const target = e.target as Element | null;
      if ((typeof e.button === "number" && e.button !== 0) || target?.closest?.("button, input, select, a, summary")) return;
      // A group card (the ordinary capsule) wraps per-row cards. Only the innermost card owns a swipe, otherwise the
      // outer card captures the pointer for the row's gesture and one swipe drops the whole group.
      if (target?.closest?.("[data-upper-card-id]") !== cardEl) return;
      activePointerId = typeof e.pointerId === "number" ? e.pointerId : 1;
      startX = lastX = e.clientX;
      startY = e.clientY;
      startTimeMs = lastTimeMs = e.timeStamp && e.timeStamp > 0 ? e.timeStamp : performance.now();
      velocityPxPerSec = 0;
      isHorizontalSwipe = false;
      try { cardEl.setPointerCapture?.(activePointerId); } catch {}
    });

    cardEl.addEventListener("pointermove", (e: PointerEvent) => {
      if (activePointerId === null) return;
      const dx = e.clientX - startX, dy = e.clientY - startY;
      if (!isHorizontalSwipe) {
        if (Math.abs(dx) < 6 && Math.abs(dy) < 6) return;
        if (Math.abs(dy) > Math.abs(dx)) { activePointerId = null; return; }
        isHorizontalSwipe = true;
        cardEl.setAttribute("data-stack-dragging", "true");
      }
      const now = e.timeStamp && e.timeStamp > 0 ? e.timeStamp : performance.now();
      velocityPxPerSec = (e.clientX - lastX) / Math.max(0.001, (now - lastTimeMs) / 1000);
      lastX = e.clientX;
      lastTimeMs = now;
      const widthPx = cardEl.getBoundingClientRect().width || cardEl.offsetWidth || 396;
      const tx = (isDismissible ? dx : StackedCardGeometry.rubberBand(dx, widthPx)).toFixed(2);
      cardEl.style.transform = `translate3d(${tx}px, 0px, 0px)`;
      cardEl.style.setProperty("--swipe-x", `${tx}px`);
      // A dismissible card fades as it travels, so letting go past the threshold reads as "gone", not a blink.
      if (isDismissible) cardEl.style.opacity = (1 - Math.min(0.6, Math.abs(dx) / widthPx)).toFixed(3);
    });

    const finishPointer = (e: PointerEvent, cancelled: boolean): void => {
      if (activePointerId === null) return;
      const dx = e.clientX - startX;
      const now = e.timeStamp && e.timeStamp > 0 ? e.timeStamp : performance.now();
      const idleSinceLastMoveMs = now - lastTimeMs;
      const releaseVelocity = idleSinceLastMoveMs > 80
        ? 0
        : Math.abs(velocityPxPerSec) < 1 && Math.abs(dx) > 0
          ? dx / Math.max(0.008, (now - startTimeMs) / 1000)
          : velocityPxPerSec;
      const widthPx = cardEl.getBoundingClientRect().width || cardEl.offsetWidth || 396;
      const ptrId = activePointerId;
      activePointerId = null;
      cardEl.removeAttribute("data-stack-dragging");
      try { cardEl.releasePointerCapture?.(ptrId); } catch {}
      if (!cancelled && isHorizontalSwipe && isDismissible && StackedCardGeometry.shouldDismiss({ translationPx: dx, velocityPxPerSec: releaseVelocity, widthPx })) {
        dismissUpperStackCard(host, cardId);
        host.render();
        return;
      }
      cardEl.style.transform = "translate3d(0px, 0px, 0px)";
      cardEl.style.setProperty("--swipe-x", "0px");
      cardEl.style.removeProperty("opacity");
    };
    cardEl.addEventListener("pointerup", (e: PointerEvent) => finishPointer(e, false));
    cardEl.addEventListener("pointercancel", (e: PointerEvent) => finishPointer(e, true));
    // Another element taking the capture ends the swipe without pointerup/pointercancel.
    cardEl.addEventListener("lostpointercapture", (e: PointerEvent) => {
      if (activePointerId !== null && (typeof e.pointerId !== "number" || e.pointerId === activePointerId)) finishPointer(e, true);
    });
  }
}

export function bindActivityStackAfterRender(host: MenuMijiaWindowsApp): void {
  const center = getHostActivityCenter(host);

  for (const btn of host.root.querySelectorAll<HTMLButtonElement>("[data-ordinary-alerts-toggle]")) {
    if (btn.closest("[data-exit-ghost]")) continue;
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      center.ordinaryExpanded = !center.ordinaryExpanded;
      host.render();
      // `render()` may mount a fresh button, so restore focus for both directions instead of only on expand.
      host.root.querySelector<HTMLButtonElement>("[data-ordinary-alerts-toggle]")?.focus();
    });
  }

  for (const btn of host.root.querySelectorAll<HTMLButtonElement>("[data-ordinary-dismiss]")) {
    if (btn.closest("[data-exit-ghost]")) continue;
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      dismissOrdinaryActivities(host);
      host.render();
      host.root.querySelector<HTMLButtonElement>("#btn-connection-status")?.focus();
    });
  }

  for (const btn of host.root.querySelectorAll<HTMLButtonElement>("[data-activity-toggle-expand]")) {
    if (btn.closest("[data-exit-ghost]")) continue;
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      center.isExpanded = !center.isExpanded;
      host.render();
    });
  }

  for (const btn of host.root.querySelectorAll<HTMLButtonElement>("[data-activity-dismiss], [data-upper-dismiss]")) {
    if (btn.closest("[data-exit-ghost]")) continue;
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      const id = btn.dataset.upperDismiss ?? btn.dataset.activityDismiss;
      if (!id) return;
      dismissActivityById(host, id);
      host.render();
    });
  }

  for (const btn of host.root.querySelectorAll<HTMLButtonElement>("[data-activity-clear-all]")) {
    if (btn.closest("[data-exit-ghost]")) continue;
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      dismissAllActivities(host);
      host.render();
    });
  }

  for (const btn of host.root.querySelectorAll<HTMLButtonElement>("[data-activity-safety-off]")) {
    if (btn.closest("[data-exit-ghost]")) continue;
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      const alertId = btn.dataset.activitySafetyOff;
      if (!alertId) return;
      void executeSafetyTurnOffAction(host, alertId);
    });
  }

  for (const btn of host.root.querySelectorAll<HTMLButtonElement>("[data-activity-copy-health]")) {
    if (btn.closest("[data-exit-ghost]")) continue;
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      void copyWeeklyHealthMarkdown(host);
    });
  }

  for (const btn of host.root.querySelectorAll<HTMLButtonElement>("[data-activity-open-doorbell]")) {
    if (btn.closest("[data-exit-ghost]")) continue;
    btn.addEventListener("click", (e) => {
      e.stopPropagation();
      const ringKey = btn.dataset.activityOpenDoorbell;
      if (!ringKey) return;
      const matched = center.doorbellCoordinator.recentRings.find((r) => r.ring.key === ringKey);
      if (!matched) return;
      host.cameraLive.openCameraLiveView(matched.ring.deviceId);
    });
  }

  bindUnifiedUpperStack(host);

  const hideBtn = host.root.querySelector<HTMLButtonElement>("#btn-hide-panel");
  if (hideBtn) {
    hideBtn.addEventListener("click", () => hideActivitySurfaces(host));
  }

  const hostWithActivity = host as HostWithActivity;
  if (!hostWithActivity.activityWindowLifecycleAbort) {
    // One controller per host: re-renders never add a second copy, and `dispose` aborts every listener.
    const controller = new AbortController();
    hostWithActivity.activityWindowLifecycleAbort = controller;
    const { signal } = controller;
    const ownerDoc = host.root.ownerDocument ?? document;
    const ownerWin = ownerDoc.defaultView ?? window;
    ownerDoc.addEventListener("visibilitychange", () => {
      if (ownerDoc.visibilityState === "hidden") hideActivitySurfaces(host);
    }, { signal });
    ownerWin.addEventListener("blur", () => hideActivitySurfaces(host), { signal });
  }
}
