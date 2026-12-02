import type { FacetControl, SmartDevice } from "../core/models.js";
import type { PollingDecayInputs } from "../core/pollingPolicy.js";
import {
  SENSOR_ALERT_KINDS,
  inferSensorAlertKindsFromMetadata,
  loadSensorAlertPolicy,
  sensorAlertEnabledByDefault,
  type SensorAlertKind,
} from "../core/safetyAndHealth.js";
import { loadSafetyGuardPrefs } from "./safetySettingsView.js";

/**
 * The panel-interaction clock and the two decay gates, read from the host the timer loop and the
 * resume/recovery controller already hold. Windows mirrors macOS `HomeStore` here:
 * `HomeStore+Backend.swift:setPanelVisible` restarts the clock, and `HomeStore+Backend.swift:updatePollingContext`
 * stamps the two derived gates on every context change.
 */
export interface PollingDecayHost {
  /** Epoch ms of the last panel open/close; `null`/missing keeps the closed-panel interval flat. */
  lastPanelInteractionAtMs?: number | null;
  readonly devices?: readonly SmartDevice[];
  readonly deviceFacets?: Readonly<Record<string, readonly FacetControl[]>>;
  readonly layout?: { readonly pinnedDeviceIds?: readonly string[] };
}

/**
 * Restarts the idle clock. Opening or closing the panel is the user touching it, so the 30 min /
 * 2 h stretch never covers a moment the user is here (`HomeStore+Backend.swift:setPanelVisible`).
 */
export function notePanelInteraction(host: PollingDecayHost, nowMs: number = Date.now()): number {
  host.lastPanelInteractionAtMs = nowMs;
  return nowMs;
}

function deviceMatchesEnabledSensorAlert(
  device: SmartDevice,
  facets: readonly FacetControl[],
  enabledKinds: ReadonlySet<SensorAlertKind>,
): boolean {
  if (enabledKinds.size === 0) return false;
  if (device.kind.kind === "sensor") {
    if (device.kind.safetyObservations?.some((obs) => enabledKinds.has(obs.kind))) return true;
    if (device.kind.alertKind && enabledKinds.has(device.kind.alertKind)) return true;
    const inferred = inferSensorAlertKindsFromMetadata(
      `${device.model} ${device.name} ${device.kind.statusText ?? ""}`,
    );
    if (inferred.some((kind) => enabledKinds.has(kind))) return true;
  }
  for (const facet of facets) {
    const direct = inferSensorAlertKindsFromMetadata(`${facet.name} ${facet.title ?? ""}`);
    const kinds = direct.length > 0
      ? direct
      : inferSensorAlertKindsFromMetadata(`${facet.serviceName} ${device.model} ${device.name}`);
    if (kinds.some((kind) => enabledKinds.has(kind))) return true;
  }
  if (device.kind.kind === "generic") {
    const meta = `${device.model} ${device.name} ${device.kind.deviceType} ${device.kind.typeTitle} ${(device.kind.alerts ?? []).join(" ")}`;
    if (inferSensorAlertKindsFromMetadata(meta).some((kind) => enabledKinds.has(kind))) return true;
  }
  return false;
}

function homeHasEligibleSafetyDevice(
  host: PollingDecayHost,
  enabledSensorKinds: ReadonlySet<SensorAlertKind>,
  prefs: ReturnType<typeof loadSafetyGuardPrefs>,
): boolean {
  const devices = host.devices ?? [];
  if (devices.length === 0) return false;
  const pinned = prefs.enableSafetyAlerts && prefs.favoriteOffline && (host.layout?.pinnedDeviceIds?.length ?? 0) > 0
    ? new Set(host.layout!.pinnedDeviceIds)
    : null;
  for (const device of devices) {
    if (deviceMatchesEnabledSensorAlert(device, host.deviceFacets?.[device.id] ?? [], enabledSensorKinds)) {
      return true;
    }
    if (!prefs.enableSafetyAlerts) continue;
    if (pinned?.has(device.id)) return true;
    const k = device.kind;
    if (prefs.longRunningPlug && k.kind === "plug" && k.powerWritable !== false) return true;
    if (
      prefs.longRunningClimate &&
      ((k.kind === "climate" && k.powerWritable !== false) ||
        (k.kind === "appliance" && k.heats && k.powerPresent && k.powerWritable))
    ) {
      return true;
    }
    if (
      prefs.lowBattery &&
      ((k.kind === "sensor" && k.battery !== null) ||
        (k.kind === "cover" && k.batteryPercent !== null) ||
        (k.kind === "vacuum" && k.battery !== null))
    ) {
      return true;
    }
  }
  return false;
}

/**
 * An enabled alert is read out of the polled snapshots, so the poll must not slow down for being
 * idle: a leak or smoke reading that arrives four minutes late is a missed alert, not a staler
 * number (ADR-0023 §4). When the caller supplies the loaded device list, only a home that actually
 * contains a device eligible for an enabled alert keeps the flat 60 s cadence; untracked callers
 * without `devices` stay fail-safe against the enabled switches.
 */
export function safetyAlertsRelyOnPolling(host?: PollingDecayHost): boolean {
  const policy = loadSensorAlertPolicy();
  const enabledSensorKinds = new Set(
    SENSOR_ALERT_KINDS.filter((kind) => policy.enabled[kind] ?? sensorAlertEnabledByDefault(kind)),
  );
  const prefs = loadSafetyGuardPrefs();
  const anyGuardAlertEnabled =
    prefs.enableSafetyAlerts &&
    (prefs.longRunningPlug || prefs.longRunningClimate || prefs.lowBattery || prefs.favoriteOffline);
  if (enabledSensorKinds.size === 0 && !anyGuardAlertEnabled) {
    return false;
  }
  if (!host?.devices || host.devices.length === 0) {
    return true;
  }
  return homeHasEligibleSafetyDevice(host, enabledSensorKinds, prefs);
}

/**
 * Windows keeps no polled number on screen outside the panel: the tray icon is the app logo, and its
 * tooltip is painted by Explorer only while the pointer rests on it, then rebuilt from the newest
 * snapshot (`speechGuard.syncDynamicTrayTooltip`). macOS answers the same question from the menu-bar
 * label (`HomeStore+Metrics.swift:menuBarShowsLiveReading`), which the user keeps in sight all day;
 * a Windows tray label added later must return `true` here and stop the stretch the same way.
 */
export function trayShowsLiveReading(): boolean {
  return false;
}

/**
 * The decay inputs for the current host and preferences. Windows has no Low Power Mode equivalent,
 * and a locked workstation is refused by `refreshDevices` itself rather than by the cadence, so
 * `PollingPolicy` only needs the clock and the two gates.
 */
export function pollingDecayInputs(host: PollingDecayHost): PollingDecayInputs {
  return {
    lastPanelInteractionAtMs: host.lastPanelInteractionAtMs ?? null,
    safetyAlertsRelyOnPolling: safetyAlertsRelyOnPolling(host),
    menuBarShowsLiveReading: trayShowsLiveReading(),
  };
}
