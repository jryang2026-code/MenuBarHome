import { tr3, type LanguagePreference } from "./i18n.js";
import { sensorAlertSeverity } from "./alertSeverity.js";
import { isDeviceActiveOn, type DeviceCommand, type FacetControl, type SmartDevice } from "./models.js";
import { defaultStorage } from "./pollingPolicy.js";
import { formatTemperature } from "./temperature.js";

export { tr3 };

export interface KeyValueStorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem(key: string): void;
}

class MemoryStorage implements KeyValueStorageLike {
  private readonly map = new Map<string, string>();
  public getItem(key: string): string | null { return this.map.get(key) ?? null; }
  public setItem(key: string, value: string): void { this.map.set(key, value); }
  public removeItem(key: string): void { this.map.delete(key); }
}

const fallbackStorage = new MemoryStorage();

export function defaultSafetyStorage(): KeyValueStorageLike {
  return defaultStorage() ?? fallbackStorage;
}

export type SensorAlertKind = "smoke" | "gas" | "leak" | "contact" | "motion" | "vibration" | "lock";

export const SENSOR_ALERT_KINDS: readonly SensorAlertKind[] = [
  "smoke", "gas", "leak", "contact", "motion", "vibration", "lock",
] as const;

export interface SensorObservation {
  readonly kind: SensorAlertKind;
  readonly sourceId: string;
  readonly alarming: boolean;
  readonly reportedAtMs?: number | null;
}

export interface SensorAlertPolicy {
  readonly enabled: Partial<Record<SensorAlertKind, boolean>>;
  readonly onlyWhenAway: boolean;
  readonly includesAway: boolean;
}

export const SENSOR_POLICY_STORAGE_KEY = "safety_sensor_policy_v1";

export function sensorAlertEnabledByDefault(kind: SensorAlertKind): boolean {
  return kind === "smoke" || kind === "gas" || kind === "leak" || kind === "lock";
}

/** Life-safety kinds that stay on 24/7. A lock is an `alert` but still follows away-only. */
export function sensorAlertIsHazard(kind: SensorAlertKind): kind is "smoke" | "gas" | "leak" {
  return kind === "smoke" || kind === "gas" || kind === "leak";
}

export function sensorAlertHonorsAwayLimit(kind: SensorAlertKind): boolean {
  return !sensorAlertIsHazard(kind);
}

export function sensorAlertNotifiesOnFirstSample(kind: SensorAlertKind): boolean {
  return sensorAlertIsHazard(kind);
}

export function sensorAlertSettingsTitle(kind: SensorAlertKind, preference?: LanguagePreference): string {
  switch (kind) {
    case "smoke": return tr3("烟雾告警", "煙霧告警", "Smoke", undefined, preference);
    case "gas": return tr3("燃气告警", "燃氣告警", "Gas", undefined, preference);
    case "leak": return tr3("水浸漏水告警", "水浸漏水告警", "Water leak", undefined, preference);
    case "contact": return tr3("门窗打开", "門窗打開", "Door and window", undefined, preference);
    case "motion": return tr3("人体移动", "人體移動", "Motion", undefined, preference);
    case "vibration": return tr3("异动震动", "異動震動", "Vibration / Tamper", undefined, preference);
    case "lock": return tr3("门锁异常", "門鎖異常", "Door lock alert", undefined, preference);
  }
}

export function sensorAlertNotificationTitle(kind: SensorAlertKind, deviceName: string, preference?: LanguagePreference): string {
  const p = { name: deviceName };
  switch (kind) {
    case "smoke": return tr3("{name} 烟雾告警", "{name} 煙霧告警", "{name} Smoke Alert", p, preference);
    case "gas": return tr3("{name} 燃气告警", "{name} 燃氣告警", "{name} Gas Alert", p, preference);
    case "leak": return tr3("{name} 浸水告警", "{name} 浸水告警", "{name} Water Leak", p, preference);
    case "contact": return tr3("{name} 已打开", "{name} 已打開", "{name} Opened", p, preference);
    case "motion": return tr3("{name} 检测到移动", "{name} 偵測到移動", "{name} Motion Detected", p, preference);
    case "vibration": return tr3("{name} 检测到震动异动", "{name} 偵測到震動異動", "{name} Vibration Detected", p, preference);
    case "lock": return tr3("{name} 门锁异常告警", "{name} 門鎖異常告警", "{name} Lock Alert", p, preference);
  }
}

export function createDefaultSensorAlertPolicy(includesAway = false): SensorAlertPolicy {
  const enabled: Partial<Record<SensorAlertKind, boolean>> = {};
  for (const kind of SENSOR_ALERT_KINDS) {
    enabled[kind] = sensorAlertEnabledByDefault(kind);
  }
  return {
    enabled,
    onlyWhenAway: false,
    includesAway,
  };
}

export function sensorPolicyAllows(policy: SensorAlertPolicy, kind: SensorAlertKind): boolean {
  const isEnabled = policy.enabled[kind] ?? sensorAlertEnabledByDefault(kind);
  if (!isEnabled) return false;
  if (sensorAlertHonorsAwayLimit(kind) && policy.onlyWhenAway) {
    return policy.includesAway;
  }
  return true;
}

export function loadSensorAlertPolicy(
  storage: KeyValueStorageLike = defaultSafetyStorage(),
  includesAway = false,
): SensorAlertPolicy {
  const base = createDefaultSensorAlertPolicy(includesAway);
  try {
    const raw = storage.getItem(SENSOR_POLICY_STORAGE_KEY);
    if (!raw) return base;
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    const enabledRaw =
      parsed.enabled && typeof parsed.enabled === "object" && !Array.isArray(parsed.enabled)
        ? (parsed.enabled as Record<string, unknown>)
        : {};
    const enabled: Partial<Record<SensorAlertKind, boolean>> = { ...base.enabled };
    for (const kind of SENSOR_ALERT_KINDS) {
      if (typeof enabledRaw[kind] === "boolean") {
        enabled[kind] = enabledRaw[kind] as boolean;
      }
    }
    return {
      enabled,
      onlyWhenAway: typeof parsed.onlyWhenAway === "boolean" ? parsed.onlyWhenAway : false,
      includesAway,
    };
  } catch {
    return base;
  }
}

export function saveSensorAlertPolicy(
  policy: Omit<SensorAlertPolicy, "includesAway"> & { readonly includesAway?: boolean },
  storage: KeyValueStorageLike = defaultSafetyStorage(),
): void {
  try {
    storage.setItem(
      SENSOR_POLICY_STORAGE_KEY,
      JSON.stringify({
        enabled: policy.enabled,
        onlyWhenAway: policy.onlyWhenAway,
      }),
    );
  } catch {
  }
}

const SMOKE_TOKENS = ["smoke", "烟雾", "煙霧", "烟感"];
const GAS_TOKENS = ["gas", "natgas", "燃气", "燃氣", "天然气", "煤气"];
const LEAK_TOKENS = ["water_leak", "water-leak", "submersion", "moisture", "flood", "leak", "水浸", "浸水", "漏水", "溢水"];
const VIBRATION_TOKENS = ["vibration", "tamper", "shake", "tilt", "震动", "振動", "异动", "撬"];
const CONTACT_TOKENS = ["magnet", "contact", "door", "window", "opening", "门窗", "門窗", "门磁", "窗磁"];
const MOTION_TOKENS = ["motion", "occupancy", "presence", "pir", "人体", "人體", "人在", "移动", "移動"];

const looksLikeLockMetadata = (lower: string): boolean =>
  (lower.includes("lock") && !lower.includes("clock") && !lower.includes("block") && !lower.includes("child")) ||
  lower.includes("门锁") ||
  lower.includes("門鎖");

/**
 * A lock's own child lock and its physical button carry the word "lock" without making a device a
 * lock: `miot.lock.ble22` publishes `child-lock`, and aquariums, shower heads, feeders and kettles
 * all publish `physical-controls-locked`. A read plan strips these before asking for the lock
 * signal, so one neutral property cannot decide a whole device.
 */
const LOCK_NEUTRAL_PROPERTY_TOKENS = [
  "child-lock", "child lock", "childlock",
  "physical-controls-locked", "physical-controls-lock",
  "physical control locked", "physical controls locked", "physical-control-locked",
  "童锁", "童鎖",
];

/** Drops the lock-neutral property tokens from one metadata field, lowercased. */
export function stripLockNeutralTokens(text: string): string {
  let out = text.toLowerCase();
  for (const token of LOCK_NEUTRAL_PROPERTY_TOKENS) out = out.split(token).join(" ");
  return out;
}

/**
 * Every sensor-alert kind the given metadata can plausibly report, in the order
 * `inferSensorKindFromMetadata` prefers. A read plan asks this to decide which alert signals a
 * hidden device must keep reading (P3a-W); evaluation still asks the single-kind form.
 */
export interface SensorAlertMetadataOptions {
  /** Match the short ASCII tokens on word edges; a read plan opts in, evaluation does not. */
  readonly wordBoundedShortTokens?: boolean;
}

export function inferSensorAlertKindsFromMetadata(
  text: string,
  options: SensorAlertMetadataOptions = {},
): SensorAlertKind[] {
  const lower = text.toLowerCase();
  const has = (tokens: readonly string[]): boolean =>
    tokens.some((token) => options.wordBoundedShortTokens === true
      ? tokenMatchesOnWordEdge(lower, token)
      : lower.includes(token));
  const kinds: SensorAlertKind[] = [];
  if (has(SMOKE_TOKENS)) kinds.push("smoke");
  if (has(GAS_TOKENS)) kinds.push("gas");
  if (has(LEAK_TOKENS)) kinds.push("leak");
  if (has(VIBRATION_TOKENS)) kinds.push("vibration");
  if (looksLikeLockMetadata(lower)) kinds.push("lock");
  if (has(CONTACT_TOKENS)) kinds.push("contact");
  if (has(MOTION_TOKENS)) kinds.push("motion");
  return kinds;
}

/**
 * A read plan asks for word edges on the short tokens: `Expiration` ends in `pir`, `Indoor` hides
 * `door`, `Milkshake` hides `shake`, and `gas` sits inside `GasStove`, so a plain substring match
 * keeps a hidden card alive for an alert it can never raise. Evaluation keeps the substring form so
 * an alert that already fires never disappears. Longer tokens stay substring matches, which is what
 * `submersion-state` and `water-leak` need. The edge test uses the same letter/digit boundary the
 * facet layer's own alert labels (`isMiotAlertLabel`) use, so a label like `Leaking` is neither a
 * card alert nor a reason to keep reading a hidden card.
 */
const SHORT_ALERT_TOKEN_LENGTH = 5;
const WORD_CHAR = /[a-z0-9]/;
const isWordChar = (char: string): boolean => char !== "" && WORD_CHAR.test(char);

function tokenMatchesOnWordEdge(lowerText: string, token: string): boolean {
  // The hyphen and the underscore are separators here: `water-leak` and `door-dect` name a leak or a
  // door, while `Milkshake` and `Leakage` do not.
  const wordBounded = token.length <= SHORT_ALERT_TOKEN_LENGTH && /^[a-z]+$/.test(token);
  if (!wordBounded) return lowerText.includes(token);
  let from = 0;
  for (;;) {
    const at = lowerText.indexOf(token, from);
    if (at < 0) return false;
    const before = at === 0 ? "" : lowerText.charAt(at - 1);
    const after = lowerText.charAt(at + token.length);
    if (!isWordChar(before) && !isWordChar(after)) return true;
    from = at + 1;
  }
}

function inferSensorKindFromMetadata(text: string): SensorAlertKind | null {
  return inferSensorAlertKindsFromMetadata(text)[0] ?? null;
}

const CLEAR_STATUS_TOKENS = [
  "normal", "clear", "cleared", "closed", "locked", "dry", "safe", "none", "no motion",
  "no smoke", "no gas", "no leak", "no fault", "no alarm", "release", "dust", "nobody",
  "unoccupied", "idle", "off", "false", "正常", "安全", "无异常", "無異常", "解除", "恢复", "恢復",
  "已关闭", "已關閉", "已闭合", "已閉合", "关闭", "關閉", "已上锁", "已上鎖", "已锁", "无人", "無人",
  "无移动", "干燥", "乾燥", "未触发", "未檢測", "未检测", "积灰", "積灰", "无烟雾", "無煙霧",
];

const LOCK_ALARM_TOKENS = [
  "unlocked", "unlock", "jammed", "ajar", "tamper", "forced", "damaged", "broken", "failed", "coerce",
  "timed out", "未上锁", "未上鎖", "已开锁", "已開鎖", "未关", "未關", "虚掩", "撬", "异常", "異常", "告警", "报警",
];

const GENERAL_ALARM_TOKENS = [
  "on", "true", "open", "opened", "detected", "alarm", "alert", "fire", "wet", "leak",
  "smoke", "gas", "motion", "occupied", "moving", "vibrat", "tamper", "triggered",
  "告警", "报警", "報警", "火灾", "火災", "异常", "異常", "打开", "打開", "开启", "開啟", "未关",
  "未關", "有人", "移动", "移動", "漏水", "浸水", "水浸", "烟雾", "煙霧", "燃气",
  "燃氣", "震动", "振動", "触发", "觸發",
];

const NON_SAFETY_FACET_PROP_TOKENS = [
  "mute", "volume", "duration", "timeout", "interval", "sensitivity", "battery", "voltage",
  "version", "language", "angle", "direction", "illumination", "temperature", "humidity",
  "disturb", "child-lock", "indicator", "led", "buzzer", "ringtone", "hour-system",
  "operation-position", "operation-method", "operation-id", "current-time", "history",
  "user-", "credential", "error-code", "reminder", "power-supply", "charge", "usage", "eco",
];

function matchesStatusToken(lower: string, token: string): boolean {
  if (/[^\x00-\x7f]/.test(token) || token.includes(" ")) return lower.includes(token);
  if ((token === "false" || token === "true") && lower.endsWith(token)) return true;
  if (token === "vibrat") return /\bvibrat/i.test(lower);
  const idx = lower.indexOf(token);
  if (idx < 0) return false;
  return new RegExp(`\\b${token}\\b`, "i").test(lower);
}

function isStatusTextCleared(status: string): boolean {
  const lower = status.trim().toLowerCase();
  if (!lower) return true;
  return CLEAR_STATUS_TOKENS.some((token) => matchesStatusToken(lower, token));
}

function isStatusTextAlarming(kind: SensorAlertKind, status: string): boolean {
  const trimmed = status.trim();
  if (!trimmed) return false;
  const lower = trimmed.toLowerCase();
  if (kind === "lock") {
    if (matchesStatusToken(lower, "locked") || lower.includes("已上锁") || lower.includes("已上鎖")) return false;
    return LOCK_ALARM_TOKENS.some((token) => matchesStatusToken(lower, token));
  }
  if (isStatusTextCleared(trimmed)) return false;
  return GENERAL_ALARM_TOKENS.some((token) => matchesStatusToken(lower, token));
}

function evaluateSafetyFacetValue(kind: SensorAlertKind, facet: FacetControl, hasDirectKind: boolean): boolean | null {
  if (facet.target?.kind === "action" || facet.value === null || facet.value === undefined) return null;
  const propLower = `${facet.name} ${facet.title ?? ""}`.toLowerCase();
  if (NON_SAFETY_FACET_PROP_TOKENS.some((t) => propLower.includes(t))) return null;
  const nameLower = facet.name.toLowerCase();
  const isStateProp =
    hasDirectKind ||
    nameLower === "status" ||
    nameLower === "state" ||
    nameLower === "alarm" ||
    nameLower === "event-type" ||
    nameLower === "abnormal-condition" ||
    nameLower.endsWith("-state") ||
    nameLower.endsWith("-alarm") ||
    nameLower.endsWith("-status");
  if (facet.options && facet.options.length > 0) {
    const anyOptionAlarming = facet.options.some((opt) => isStatusTextAlarming(kind, opt.label));
    if (!isStateProp && !anyOptionAlarming) return null;
    if (typeof facet.value === "number" || (typeof facet.value === "string" && facet.value.trim() !== "" && Number.isFinite(Number(facet.value)))) {
      const code = Number(facet.value);
      const matched = facet.options.find((opt) => opt.value === code);
      if (matched) return isStatusTextAlarming(kind, matched.label);
      if (code === 0) return false;
      return facet.options.every((opt) => opt.value > 0 && isStatusTextAlarming(kind, opt.label)) ? code > 0 : false;
    }
    if (typeof facet.value === "string") {
      const trimmed = facet.value.trim();
      if (!trimmed) return null;
      const matched = facet.options.find((opt) => opt.label.toLowerCase() === trimmed.toLowerCase());
      return isStatusTextAlarming(kind, matched ? matched.label : trimmed);
    }
    if (typeof facet.value === "boolean") return facet.value;
    return null;
  }
  if (!isStateProp) return null;
  if (typeof facet.value === "boolean") return facet.value;
  if (typeof facet.value === "number") return facet.value > 0;
  if (typeof facet.value === "string") {
    return facet.value.trim() ? isStatusTextAlarming(kind, facet.value) : null;
  }
  return null;
}

export function extractSensorObservations(
  device: SmartDevice,
  facets: readonly FacetControl[] = [],
  explicitObservations?: readonly SensorObservation[],
  knownKindByDeviceId?: Map<string, SensorAlertKind>,
): SensorObservation[] {
  if (explicitObservations && explicitObservations.length > 0) return [...explicitObservations];
  if (!device.isOnline) return [];

  const results: SensorObservation[] = [];
  const seenSources = new Set<string>();
  const pushObs = (obs: SensorObservation): void => {
    if (seenSources.has(obs.sourceId)) return;
    seenSources.add(obs.sourceId);
    results.push(obs);
  };

  if (device.kind.kind === "sensor") {
    if (device.kind.safetyObservations && device.kind.safetyObservations.length > 0) {
      for (const item of device.kind.safetyObservations) {
        pushObs({ kind: item.kind, sourceId: `${device.id}:${item.entityId}:${item.kind}`, alarming: item.alarming });
      }
    } else {
      const statusText = device.kind.statusText?.trim() ?? "";
      const explicitOrMetaKind =
        device.kind.alertKind ?? inferSensorKindFromMetadata(`${device.model} ${device.name} ${statusText}`) ?? null;
      if (explicitOrMetaKind !== null) knownKindByDeviceId?.set(device.id, explicitOrMetaKind);
      const inferredKind =
        explicitOrMetaKind ?? (statusText !== "" && isStatusTextCleared(statusText) ? (knownKindByDeviceId?.get(device.id) ?? null) : null);
      if (inferredKind !== null && statusText !== "") {
        pushObs({ kind: inferredKind, sourceId: `${device.id}:${inferredKind}`, alarming: isStatusTextAlarming(inferredKind, statusText) });
      }
    }
  }

  const facetObservedKinds = new Set<SensorAlertKind>();
  for (const facet of facets) {
    const directKind = inferSensorKindFromMetadata(`${facet.name} ${facet.title ?? ""}`);
    const kind = directKind ?? inferSensorKindFromMetadata(`${facet.serviceName} ${device.model} ${device.name}`);
    if (!kind) continue;
    const alarming = evaluateSafetyFacetValue(kind, facet, directKind !== null);
    if (alarming === null) continue;
    facetObservedKinds.add(kind);
    pushObs({ kind, sourceId: `${device.id}:facet:${facet.id}:${kind}`, alarming });
  }

  if (device.kind.kind === "generic") {
    const genericMeta = `${device.model} ${device.name} ${device.kind.deviceType} ${device.kind.typeTitle}`;
    const genericKindsSeen = new Set<SensorAlertKind>();
    for (let idx = 0; idx < (device.kind.alerts?.length ?? 0); idx += 1) {
      const alertText = device.kind.alerts?.[idx] ?? "";
      const kind = inferSensorKindFromMetadata(`${genericMeta} ${alertText}`);
      if (kind && !facetObservedKinds.has(kind)) {
        knownKindByDeviceId?.set(device.id, kind);
        genericKindsSeen.add(kind);
        pushObs({ kind, sourceId: `${device.id}:generic:${kind}:${idx}`, alarming: isStatusTextAlarming(kind, alertText) });
      }
    }
    const fallbackKind = inferSensorKindFromMetadata(genericMeta) ?? knownKindByDeviceId?.get(device.id) ?? null;
    if (fallbackKind && !facetObservedKinds.has(fallbackKind) && !genericKindsSeen.has(fallbackKind)) {
      knownKindByDeviceId?.set(device.id, fallbackKind);
      pushObs({ kind: fallbackKind, sourceId: `${device.id}:generic:${fallbackKind}:0`, alarming: false });
    }
  }

  return results;
}

export function formatAlertClockLabel(timestampMs: number): string {
  const d = new Date(timestampMs);
  const pad = (n: number): string => String(n).padStart(2, "0");
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

export type SafetyAlertCategory = "longRun" | "offline" | "lowBattery" | "sensor";

export interface SafetyAlert {
  readonly id: string;
  readonly deviceId: string;
  readonly title: string;
  readonly body: string;
  readonly category: SafetyAlertCategory;
  readonly sensorKind?: SensorAlertKind;
  readonly priority: "high" | "normal";
  readonly turnOffCommand?: DeviceCommand;
}

export interface RecordedSafetyAlert {
  readonly alert: SafetyAlert;
  readonly scope: string;
  readonly dateMs: number;
}

export function evaluateSensorAlerts(
  devices: readonly SmartDevice[],
  ledger: Readonly<Record<string, boolean>>,
  nowMs: number,
  policy: SensorAlertPolicy,
  options: {
    readonly deviceFacets?: Readonly<Record<string, readonly FacetControl[]>>;
    readonly observationsByDeviceId?: Readonly<Record<string, readonly SensorObservation[]>>;
    readonly language?: LanguagePreference;
    readonly knownKindByDeviceId?: Map<string, SensorAlertKind>;
  } = {},
): { readonly alerts: SafetyAlert[]; readonly ledger: Record<string, boolean> } {
  const nextLedger: Record<string, boolean> = { ...ledger };
  const knownKindMap = options.knownKindByDeviceId ?? new Map<string, SensorAlertKind>();
  for (const key of Object.keys(nextLedger)) {
    const parts = key.split(":");
    const maybeKind = (parts[1] === "generic" ? parts[2] : parts[1]) as SensorAlertKind | undefined;
    if (parts[0] && maybeKind && (SENSOR_ALERT_KINDS as readonly string[]).includes(maybeKind) && !knownKindMap.has(parts[0])) {
      knownKindMap.set(parts[0], maybeKind);
    }
  }
  const alerts: SafetyAlert[] = [];

  for (const device of devices) {
    if (device.telemetryStale) continue;
    const observations = extractSensorObservations(
      device,
      options.deviceFacets?.[device.id] ?? [],
      options.observationsByDeviceId?.[device.id],
      knownKindMap,
    );
    for (const obs of observations) {
      const previous = Object.prototype.hasOwnProperty.call(nextLedger, obs.sourceId)
        ? nextLedger[obs.sourceId]
        : undefined;
      nextLedger[obs.sourceId] = obs.alarming;
      const firstSample = previous === undefined && sensorAlertNotifiesOnFirstSample(obs.kind);
      const rose = obs.alarming && (previous === false || firstSample);
      if (!rose || !sensorPolicyAllows(policy, obs.kind)) continue;

      const detectedAtMs = obs.reportedAtMs ?? nowMs;
      const clock = formatAlertClockLabel(detectedAtMs);
      const roomLabel = device.roomName.trim() || tr3("未分配房间", "未分配房間", "Unassigned", undefined, options.language);
      alerts.push({
        id: `sensor:${obs.kind}:${obs.sourceId}:${Math.floor(detectedAtMs / 1000)}`,
        deviceId: device.id,
        title: sensorAlertNotificationTitle(obs.kind, device.name, options.language),
        body: tr3(
          "「{name}」（{room}）于 {clock} 触发",
          "「{name}」（{room}）於 {clock} 觸發",
          "\"{name}\" ({room}) triggered at {clock}",
          { name: device.name, room: roomLabel, clock },
          options.language,
        ),
        category: "sensor",
        sensorKind: obs.kind,
        priority: sensorAlertSeverity(obs.kind) === "alert" ? "high" : "normal",
      });
    }
  }

  return { alerts, ledger: nextLedger };
}

function extractBatteryPercent(device: SmartDevice): number | null {
  switch (device.kind.kind) {
    case "sensor":
      return device.kind.battery;
    case "cover":
      return device.kind.batteryPercent;
    case "vacuum":
      return device.kind.battery;
    default:
      return null;
  }
}

export class SafetyMonitor {
  public static readonly longRunningPlugMinimumWatts = 300;
  public static readonly longRunningPlugMs = 45 * 60 * 1000;
  public static readonly longRunningClimateMs = 4 * 60 * 60 * 1000;
  public static readonly lowBatteryThresholdPercent = 15;
  public static readonly lowBatteryCooldownMs = 24 * 60 * 60 * 1000;
  public static readonly lowBatteryAlertedAtKey = "safety_low_battery_alerted_at_v1";
  public static readonly sensorEdgeKey = "safety_sensor_edge_v1";

  private readonly storage: KeyValueStorageLike;
  private activeScope: string;
  private previousOnlineDeviceIds = new Set<string>();
  private hasEvaluatedSnapshot = false;
  private lowBatteryAlertedAtMs: Record<string, number> = {};
  private activeSinceByDeviceId = new Map<string, number>();
  private longRunAlertedForSession = new Set<string>();
  private sensorEdge: Record<string, boolean> = {};
  private knownSensorKindByDeviceId = new Map<string, SensorAlertKind>();

  constructor(storage: KeyValueStorageLike = defaultSafetyStorage(), scope = "default") {
    this.storage = storage;
    this.activeScope = scope.trim() || "default";
    this.lowBatteryAlertedAtMs = this.loadNumberMap(SafetyMonitor.lowBatteryAlertedAtKey);
    this.sensorEdge = this.loadBooleanMap(this.currentSensorEdgeStorageKey());
  }

  private currentSensorEdgeStorageKey(): string {
    return this.activeScope === "default"
      ? SafetyMonitor.sensorEdgeKey
      : `${SafetyMonitor.sensorEdgeKey}:${this.activeScope}`;
  }

  public setScope(scope: string): void {
    const normalized = scope.trim() || "default";
    if (normalized === this.activeScope) return;
    this.activeScope = normalized;
    this.sensorEdge = this.loadBooleanMap(this.currentSensorEdgeStorageKey());
    this.previousOnlineDeviceIds.clear();
    this.hasEvaluatedSnapshot = false;
    this.activeSinceByDeviceId.clear();
    this.longRunAlertedForSession.clear();
    this.knownSensorKindByDeviceId.clear();
  }

  public resetSessionState(nextScope?: string): void {
    this.previousOnlineDeviceIds.clear();
    this.hasEvaluatedSnapshot = false;
    this.activeSinceByDeviceId.clear();
    this.longRunAlertedForSession.clear();
    this.knownSensorKindByDeviceId.clear();
    if (nextScope !== undefined) {
      const normalized = nextScope.trim() || "default";
      this.activeScope = normalized;
      this.sensorEdge = this.loadBooleanMap(this.currentSensorEdgeStorageKey());
    } else {
      this.sensorEdge = {};
      try {
        this.storage.removeItem(this.currentSensorEdgeStorageKey());
      } catch {
      }
    }
  }

  public evaluate(args: {
    readonly devices: readonly SmartDevice[];
    readonly favorites: ReadonlySet<string>;
    readonly sensorPolicy: SensorAlertPolicy;
    readonly nowMs?: number;
    readonly scope?: string;
    readonly deviceFacets?: Readonly<Record<string, readonly FacetControl[]>>;
    readonly observationsByDeviceId?: Readonly<Record<string, readonly SensorObservation[]>>;
    readonly language?: LanguagePreference;
  }): SafetyAlert[] {
    if (args.scope !== undefined) {
      this.setScope(args.scope);
    }
    const nowMs = args.nowMs ?? Date.now();
    const emitted: SafetyAlert[] = [];
    const presentIds = new Set(args.devices.map((d) => d.id));

    for (const id of [...this.activeSinceByDeviceId.keys()]) {
      if (!presentIds.has(id)) this.activeSinceByDeviceId.delete(id);
    }
    for (const id of [...this.longRunAlertedForSession]) {
      if (!presentIds.has(id)) this.longRunAlertedForSession.delete(id);
    }

    for (const dev of args.devices) {
      if (dev.telemetryStale) { this.activeSinceByDeviceId.delete(dev.id); continue; }
      const roomLabel = dev.roomName.trim() || tr3("当前家庭", "目前家庭", "Home", undefined, args.language);

      if (this.hasEvaluatedSnapshot && args.favorites.has(dev.id)) {
        if (this.previousOnlineDeviceIds.has(dev.id) && !dev.isOnline) {
          emitted.push({
            id: `offline:${dev.id}:${Math.floor(nowMs / 1000)}`,
            deviceId: dev.id,
            title: tr3("{name} 已离线", "{name} 已離線", "{name} Offline", { name: dev.name }, args.language),
            body: tr3(
              "{room}的「{name}」刚刚断开连接或断电。",
              "{room}的「{name}」剛剛中斷連線或斷電。",
              "\"{name}\" in {room} just went offline or lost power.",
              { name: dev.name, room: roomLabel },
              args.language,
            ),
            category: "offline",
            priority: "normal",
          });
        }
      }

      const bat = extractBatteryPercent(dev);
      if (dev.isOnline && bat !== null && bat > 0 && bat < SafetyMonitor.lowBatteryThresholdPercent) {
        const lastAlertMs = this.lowBatteryAlertedAtMs[dev.id];
        if (
          lastAlertMs === undefined ||
          nowMs - lastAlertMs >= SafetyMonitor.lowBatteryCooldownMs ||
          nowMs < lastAlertMs
        ) {
          this.lowBatteryAlertedAtMs[dev.id] = nowMs;
          this.persistNumberMap(SafetyMonitor.lowBatteryAlertedAtKey, this.lowBatteryAlertedAtMs);
          const roundedBat = Math.round(bat);
          emitted.push({
            id: `battery:${dev.id}`,
            deviceId: dev.id,
            title: tr3(
              "{name} 电量低 ({bat}%)",
              "{name} 電量低 ({bat}%)",
              "{name} Low Battery ({bat}%)",
              { name: dev.name, bat: roundedBat },
              args.language,
            ),
            body: tr3(
              "请及时为{room}的「{name}」更换电池或充电。",
              "請及時為{room}的「{name}」更換電池或充電。",
              "Please replace or recharge the battery for \"{name}\" ({room}).",
              { name: dev.name, room: roomLabel },
              args.language,
            ),
            category: "lowBattery",
            priority: "normal",
          });
        }
      }

      if (dev.isOnline && isDeviceActiveOn(dev)) {
        let startedAtMs = this.activeSinceByDeviceId.get(dev.id);
        if (startedAtMs === undefined) {
          startedAtMs = nowMs;
          this.activeSinceByDeviceId.set(dev.id, nowMs);
        }
        const elapsedMs = Math.max(0, nowMs - startedAtMs);
        const kind = dev.kind;

        if (
          kind.kind === "plug" &&
          kind.powerWritable !== false &&
          elapsedMs >= SafetyMonitor.longRunningPlugMs &&
          (kind.powerWatts ?? 0) > SafetyMonitor.longRunningPlugMinimumWatts &&
          !this.longRunAlertedForSession.has(dev.id)
        ) {
          this.longRunAlertedForSession.add(dev.id);
          const watts = Math.round(kind.powerWatts ?? 0);
          emitted.push({
            id: `longrun:${dev.id}`,
            deviceId: dev.id,
            title: tr3("{name} 已开启超过 45 分钟", "{name} 已開啟超過 45 分鐘", "{name} On for Over 45m", { name: dev.name }, args.language),
            body: tr3("当前功率 {watts}W，如需关闭可直接点击通知按钮。", "目前功率 {watts}W，如需關閉可直接點擊通知按鈕。", "Drawing {watts}W. Click the notification action to turn it off.", { watts }, args.language),
            category: "longRun",
            priority: "high",
            turnOffCommand: { kind: "setSwitch", entityId: kind.switchEntityId, isOn: false },
          });
        } else if (
          kind.kind === "climate" &&
          kind.powerWritable !== false &&
          elapsedMs >= SafetyMonitor.longRunningClimateMs &&
          !this.longRunAlertedForSession.has(dev.id)
        ) {
          this.longRunAlertedForSession.add(dev.id);
          const tempLabel = formatTemperature(kind.targetTemperature);
          emitted.push({
            id: `longrun:${dev.id}`,
            deviceId: dev.id,
            title: tr3("{name} 已连续运行 4 小时", "{name} 已連續運作 4 小時", "{name} Running for 4 Hours", { name: dev.name }, args.language),
            body: tr3("当前设定 {temp}，请确认是否仍需开启。", "目前設定 {temp}，請確認是否仍需開啟。", "Target temp {temp}. Check if you still need it running.", { temp: tempLabel }, args.language),
            category: "longRun",
            priority: "high",
            turnOffCommand: { kind: "setClimatePower", entityId: kind.entityId, isOn: false, resumeMode: kind.hvacMode },
          });
        } else if (
          kind.kind === "appliance" &&
          kind.heats &&
          kind.powerPresent &&
          kind.powerWritable &&
          elapsedMs >= SafetyMonitor.longRunningClimateMs &&
          !this.longRunAlertedForSession.has(dev.id)
        ) {
          this.longRunAlertedForSession.add(dev.id);
          const tempLabel = kind.targetTemperature !== null ? formatTemperature(kind.targetTemperature) : "";
          emitted.push({
            id: `longrun:${dev.id}`,
            deviceId: dev.id,
            title: tr3("{name} 已连续运行 4 小时", "{name} 已連續運作 4 小時", "{name} Running for 4 Hours", { name: dev.name }, args.language),
            body: tempLabel
              ? tr3("当前设定 {temp}，请确认是否仍需开启。", "目前設定 {temp}，請確認是否仍需開啟。", "Target temp {temp}. Check if you still need it running.", { temp: tempLabel }, args.language)
              : tr3("取暖/加热设备已持续开启较长时间，请确认用火用电安全。", "取暖/加熱設備已持續開啟較長時間，請確認用電安全。", "Heating appliance has been running continuously; please verify safety.", undefined, args.language),
            category: "longRun",
            priority: "high",
            turnOffCommand: { kind: "setSwitch", entityId: kind.powerEntityId, isOn: false },
          });
        }
      } else {
        this.activeSinceByDeviceId.delete(dev.id);
        this.longRunAlertedForSession.delete(dev.id);
      }
    }

    const evaluated = evaluateSensorAlerts(args.devices, this.sensorEdge, nowMs, args.sensorPolicy, {
      deviceFacets: args.deviceFacets,
      observationsByDeviceId: args.observationsByDeviceId,
      language: args.language,
      knownKindByDeviceId: this.knownSensorKindByDeviceId,
    });
    if (!shallowEqualBooleanMap(evaluated.ledger, this.sensorEdge)) {
      this.sensorEdge = evaluated.ledger;
      this.persistBooleanMap(this.currentSensorEdgeStorageKey(), this.sensorEdge);
    }
    emitted.push(...evaluated.alerts);

    this.previousOnlineDeviceIds = new Set(args.devices.filter((d) => d.isOnline && !d.telemetryStale).map((d) => d.id));
    this.hasEvaluatedSnapshot = true;
    return emitted;
  }

  private loadNumberMap(key: string): Record<string, number> {
    try {
      const raw = this.storage.getItem(key);
      if (!raw) return {};
      const parsed = JSON.parse(raw) as Record<string, unknown>;
      const out: Record<string, number> = {};
      for (const [k, v] of Object.entries(parsed)) {
        if (typeof v === "number" && Number.isFinite(v)) out[k] = v < 1e11 ? v * 1000 : v;
      }
      return out;
    } catch { return {}; }
  }

  private persistNumberMap(key: string, map: Readonly<Record<string, number>>): void {
    try {
      const secondsMap: Record<string, number> = {};
      for (const [k, ms] of Object.entries(map)) secondsMap[k] = Math.floor(ms / 1000);
      this.storage.setItem(key, JSON.stringify(secondsMap));
    } catch {}
  }

  private loadBooleanMap(key: string): Record<string, boolean> {
    try {
      const raw = this.storage.getItem(key);
      if (!raw) return {};
      const parsed = JSON.parse(raw) as Record<string, unknown>;
      const out: Record<string, boolean> = {};
      for (const [k, v] of Object.entries(parsed)) {
        if (typeof v === "boolean") out[k] = v;
      }
      return out;
    } catch { return {}; }
  }

  private persistBooleanMap(key: string, map: Readonly<Record<string, boolean>>): void {
    try { this.storage.setItem(key, JSON.stringify(map)); } catch {}
  }
}

function shallowEqualBooleanMap(
  a: Readonly<Record<string, boolean>>,
  b: Readonly<Record<string, boolean>>,
): boolean {
  const keysA = Object.keys(a);
  const keysB = Object.keys(b);
  if (keysA.length !== keysB.length) return false;
  for (const k of keysA) {
    if (a[k] !== b[k]) return false;
  }
  return true;
}
