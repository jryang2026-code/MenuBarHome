import { currentLanguage, resolveLanguage, type AppLanguage, type LanguagePreference } from "../core/i18n.js";
import type { HomeScene, SmartDevice } from "../core/models.js";
import {
  SENSOR_ALERT_KINDS,
  defaultSafetyStorage,
  loadSensorAlertPolicy,
  saveSensorAlertPolicy,
  sensorAlertIsHazard,
  sensorAlertSettingsTitle,
  type KeyValueStorageLike,
  type SafetyAlert,
  type SensorAlertKind,
} from "../core/safetyAndHealth.js";
import { safetyRetainedHADevices } from "./cloudRefresh.js";
import {
  getHostActivityCenter,
  isFullPanelHost,
  type HostActivityCenter,
} from "./activityStackView.js";
import type { PersistedSettings, ReplyBannerState } from "./appTypes.js";
import { withAliases, type LayoutPrefs } from "./panelPrefs.js";
import type { SettingsViewContext } from "./settingsViews.js";

export const SAFETY_GUARD_PREFS_KEY = "menumijia.windows.safetyGuardPrefs.v1";

export interface SafetyGuardPreferences {
  readonly enableSafetyAlerts: boolean;
  readonly longRunningPlug: boolean;
  readonly longRunningClimate: boolean;
  readonly favoriteOffline: boolean;
  readonly lowBattery: boolean;
  readonly doorbellChime: boolean;
}

export const DEFAULT_SAFETY_GUARD_PREFS: SafetyGuardPreferences = {
  enableSafetyAlerts: true,
  longRunningPlug: true,
  longRunningClimate: true,
  favoriteOffline: true,
  lowBattery: true,
  doorbellChime: false,
};

export interface AutoSafetySettingsHost {
  readonly root: HTMLElement;
  readonly settings: PersistedSettings;
  devices: SmartDevice[];
  scenes: HomeScene[];
  readonly layout: LayoutPrefs;
  activeSheet: "none" | "onboarding" | "settings";
  replyBanner: ReplyBannerState | null;
  readonly sourceRevision?: number;
  readonly safetyRetainedDevices?: readonly SmartDevice[];
  readonly miAccountsOverride?: readonly import("../core/miAccountsStore.js").MiAccount[] | null;
  readonly multiAccountState?: import("./cloudRefresh.js").HostMultiAccountState | null;
  readonly dualSourceEnabledOverride?: boolean | null;
  readonly dualSourceCoordinator?: import("../core/dualSourceProvider.js").DualSourceCoordinator | null;
  activityCenter?: HostActivityCenter | null;
  render(): void;
}

function effectiveLanguage(pref?: LanguagePreference): AppLanguage {
  if (pref && pref !== "system") return resolveLanguage(pref, []);
  const navLangs =
    typeof window !== "undefined" && Array.isArray(window.navigator?.languages)
      ? window.navigator.languages
      : [];
  return navLangs.length > 0 ? resolveLanguage("system", navLangs) : currentLanguage();
}

function uiText(lang: AppLanguage, zhHans: string, zhHant: string, en: string): string {
  return lang === "en" ? en : lang === "zh-Hant" ? zhHant : zhHans;
}

function resolveHostActivityCenter(host: AutoSafetySettingsHost): HostActivityCenter | null {
  return isFullPanelHost(host) ? getHostActivityCenter(host) : (host.activityCenter ?? null);
}

export function loadSafetyGuardPrefs(storage: KeyValueStorageLike = defaultSafetyStorage()): SafetyGuardPreferences {
  try {
    const raw = storage.getItem(SAFETY_GUARD_PREFS_KEY);
    if (!raw) return { ...DEFAULT_SAFETY_GUARD_PREFS };
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return { ...DEFAULT_SAFETY_GUARD_PREFS };
    const b = (key: keyof SafetyGuardPreferences): boolean =>
      typeof parsed[key] === "boolean" ? (parsed[key] as boolean) : (DEFAULT_SAFETY_GUARD_PREFS[key] as boolean);
    return {
      enableSafetyAlerts: b("enableSafetyAlerts"),
      longRunningPlug: b("longRunningPlug"),
      longRunningClimate: b("longRunningClimate"),
      favoriteOffline: b("favoriteOffline"),
      lowBattery: b("lowBattery"),
      doorbellChime: b("doorbellChime"),
    };
  } catch {
    return { ...DEFAULT_SAFETY_GUARD_PREFS };
  }
}

export function saveSafetyGuardPrefs(
  patch: Partial<SafetyGuardPreferences>,
  storage: KeyValueStorageLike = defaultSafetyStorage(),
): SafetyGuardPreferences {
  const next: SafetyGuardPreferences = { ...loadSafetyGuardPrefs(storage), ...patch };
  try { storage.setItem(SAFETY_GUARD_PREFS_KEY, JSON.stringify(next)); } catch {}
  return next;
}

export function filterSafetyAlertsByGuardPrefs(
  alerts: readonly SafetyAlert[],
  devices: readonly SmartDevice[],
  prefs: SafetyGuardPreferences,
): SafetyAlert[] {
  return alerts.filter((alert) => {
    if (alert.category === "sensor") return true;
    if (!prefs.enableSafetyAlerts) return false;
    if (alert.category === "offline") return prefs.favoriteOffline;
    if (alert.category === "lowBattery") return prefs.lowBattery;
    if (alert.category === "longRun") {
      const dev = devices.find((d) => d.id === alert.deviceId);
      return dev?.kind.kind === "plug" ? prefs.longRunningPlug : prefs.longRunningClimate;
    }
    return true;
  });
}

function pruneDisabledSafetyAlertsFromCenter(
  center: HostActivityCenter,
  devices: readonly SmartDevice[],
  prefs: SafetyGuardPreferences,
): void {
  center.recentSafetyAlerts = center.recentSafetyAlerts.filter((rec) =>
    filterSafetyAlertsByGuardPrefs([rec.alert], devices, prefs).length > 0,
  );
}

function aliasedDevicesFor(devices: readonly SmartDevice[], layout: LayoutPrefs | undefined): SmartDevice[] {
  if (!layout || devices.length === 0) return [...devices];
  const aliased = withAliases(layout, devices);
  const roomAliases = layout.roomAliases;
  return aliased.map((dev, idx) => {
    const orig = devices[idx]!;
    const trimmedName = dev.name.trim() || orig.name;
    const roomAlias = dev.roomId && roomAliases ? roomAliases[dev.roomId]?.trim() : "";
    const effectiveRoom = roomAlias || dev.roomName;
    return trimmedName === dev.name && effectiveRoom === dev.roomName
      ? dev
      : { ...dev, name: trimmedName, roomName: effectiveRoom };
  });
}

export function renderSafetySettingsSections(ctx: SettingsViewContext): string {
  const esc = (v: string) => ctx.escapeHtml(v);
  const center = ctx.activityCenter ?? null;
  const storage = center?.storage ?? defaultSafetyStorage();
  const lang = effectiveLanguage(ctx.settings.interfaceLanguage);

  const safetyPrefs = loadSafetyGuardPrefs(storage);
  const sensorPolicy = loadSensorAlertPolicy(storage);

  const sensorAlertTogglesHtml = SENSOR_ALERT_KINDS.map((kind) => {
    const checked = sensorPolicy.enabled[kind] ?? false;
    const hazardBadge = sensorAlertIsHazard(kind)
      ? ` <span style="font-size: 11px; opacity: 0.68;">(${esc(uiText(lang, "24h 全天候", "24h 全天候", "24/7 always on"))})</span>`
      : "";
    return `<label class="cc-checkbox"><input type="checkbox" id="settings-sensor-alert-${kind}" data-sensor-alert-kind="${kind}" ${checked ? "checked" : ""} /><span>${esc(sensorAlertSettingsTitle(kind, lang))}${hazardBadge}</span></label>`;
  }).join("");

  return `
    <div class="cc-field" data-settings-anchor="safetyAlerts" id="settings-safety-guard-section">
      <div class="cc-field-row">
        <label for="settings-safety-master">${esc(uiText(lang, "主动安全守护与低电量提醒", "主動安全守護與低電量提醒", "Active Safety Guard & Low Battery Alerts"))}</label>
        <input id="settings-safety-master" type="checkbox" ${safetyPrefs.enableSafetyAlerts ? "checked" : ""} />
      </div>
      <div class="cc-timers-stack" style="margin-top: 6px;">
        <label class="cc-checkbox"><input id="settings-safety-plug" type="checkbox" ${safetyPrefs.longRunningPlug ? "checked" : ""} ${safetyPrefs.enableSafetyAlerts ? "" : "disabled"} /><span>${esc(uiText(lang, "大功率插座长开提醒（>300W 连续 45 分钟）", "大功率插座長開提醒（>300W 連續 45 分鐘）", "High-power plug running >45 min (>300W)"))}</span></label>
        <label class="cc-checkbox"><input id="settings-safety-climate" type="checkbox" ${safetyPrefs.longRunningClimate ? "checked" : ""} ${safetyPrefs.enableSafetyAlerts ? "" : "disabled"} /><span>${esc(uiText(lang, "温控与取暖设备长开提醒（连续运行 4 小时）", "溫控與取暖設備長開提醒（連續運作 4 小時）", "Climate & heater running >4 hours"))}</span></label>
        <label class="cc-checkbox"><input id="settings-safety-offline" type="checkbox" ${safetyPrefs.favoriteOffline ? "checked" : ""} ${safetyPrefs.enableSafetyAlerts ? "" : "disabled"} /><span>${esc(uiText(lang, "常用置顶设备离线提醒", "常用置頂設備離線提醒", "Pinned favorite device offline alert"))}</span></label>
        <label class="cc-checkbox"><input id="settings-safety-low-battery" type="checkbox" ${safetyPrefs.lowBattery ? "checked" : ""} ${safetyPrefs.enableSafetyAlerts ? "" : "disabled"} /><span>${esc(uiText(lang, "低电量提醒（电量 < 15%，每 24 小时最多一次）", "低電量提醒（電量 < 15%，每 24 小時最多一次）", "Low battery alert (<15%, 24h cooldown)"))}</span></label>
      </div>
    </div>

    <div class="cc-field" data-settings-anchor="sensorAlerts" id="settings-sensor-alerts-section">
      <label>${esc(uiText(lang, "安防传感器告警", "安防感測器告警", "Security Sensor Alerts"))}</label>
      <div class="cc-timers-stack" style="margin-top: 6px;">${sensorAlertTogglesHtml}</div>
      <div class="cc-field-row" style="margin-top: 8px;">
        <label for="settings-sensor-only-away">${esc(uiText(lang, "门窗、移动与震动仅在离开或锁屏时提醒", "門窗、移動與震動僅在離開或鎖屏時提醒", "Notify door/motion/vibration only when away or locked"))}</label>
        <input id="settings-sensor-only-away" type="checkbox" ${sensorPolicy.onlyWhenAway ? "checked" : ""} />
      </div>
    </div>

    <div class="cc-field" data-settings-anchor="doorbellAutoView" id="settings-doorbell-section">
      <label>${esc(uiText(lang, "Home Assistant 门铃提醒", "Home Assistant 門鈴提醒", "Home Assistant Doorbell Alerts"))}</label>
      <div class="cc-field-row" style="margin-top: 6px;">
        <label for="settings-doorbell-chime">${esc(uiText(lang, "门铃响时播放提示音", "門鈴響時播放提示音", "Play a chime when the doorbell rings"))}</label>
        <input id="settings-doorbell-chime" type="checkbox" ${safetyPrefs.doorbellChime ? "checked" : ""} />
      </div>
    </div>
  `;
}

const isInputEl = (el: unknown): el is HTMLInputElement =>
  Boolean(el && typeof el === "object" && (el as HTMLElement).tagName === "INPUT");

export function bindSafetySettingsEvents(host: AutoSafetySettingsHost): void {
  if (host.activeSheet !== "settings") {
    return;
  }

  const center = resolveHostActivityCenter(host);
  const storage = center?.storage ?? defaultSafetyStorage();
  const aliasedDevices = aliasedDevicesFor(host.devices, host.layout);

  host.root.querySelector("#settings-safety-guard-section")?.addEventListener("change", (event) => {
    const target = event.target;
    if (!isInputEl(target) || target.closest("[data-exit-ghost]")) return;
    const patch: Partial<SafetyGuardPreferences> =
      target.id === "settings-safety-master"
        ? { enableSafetyAlerts: target.checked }
        : target.id === "settings-safety-plug"
          ? { longRunningPlug: target.checked }
          : target.id === "settings-safety-climate"
            ? { longRunningClimate: target.checked }
            : target.id === "settings-safety-offline"
              ? { favoriteOffline: target.checked }
              : target.id === "settings-safety-low-battery"
                ? { lowBattery: target.checked }
                : {};
    if (Object.keys(patch).length === 0) return;
    const saved = saveSafetyGuardPrefs(patch, storage);
    if (center) {
      const safetyDevices = [...(host.safetyRetainedDevices ?? []), ...safetyRetainedHADevices(host)];
      pruneDisabledSafetyAlertsFromCenter(center, [...aliasedDevices, ...safetyDevices], saved);
    }
    host.render();
  });

  host.root.querySelector("#settings-sensor-alerts-section")?.addEventListener("change", (event) => {
    const target = event.target;
    if (!isInputEl(target) || target.closest("[data-exit-ghost]")) return;
    const current = loadSensorAlertPolicy(storage);
    const kindAttr = target.dataset.sensorAlertKind as SensorAlertKind | undefined;
    if (kindAttr && SENSOR_ALERT_KINDS.includes(kindAttr)) {
      saveSensorAlertPolicy(
        { enabled: { ...current.enabled, [kindAttr]: target.checked }, onlyWhenAway: current.onlyWhenAway },
        storage,
      );
      host.render();
    } else if (target.id === "settings-sensor-only-away") {
      saveSensorAlertPolicy({ enabled: current.enabled, onlyWhenAway: target.checked }, storage);
      host.render();
    }
  });

  host.root.querySelector("#settings-doorbell-section")?.addEventListener("change", (event) => {
    const target = event.target as HTMLElement | null;
    if (!target || target.closest("[data-exit-ghost]")) return;
    if (isInputEl(target) && target.id === "settings-doorbell-chime") {
      saveSafetyGuardPrefs({ doorbellChime: target.checked }, storage);
      host.render();
    }
  });
}
