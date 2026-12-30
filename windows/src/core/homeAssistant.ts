import {
  HaBlockedRequestError,
  acquireHaTransportLease,
  effectiveHaRemoteURL,
  getActiveHaEndpoint,
  haConnectionScope,
  invokeHaWithLease,
  isHaBlockedRequestError,
  markHaPrimaryProbed,
  normalizeHomeAssistantScopeUrl,
  setActiveHaEndpoint,
  shouldReprobeHaPrimary,
  type HaEndpointKind,
} from "./haTransportGate.js";
import {
  auxiliaryEntitiesForCover,
  buildBinarySensorKind,
  buildCoverKind,
  buildHAFacets,
  buildHumidifierKind,
  buildMediaPlayerKind,
  buildValveKind,
  buildWaterHeaterKind,
  cachedDeviceFacets,
  cachedExtendedKind,
  claimSafetyBinarySensors,
  haBinarySensorKind,
  haIntFeatures,
  haLightCapabilityFlags,
  haLockStatusText,
  haNumber as number,
  haRoundedInt,
  haStrings as strings,
  haText as text,
  isHAStateAvailable,
  mapHAFacetCommand,
  type HABinaryAlertKind,
  type HARow as Row,
  type HAState,
} from "./haDomains.js";
import { t } from "./i18n.js";
import { sha256 } from "./miCloudCrypto.js";
import { normalizedKelvinBounds } from "./miCloud/synthesis.js";
import { haRemoteCommand, inferHaRemoteProfile, isTvRemoteKey } from "./mediaPlayback.js";
import {
  deviceEnvironmentReading,
  environmentReadingPriority,
  type CoverSpec,
  type DeviceCommand,
  type DeviceKind,
  type FacetControl,
  type SensorSafetyObservationSpec,
  type SensorSpec,
  type SmartDevice,
  type SynthesizedHome,
} from "./models.js";

interface HASnapshot {
  areas: Row[];
  devices: Row[];
  entities: Row[];
  states: HAState[];
}
export interface HaServiceCall {
  domain: string;
  service: string;
  entity_id: string;
  data: Row;
}
export type HAInvoke = <T>(
  command: string,
  args: Record<string, unknown>,
) => Promise<T>;

function object(value: unknown): Row {
  if (!value || typeof value !== "object" || Array.isArray(value))
    throw new Error("Invalid Home Assistant object");
  return Object.fromEntries(Object.entries(value));
}
function rows(value: unknown): Row[] {
  if (!Array.isArray(value)) throw new Error("Invalid Home Assistant list");
  return value.map(object);
}

/** `clock` and `block` contain the letters "lock" but are not door locks. */
function isLockModel(model: string): boolean {
  const lower = model.toLowerCase();
  if (lower.includes(".lock.") || lower.startsWith("lock.") || lower.endsWith(".lock")) return true;
  if (lower.includes("clock") || lower.includes("block")) return false;
  return lower.includes("lock");
}

function decode(value: unknown): HASnapshot {
  const raw = object(value);
  return {
    areas: rows(raw.areas),
    devices: rows(raw.devices),
    entities: rows(raw.entities),
    states: rows(raw.states).map((state) => {
      if (
        typeof state.entity_id !== "string" ||
        typeof state.state !== "string"
      )
        throw new Error("Invalid Home Assistant state");
      return {
        entityId: state.entity_id,
        state: state.state,
        attributes: object(state.attributes),
      };
    }),
  };
}

function requiredText(value: unknown): string {
  if (typeof value !== "string") throw new Error("Invalid cached text");
  return value;
}
function requiredNumber(value: unknown): number {
  if (typeof value !== "number" || !Number.isFinite(value)) throw new Error("Invalid cached number");
  return value;
}
function requiredBoolean(value: unknown): boolean {
  if (typeof value !== "boolean") throw new Error("Invalid cached boolean");
  return value;
}
function nullableText(value: unknown): string | null {
  return value === null ? null : requiredText(value);
}
function nullableNumber(value: unknown): number | null {
  return value === null ? null : requiredNumber(value);
}
function nullableBoolean(value: unknown): boolean | null {
  return value === null ? null : requiredBoolean(value);
}
function requiredStrings(value: unknown): string[] {
  if (!Array.isArray(value)) throw new Error("Invalid cached string list");
  return value.map(requiredText);
}

function requiredCoverSubtype(value: unknown): CoverSpec["subtype"] {
  if (value === "curtain" || value === "window-opener" || value === "garage-door" || value === "clothes-airer") {
    return value;
  }
  throw new Error("Invalid cached cover subtype");
}

function requiredCoverMotion(value: unknown): CoverSpec["motion"] {
  if (value === "stopped" || value === "opening" || value === "closing") {
    return value;
  }
  throw new Error("Invalid cached cover motion");
}

function requiredSensorAlertKind(value: unknown): NonNullable<SensorSpec["alertKind"]> {
  if (
    value === "smoke" ||
    value === "gas" ||
    value === "leak" ||
    value === "contact" ||
    value === "motion" ||
    value === "vibration" ||
    value === "lock"
  ) {
    return value;
  }
  throw new Error("Invalid cached sensor alert kind");
}

function resolveHASafetyAlertKind(
  entities: readonly Row[],
  states: ReadonlyMap<string, HAState>,
  allowObjectIdFallback: boolean,
): NonNullable<SensorSpec["alertKind"]> | undefined {
  const readable: Array<{ entityId: string; alertKind: HABinaryAlertKind }> = [];
  for (const entity of entities) {
    const kind = haBinarySensorKind(entity, states, allowObjectIdFallback);
    const entityId = text(entity.entity_id);
    if (kind !== null && states.has(entityId)) readable.push({ entityId, alertKind: kind });
  }
  if (readable.length === 0) return undefined;
  const active =
    readable.find((item) => states.get(item.entityId)?.state.toLowerCase() === "on") ??
    readable.find((item) => isHAStateAvailable(states.get(item.entityId))) ??
    readable[0]!;
  return active.alertKind;
}

function resolveHASafetyObservations(
  entities: readonly Row[],
  states: ReadonlyMap<string, HAState>,
  allowObjectIdFallback: boolean,
): SensorSafetyObservationSpec[] {
  const out: SensorSafetyObservationSpec[] = [];
  for (const entity of entities) {
    const kind = haBinarySensorKind(entity, states, allowObjectIdFallback);
    const entityId = text(entity.entity_id);
    const st = entityId ? states.get(entityId) : undefined;
    if (kind !== null && st && isHAStateAvailable(st)) {
      out.push({ entityId, kind, alarming: st.state.toLowerCase() === "on" });
    }
  }
  return out;
}

function requiredSafetyObservations(value: unknown): SensorSafetyObservationSpec[] {
  if (!Array.isArray(value)) throw new Error("Invalid cached safety observations");
  return value.map((item) => {
    const rec = object(item);
    return {
      entityId: requiredText(rec.entityId),
      kind: requiredSensorAlertKind(rec.kind),
      alarming: requiredBoolean(rec.alarming),
    };
  });
}

function haPowerWatts(state: HAState | undefined): number | null {
  if (!isHAStateAvailable(state)) return null;
  const raw = number(state?.state);
  if (raw === null || raw < 0) return null;
  const unit = text(state?.attributes.unit_of_measurement).trim();
  let scale: number;
  if (unit === "mW") scale = 0.001;
  else if (unit === "MW") scale = 1_000_000;
  else if (unit === "GW") scale = 1_000_000_000;
  else {
    switch (unit.toLowerCase()) {
      case "":
      case "w":
      case "watt":
      case "watts":
        scale = 1;
        break;
      case "milliwatt":
      case "milliwatts":
        scale = 0.001;
        break;
      case "kw":
      case "kilowatt":
      case "kilowatts":
        scale = 1000;
        break;
      case "megawatt":
      case "megawatts":
        scale = 1_000_000;
        break;
      case "gw":
      case "gigawatt":
      case "gigawatts":
        scale = 1_000_000_000;
        break;
      default:
        return null;
    }
  }
  const scaled = Math.round(raw * scale * 1_000_000) / 1_000_000;
  return Number.isFinite(scaled) ? scaled : null;
}

function haEnergyKwh(state: HAState | undefined): number | null {
  if (!isHAStateAvailable(state)) return null;
  const raw = number(state?.state);
  if (raw === null || raw < 0) return null;
  const unit = text(state?.attributes.unit_of_measurement).trim();
  let scale: number;
  if (unit === "mWh") scale = 0.000_001;
  else if (unit === "MWh") scale = 1000;
  else {
    switch (unit.toLowerCase()) {
      case "":
      case "kwh":
      case "kilowatt-hour":
      case "kilowatt-hours":
      case "kw·h":
        scale = 1;
        break;
      case "wh":
      case "watt-hour":
      case "watt-hours":
      case "w·h":
        scale = 0.001;
        break;
      case "milliwatt-hour":
      case "milliwatt-hours":
        scale = 0.000_001;
        break;
      case "megawatt-hour":
      case "megawatt-hours":
        scale = 1000;
        break;
      case "gwh":
      case "gigawatt-hour":
      case "gigawatt-hours":
        scale = 1_000_000;
        break;
      case "j":
      case "joule":
      case "joules":
        scale = 1 / 3_600_000;
        break;
      case "kj":
        scale = 1 / 3_600;
        break;
      case "mj":
        scale = 1 / 3.6;
        break;
      case "gj":
        scale = 1000 / 3.6;
        break;
      default:
        return null;
    }
  }
  const scaled = Math.round(raw * scale * 1_000_000) / 1_000_000;
  return Number.isFinite(scaled) ? scaled : null;
}

function cachedKind(value: unknown): DeviceKind {
  const k = object(value);
  switch (k.kind) {
    case "light": return { kind: "light", entityId: requiredText(k.entityId), isOn: requiredBoolean(k.isOn), brightnessPercent: nullableNumber(k.brightnessPercent), colorTempKelvin: nullableNumber(k.colorTempKelvin), minKelvin: requiredNumber(k.minKelvin), maxKelvin: requiredNumber(k.maxKelvin), currentEffect: nullableText(k.currentEffect), availableEffects: requiredStrings(k.availableEffects), ...(k.brightnessWritable !== undefined ? { brightnessWritable: requiredBoolean(k.brightnessWritable) } : {}), ...(k.colorWritable !== undefined ? { colorWritable: requiredBoolean(k.colorWritable) } : {}) };
    case "climate": return { kind: "climate", entityId: requiredText(k.entityId), isOn: requiredBoolean(k.isOn), hvacMode: requiredText(k.hvacMode), availableModes: requiredStrings(k.availableModes), targetTemperature: requiredNumber(k.targetTemperature), currentTemperature: nullableNumber(k.currentTemperature), minTemp: requiredNumber(k.minTemp), maxTemp: requiredNumber(k.maxTemp), step: requiredNumber(k.step), fanMode: nullableText(k.fanMode), availableFanModes: requiredStrings(k.availableFanModes), ...(k.swingMode !== undefined ? { swingMode: nullableText(k.swingMode) } : {}), ...(k.availableSwingModes !== undefined ? { availableSwingModes: requiredStrings(k.availableSwingModes) } : {}), ...(k.powerWritable !== undefined ? { powerWritable: requiredBoolean(k.powerWritable) } : {}), ...(k.temperatureWritable !== undefined ? { temperatureWritable: requiredBoolean(k.temperatureWritable) } : {}) };
    case "fan": return { kind: "fan", entityId: requiredText(k.entityId), isOn: requiredBoolean(k.isOn), percentage: nullableNumber(k.percentage), presetMode: nullableText(k.presetMode), availablePresetModes: requiredStrings(k.availablePresetModes), isOscillating: nullableBoolean(k.isOscillating), pm25Density: nullableNumber(k.pm25Density ?? null), airQuality: nullableText(k.airQuality ?? null), temperature: nullableNumber(k.temperature ?? null), humidity: nullableNumber(k.humidity ?? null), filterLifePercent: nullableNumber(k.filterLifePercent ?? null) };
    case "plug": return { kind: "plug", switchEntityId: requiredText(k.switchEntityId), isOn: requiredBoolean(k.isOn), powerWatts: nullableNumber(k.powerWatts), energyKwh: nullableNumber(k.energyKwh ?? null), childLockEntityId: nullableText(k.childLockEntityId), isChildLocked: requiredBoolean(k.isChildLocked) };
    case "fridge": return { kind: "fridge", modeEntityId: nullableText(k.modeEntityId), currentMode: requiredText(k.currentMode), availableModes: requiredStrings(k.availableModes), fridgeCurrentTemp: nullableNumber(k.fridgeCurrentTemp), fridgeTargetTemp: requiredNumber(k.fridgeTargetTemp), fridgeTargetEntityId: nullableText(k.fridgeTargetEntityId), freezerCurrentTemp: nullableNumber(k.freezerCurrentTemp), freezerTargetTemp: requiredNumber(k.freezerTargetTemp), freezerTargetEntityId: nullableText(k.freezerTargetEntityId), ...(k.fridgeTargetPresent !== undefined ? { fridgeTargetPresent: requiredBoolean(k.fridgeTargetPresent) } : {}), ...(k.freezerTargetPresent !== undefined ? { freezerTargetPresent: requiredBoolean(k.freezerTargetPresent) } : {}) };
    case "vacuum": return { kind: "vacuum", entityId: requiredText(k.entityId), status: requiredText(k.status), battery: nullableNumber(k.battery), modeEntityId: nullableText(k.modeEntityId), currentMode: nullableText(k.currentMode), availableModes: requiredStrings(k.availableModes) };
    case "camera": {
      const entityId = requiredText(k.entityId);
      const streamEntityId = nullableText(k.streamEntityId);
      return {
        kind: "camera",
        entityId,
        isOn: requiredBoolean(k.isOn),
        nightShot: nullableText(k.nightShot),
        availableNightShots: requiredStrings(k.availableNightShots),
        motionDetectionEntityId: nullableText(k.motionDetectionEntityId),
        isMotionDetectionOn: nullableBoolean(k.isMotionDetectionOn),
        streamEntityId,
        snapshotPath: null,
        supportsLiveView: !entityId.startsWith("miot:") && Boolean(streamEntityId && !streamEntityId.startsWith("miot:")),
        ...(k.powerWritable !== undefined ? { powerWritable: requiredBoolean(k.powerWritable) } : {}),
      };
    }
    case "cover": return { kind: "cover", entityId: requiredText(k.entityId), subtype: requiredCoverSubtype(k.subtype), positionPercent: nullableNumber(k.positionPercent), positionWritable: requiredBoolean(k.positionWritable), openDescription: nullableText(k.openDescription), closeDescription: nullableText(k.closeDescription), pauseDescription: nullableText(k.pauseDescription), batteryPercent: nullableNumber(k.batteryPercent), faultText: nullableText(k.faultText), motion: requiredCoverMotion(k.motion) };
    case "sensor": return { kind: "sensor", temperature: nullableNumber(k.temperature), humidity: nullableNumber(k.humidity), battery: nullableNumber(k.battery), ...(k.statusText !== undefined && k.statusText !== null ? { statusText: requiredText(k.statusText) } : {}), ...(k.alertKind !== undefined && k.alertKind !== null ? { alertKind: requiredSensorAlertKind(k.alertKind) } : {}), ...(k.safetyObservations !== undefined ? { safetyObservations: requiredSafetyObservations(k.safetyObservations) } : {}) };
    default: return cachedExtendedKind(k);
  }
}

export function parseCachedHAHome(value: unknown): { identity: string; home: SynthesizedHome } | null {
  try {
    const cache = object(value);
    const home = object(cache.home);
    const deviceFacets = cachedDeviceFacets(home.deviceFacets);
    return {
      identity: requiredText(cache.identity),
      home: {
        devices: rows(home.devices).map((d) => ({ id: requiredText(d.id), name: requiredText(d.name), roomId: requiredText(d.roomId), roomName: requiredText(d.roomName), model: requiredText(d.model), isOnline: requiredBoolean(d.isOnline), kind: cachedKind(d.kind) })),
        rooms: rows(home.rooms).map((r) => ({ id: requiredText(r.id), name: requiredText(r.name), deviceCount: requiredNumber(r.deviceCount) })),
        environmentReadings: rows(home.environmentReadings).map((r) => ({ id: requiredText(r.id), label: requiredText(r.label), roomName: requiredText(r.roomName), temperature: nullableNumber(r.temperature), humidity: nullableNumber(r.humidity), battery: nullableNumber(r.battery) })),
        scenes: rows(home.scenes).map((s) => ({ id: requiredText(s.id), name: requiredText(s.name), entityId: requiredText(s.entityId) })),
        ...(deviceFacets !== undefined ? { deviceFacets } : {}),
      },
    };
  } catch {
    return null;
  }
}

export function homeAssistantIdentity(baseURL: string, token: string): string | null {
  try {
    const trimmed = baseURL.trim();
    if (!trimmed || trimmed.includes("\\")) return null;
    // A raw control character (`\t`, `\n`, `\0`) smuggles a second origin past a naive comparison
    // and is not part of any URL a person types, so the identity refuses it outright.
    if (/[\x00-\x1f\x7f]/.test(trimmed)) return null;
    if (/%2e|%2f|%5c/i.test(trimmed)) return null;
    const schemeEnd = trimmed.indexOf("://");
    if (schemeEnd > 0) {
      const afterHostSlash = trimmed.indexOf("/", schemeEnd + 3);
      if (afterHostSlash >= 0) {
        const rawPath = trimmed.slice(afterHostSlash).split(/[?#]/, 1)[0] ?? "";
        if (rawPath.split("/").some((seg) => seg === "." || seg === "..")) return null;
      }
    }
    const url = new URL(trimmed);
    if (
      (url.protocol !== "http:" && url.protocol !== "https:") ||
      url.username ||
      url.password ||
      !url.hostname ||
      url.search ||
      url.hash
    ) {
      return null;
    }
    if (/%2e|%2f|%5c/i.test(url.pathname)) return null;
    const segments = url.pathname.split("/").filter(Boolean);
    if (segments.some((seg) => seg === "." || seg === "..")) return null;
    // Only the real `/api` suffix is stripped: a subpath that happens to end in `/API` is a
    // reverse proxy's own prefix, and folding its case would rewrite the address it lives at.
    const normalizedSegments =
      segments.length > 0 && segments[segments.length - 1] === "api"
        ? segments.slice(0, -1)
        : segments;
    const basePath = normalizedSegments.length > 0 ? `/${normalizedSegments.join("/")}` : "";
    const digest = sha256(new TextEncoder().encode(token));
    return `${url.origin}${basePath}|${Array.from(digest, (byte) => byte.toString(16).padStart(2, "0")).join("")}`;
  } catch {
    return null;
  }
}

export function homeAssistantCommand(
  command: DeviceCommand,
  devices: readonly SmartDevice[],
  deviceFacets?: Readonly<Record<string, readonly FacetControl[]>>,
): DeviceCommand {
  if (command.kind === "setMiotProperty") {
    return mapHAFacetCommand(command, deviceFacets);
  }
  if (command.kind === "remoteSendKey" && !command.profile) {
    const tv = devices.find((entry) => entry.kind.kind === "tv" && entry.kind.remoteEntityId === command.entityId);
    if (tv && tv.kind.kind === "tv" && tv.kind.remoteProfile) {
      return { ...command, profile: tv.kind.remoteProfile };
    }
    return command;
  }
  if (command.kind !== "setClimatePower" || !command.isOn) return command;
  const device = devices.find((entry) => entry.kind.kind === "climate" && entry.kind.entityId === command.entityId);
  if (!device || device.kind.kind !== "climate") throw new Error("Home Assistant climate not found");
  const k = device.kind;
  const resumeMode = [k.hvacMode, command.resumeMode, ...k.availableModes].find(
    (mode) => mode !== "off" && mode !== "unknown" && mode !== "unavailable" && k.availableModes.includes(mode),
  );
  if (!resumeMode) throw new Error("Home Assistant climate has no supported resume mode");
  return { ...command, resumeMode };
}

function cleanHADeviceName(name: string, roomName: string): string {
  let cleanName = name
    .trim()
    .replace(/^(?:直流变频循环扇|米家踢脚线电暖器|Yeelight LED 彩光灯带)\s*/, "")
    .replace(/(?:  灯|  电暖器|  风扇|  音箱|  电视|  开关 开关|  窗帘)$/, "")
    .trim();
  if (cleanName === "吸顶灯" && roomName !== "全屋" && roomName !== t("全屋")) {
    cleanName = `${roomName}吸顶灯`;
  }
  return cleanName || name.trim();
}

const HA_EXCLUDED_SWITCH_TOKENS = [
  "physical_controls_locked", "physical_control_locked", "child_lock", "indicator", "mute",
  "sleep_mode", "countdown", "quick_countdown", "charging_protection", "charge_protection",
  "max_power_limit", "over_use_ele_alert", "power_limit", "cycle",
] as const;

const HA_CHILD_LOCK_SWITCH_TOKENS = [
  "physical_controls_locked", "physical_control_locked", "child_lock",
] as const;

const HA_AUXILIARY_SWITCH_LABEL_MARKERS = [
  "倒计时", "充电保护", "最大功率限制", "过度用电提醒", "指示灯", "物理控制锁", "童锁",
  "勿扰", "循环任务", "countdown", "charging protection", "max power limit", "over-use",
  "overuse", "indicator", "physical control", "child lock", "status, true", "status,true",
  "状态，true", "状态, true", "状态,true",
] as const;

const HA_MAIN_SWITCH_LABELS = new Set([
  "开关", "開關", "插座", "主开关", "电源", "switch", "switch status", "outlet", "power",
]);

const HA_MAIN_SWITCH_TRANSLATION_KEYS = new Set([
  "switch", "switch.on", "switch_status", "outlet", "power",
]);

const HA_MAIN_SWITCH_OBJECT_ID_SUFFIXES = ["_switch", "_switch_status", "_outlet", "_power"] as const;

function haContainsUnderscoreBoundedToken(
  value: string,
  tokens: readonly string[],
): boolean {
  if (!value) return false;
  for (const token of tokens) {
    let start = 0;
    while (start <= value.length - token.length) {
      const index = value.indexOf(token, start);
      if (index < 0) break;
      const validStart = index === 0 || value[index - 1] === "_";
      const end = index + token.length;
      const validEnd = end === value.length || value[end] === "_";
      if (validStart && validEnd) return true;
      start = index + 1;
    }
  }
  return false;
}

function haSwitchObjectId(entityId: string): string {
  const dot = entityId.indexOf(".");
  return (dot >= 0 ? entityId.slice(dot + 1) : entityId).toLowerCase();
}

function haNormalizedLower(value: unknown): string {
  return text(value).trim().toLowerCase();
}

function haNormalizedTranslationKey(raw: string): string {
  return raw.replace(/[.-]/g, "_");
}

/**
 * Strip a leading device name (e.g. `电热蚊香液 开关` -> `开关`, `Countdown Plug` -> `""`)
 * so entity labels can be inspected without matching a user-chosen device name.
 */
function haStrippedSubLabel(raw: string, deviceNames: readonly string[]): string {
  const label = raw.trim();
  if (!label) return "";
  const lower = label.toLowerCase();
  for (const dev of deviceNames) {
    if (lower.startsWith(dev.toLowerCase())) {
      return label.slice(dev.length).trim();
    }
  }
  return label;
}

function haLabelHasAuxiliaryMarker(label: string): boolean {
  const lower = label.toLowerCase();
  return HA_AUXILIARY_SWITCH_LABEL_MARKERS.some((marker) => lower.includes(marker));
}

/** `xiaomi_home` encodes MIoT service/property pairs as `on_p_<siid>_<piid>`. */
function haXiaomiHomeOnPParts(value: string): { siid: number; piid: number } | null {
  const parts = value.split("_").filter(Boolean);
  if (parts.length < 4) return null;
  if (parts[parts.length - 4] !== "on" || parts[parts.length - 3] !== "p") return null;
  const siidText = parts[parts.length - 2] ?? "";
  const piidText = parts[parts.length - 1] ?? "";
  if (!/^\d+$/.test(siidText) || !/^\d+$/.test(piidText)) return null;
  const siid = Number(siidText);
  const piid = Number(piidText);
  if (!Number.isSafeInteger(siid) || !Number.isSafeInteger(piid) || siid <= 0 || piid <= 0) {
    return null;
  }
  return { siid, piid };
}

function haIsNumberedOnSuffix(objectId: string): boolean {
  const parts = objectId.split("_").filter(Boolean);
  return (
    parts.length >= 2 &&
    parts[parts.length - 2] === "on" &&
    /^\d+$/.test(parts[parts.length - 1] ?? "")
  );
}

function haIsGenericOnOrStatusSuffix(objectId: string): boolean {
  return (
    objectId === "on" ||
    objectId === "status" ||
    objectId.endsWith("_on") ||
    objectId.endsWith("_status")
  );
}

function haSlugifyAscii(raw: string): string {
  return raw
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "_")
    .replace(/^_+|_+$/g, "");
}

/**
 * Strip a leading slugified device name (e.g. `countdown_plug` -> `""`,
 * `countdown_plug_quick_countdown` -> `quick_countdown`) so device-name words in
 * `entity_id` do not trigger auxiliary switch exclusion.
 */
function haStrippedObjectId(objectId: string, deviceNameSlugs: readonly string[]): string {
  for (const slug of deviceNameSlugs) {
    if (objectId === slug) return "";
    if (objectId.startsWith(`${slug}_`)) {
      return objectId.slice(slug.length + 1);
    }
  }
  return objectId;
}

function haRankedPrimarySwitches(
  entities: readonly Row[],
  states: ReadonlyMap<string, HAState>,
  deviceNames: readonly string[],
): Row[] {
  const normalizedDeviceNames = Array.from(
    new Set(deviceNames.map((item) => item.trim()).filter(Boolean)),
  ).sort((a, b) => b.length - a.length);
  const deviceNameLowers = new Set(normalizedDeviceNames.map((item) => item.toLowerCase()));
  const deviceNameSlugs = Array.from(
    new Set(normalizedDeviceNames.map(haSlugifyAscii).filter(Boolean)),
  ).sort((a, b) => b.length - a.length);
  const ranked: Array<{
    entry: Row;
    tier: number;
    siid: number;
    piid: number;
    index: number;
  }> = [];
  entities.forEach((entity, index) => {
    const entityId = text(entity.entity_id);
    if (!entityId.startsWith("switch.")) return;
    if (entity.entity_category === "config" || entity.entity_category === "diagnostic") return;
    const state = states.get(entityId);
    if (!state) return;
    const deviceClass = text(state.attributes.device_class).trim().toLowerCase();
    const isOutlet = deviceClass === "outlet";
    const objectId = haSwitchObjectId(entityId);
    const strippedObjectId = haStrippedObjectId(objectId, deviceNameSlugs);
    const rawTranslationKey = haNormalizedLower(entity.translation_key);
    const normalizedTranslationKey = haNormalizedTranslationKey(rawTranslationKey);
    const originalRaw = text(entity.original_name);
    const originalLabel = haNormalizedLower(originalRaw);
    const strippedOriginal = haStrippedSubLabel(originalRaw, normalizedDeviceNames).toLowerCase();
    const friendlyRaw = text(state.attributes.friendly_name);
    const friendlyLabel = haNormalizedLower(friendlyRaw);
    const strippedFriendly = haStrippedSubLabel(friendlyRaw, normalizedDeviceNames).toLowerCase();
    const auxLabels = [strippedOriginal, strippedFriendly].filter(Boolean);
    const mainByTranslationKey = HA_MAIN_SWITCH_TRANSLATION_KEYS.has(rawTranslationKey);
    const auxByTranslationKey = haContainsUnderscoreBoundedToken(
      normalizedTranslationKey,
      HA_EXCLUDED_SWITCH_TOKENS,
    );
    const auxByObjectId = haContainsUnderscoreBoundedToken(
      strippedObjectId,
      HA_EXCLUDED_SWITCH_TOKENS,
    );
    const auxByLabel = auxLabels.some(haLabelHasAuxiliaryMarker);
    const auxByMetadata = auxByTranslationKey || auxByLabel;
    if (!isOutlet && (auxByMetadata || (auxByObjectId && !mainByTranslationKey))) return;

    const onP = haXiaomiHomeOnPParts(objectId) ?? haXiaomiHomeOnPParts(normalizedTranslationKey);
    const allLabels = [originalLabel, strippedOriginal, friendlyLabel, strippedFriendly].filter(Boolean);
    const mainByObjectId =
      objectId === "switch" ||
      objectId === "outlet" ||
      objectId === "power" ||
      HA_MAIN_SWITCH_OBJECT_ID_SUFFIXES.some((suffix) => objectId.endsWith(suffix));
    const mainByLabel =
      auxLabels.some((label) => HA_MAIN_SWITCH_LABELS.has(label)) ||
      allLabels.some((label) => deviceNameLowers.has(label));
    const explicitMain = mainByTranslationKey || mainByObjectId || mainByLabel;
    const generic = haIsGenericOnOrStatusSuffix(objectId);
    let tier: number;
    if (isOutlet) tier = 0;
    else if (explicitMain && onP === null) tier = 1;
    else if (explicitMain) tier = 2;
    else if (onP) tier = onP.siid === 2 ? 3 : 4;
    else if (!haIsNumberedOnSuffix(objectId) && !generic) tier = 5;
    else if (generic) tier = 6;
    else tier = 7;
    ranked.push({
      entry: entity,
      tier,
      siid: onP?.siid ?? Number.MAX_SAFE_INTEGER,
      piid: onP?.piid ?? Number.MAX_SAFE_INTEGER,
      index,
    });
  });
  ranked.sort((lhs, rhs) => {
    if (lhs.tier !== rhs.tier) return lhs.tier - rhs.tier;
    if (lhs.siid !== rhs.siid) return lhs.siid - rhs.siid;
    if (lhs.piid !== rhs.piid) return lhs.piid - rhs.piid;
    return lhs.index - rhs.index;
  });
  return ranked.map((item) => item.entry);
}

function haChildLockSwitchEntity(
  entities: readonly Row[],
  states: ReadonlyMap<string, HAState>,
): Row | undefined {
  return entities.find((entity) => {
    const entityId = text(entity.entity_id);
    if (!entityId.startsWith("switch.") || !states.has(entityId)) return false;
    const objectId = haSwitchObjectId(entityId);
    if (haContainsUnderscoreBoundedToken(objectId, HA_CHILD_LOCK_SWITCH_TOKENS)) return true;
    const normalizedTranslationKey = haNormalizedTranslationKey(
      haNormalizedLower(entity.translation_key),
    );
    return haContainsUnderscoreBoundedToken(normalizedTranslationKey, HA_CHILD_LOCK_SWITCH_TOKENS);
  });
}

function buildKind(
  entities: Row[],
  states: Map<string, HAState>,
  model: string,
  deviceName: string,
  claimed: Set<string>,
  allowBinaryFallback = false,
  deviceMeta?: {
    readonly manufacturer?: string;
    readonly identifiers?: unknown;
    readonly rawNames?: readonly string[];
  },
): { kind: DeviceKind; online: boolean } | null {
  const find = (
    domain: string,
    predicate: (entity: Row) => boolean = () => true,
  ) => {
    const entity = entities.find(
      (entry) =>
        text(entry.entity_id).startsWith(`${domain}.`) && predicate(entry),
    );
    return entity ? states.get(text(entity.entity_id)) : undefined;
  };
  const findByTranslationOrSubstring = (
    domain: string,
    translationKeys: readonly string[],
    legacyContains: string,
  ) =>
    find(domain, (entry) => translationKeys.includes(text(entry.translation_key))) ??
    find(domain, (entry) => text(entry.entity_id).includes(legacyContains));

  const sensor = (metric: string) => {
    if (metric === "power") {
      return (
        find("sensor", (entry) => states.get(text(entry.entity_id))?.attributes.device_class === "power") ??
        find("sensor", (entry) => {
          const state = states.get(text(entry.entity_id));
          const dc = text(state?.attributes.device_class);
          if (dc === "energy" || dc === "power_factor" || dc === "apparent_power" || dc === "reactive_power") {
            return false;
          }
          const entityId = text(entry.entity_id);
          const tKey = text(entry.translation_key);
          if (
            entityId.includes("power_consumption") ||
            entityId.includes("power_factor") ||
            entityId.includes("apparent_power") ||
            entityId.includes("reactive_power") ||
            tKey.includes("power_consumption") ||
            tKey.includes("power_factor") ||
            tKey.includes("apparent_power") ||
            tKey.includes("reactive_power")
          ) {
            return false;
          }
          return entityId.includes("electric_power") || entityId.includes("power");
        })
      );
    }
    if (metric === "energy") {
      return (
        find("sensor", (entry) => states.get(text(entry.entity_id))?.attributes.device_class === "energy") ??
        find("sensor", (entry) => {
          const state = states.get(text(entry.entity_id));
          const dc = text(state?.attributes.device_class);
          if (dc === "power" || dc === "power_factor" || dc === "apparent_power" || dc === "reactive_power") {
            return false;
          }
          const entityId = text(entry.entity_id);
          return entityId.includes("power_consumption") || entityId.includes("energy");
        })
      );
    }
    return find("sensor", (entry) => {
      const state = states.get(text(entry.entity_id));
      const entityId = text(entry.entity_id);
      const tKey = text(entry.translation_key);
      if (metric === "air_quality") {
        return state?.attributes.device_class === "aqi" || state?.attributes.device_class === "air_quality" || tKey === "air_quality" || entityId.includes("air_quality");
      }
      if (state?.attributes.device_class === metric) return true;
      if (metric === "pm25") {
        return /pm2[._]?5|pm25/.test(tKey) || /pm2[._]?5|pm25/.test(entityId);
      }
      if (metric === "filter_life") {
        return tKey.includes("filter_life") || entityId.includes("filter_life");
      }
      if (metric === "temperature") {
        return (tKey.includes("temperature") || entityId.includes("temperature")) && !entityId.includes("color_temperature");
      }
      return tKey.includes(metric) || entityId.includes(metric);
    });
  };
  const claimSensor = (metric: string): HAState | undefined => {
    const found = sensor(metric);
    if (found) claimed.add(found.entityId);
    return found;
  };
  const reading = (metric: string, claim = false) =>
    number((claim ? claimSensor(metric) : sensor(metric))?.state);
  const sensorText = (metric: string, claim = false) => {
    const found = claim ? claimSensor(metric) : sensor(metric);
    return found && found.state !== "unknown" && found.state !== "unavailable" ? found.state : null;
  };
  const powerSwitch = find(
    "switch",
    (entry) =>
      !/motion|indicator|watermark|wdr|tracking|distortion/.test(
        text(entry.entity_id),
      ),
  );
  const primarySwitches = haRankedPrimarySwitches(entities, states, [
    deviceName,
    ...(deviceMeta?.rawNames ?? []),
  ]);
  const outletSwitch = primarySwitches.find(
    (entry) =>
      text(states.get(text(entry.entity_id))?.attributes.device_class).trim().toLowerCase() ===
      "outlet",
  );
  const hasTemperatureSensor = sensor("temperature") !== undefined;
  const hasHumiditySensor = sensor("humidity") !== undefined;
  let state: HAState | undefined;
  let kind: DeviceKind;
  if ((state = find("climate"))) {
    claimed.add(state.entityId);
    const a = state.attributes;
    const modes = strings(a.hvac_modes);
    const swingMode = typeof a.swing_mode === "string" ? a.swing_mode : undefined;
    const swingModes = strings(a.swing_modes);
    const rawTarget = number(a.temperature) ?? number(a.target_temp_low);
    const climateOnline = isHAStateAvailable(state);
    // ClimateEntityFeature.TARGET_TEMPERATURE = 1: range-only thermostats refuse a single target.
    const climateFeatures = haIntFeatures(a.supported_features);
    const takesSingleTarget = climateFeatures === null || (climateFeatures & 1) !== 0;
    kind = {
      kind: "climate",
      entityId: state.entityId,
      isOn: climateOnline && state.state !== "off",
      hvacMode: state.state,
      availableModes: modes.length > 0 ? modes : ["cool", "heat", "dry", "fan_only", "off"],
      targetTemperature: rawTarget ?? number(a.current_temperature) ?? 26,
      currentTemperature: number(a.current_temperature),
      minTemp: number(a.min_temp) ?? 16,
      maxTemp: number(a.max_temp) ?? 30,
      step: number(a.target_temp_step) ?? 1,
      fanMode: typeof a.fan_mode === "string" ? a.fan_mode : null,
      availableFanModes: strings(a.fan_modes),
      ...(swingMode !== undefined ? { swingMode } : {}),
      ...(swingModes.length > 0 ? { availableSwingModes: swingModes } : {}),
      ...(!climateOnline || rawTarget === null || !takesSingleTarget ? { temperatureWritable: false } : {}),
    };
  } else if (
    (state = find(
      "light",
      (entry) =>
        entry.entity_category !== "config" &&
        !text(entry.entity_id).endsWith("_indicator_light"),
    ))
  ) {
    claimed.add(state.entityId);
    const a = state.attributes,
      brightness = number(a.brightness),
      brightnessPct =
        brightness === null ? null : haRoundedInt((brightness / 255) * 100),
      kelvinBounds = normalizedKelvinBounds(
        haRoundedInt(a.min_color_temp_kelvin),
        haRoundedInt(a.max_color_temp_kelvin),
      );
    kind = {
      kind: "light",
      entityId: state.entityId,
      isOn: state.state === "on",
      brightnessPercent:
        brightnessPct === null
          ? null
          : Math.max(1, Math.min(100, brightnessPct)),
      colorTempKelvin: haRoundedInt(a.color_temp_kelvin),
      minKelvin: kelvinBounds.min,
      maxKelvin: kelvinBounds.max,
      currentEffect: typeof a.effect === "string" ? a.effect : null,
      availableEffects: strings(a.effect_list),
      ...haLightCapabilityFlags(a),
    };
  } else if ((state = find("fan"))) {
    claimed.add(state.entityId);
    const a = state.attributes;
    kind = {
      kind: "fan",
      entityId: state.entityId,
      isOn: state.state === "on",
      percentage: haRoundedInt(a.percentage),
      presetMode: typeof a.preset_mode === "string" ? a.preset_mode : null,
      availablePresetModes: strings(a.preset_modes),
      isOscillating: typeof a.oscillating === "boolean" ? a.oscillating : null,
      temperature: reading("temperature", true) ?? number(a.temperature),
      humidity: reading("humidity", true) ?? number(a.humidity),
      pm25Density: reading("pm25", true) ?? number(a.pm25),
      airQuality: sensorText("air_quality", true) ?? (typeof a.air_quality === "string" ? a.air_quality : null),
      filterLifePercent: reading("filter_life", true) ?? number(a.filter_life_remaining),
    };
  } else if (entities.some((e) => text(e.entity_id).startsWith("humidifier."))) {
    return buildHumidifierKind(entities, states, claimed);
  } else if (entities.some((e) => text(e.entity_id).startsWith("water_heater."))) {
    return buildWaterHeaterKind(entities, states, claimed);
  } else if ((state = find("vacuum"))) {
    claimed.add(state.entityId);
    const mode = find("select", (entry) =>
      text(entry.translation_key) === "mode" || text(entry.entity_id).includes("mode"),
    );
    if (mode) claimed.add(mode.entityId);
    kind = {
      kind: "vacuum",
      entityId: state.entityId,
      status: state.state,
      battery: reading("battery", true) ?? number(state.attributes.battery_level),
      modeEntityId: mode?.entityId ?? null,
      currentMode: mode && mode.state !== "unknown" && mode.state !== "unavailable" ? mode.state : null,
      availableModes: strings(mode?.attributes.options),
    };
  } else if (
    model.includes("fridge") ||
    entities.some(
      (e) => text(e.entity_id).includes("midjd6") || text(e.translation_key) === "temperature_p_3",
    )
  ) {
    const mode = findByTranslationOrSubstring("select", ["mode"], "mode");
    const fridgeTemp = findByTranslationOrSubstring("sensor", ["temperature_p_3"], "temperature_p_3");
    const freezerTemp = findByTranslationOrSubstring("sensor", ["temperature_p_4"], "temperature_p_4");
    const fridgeTarget = findByTranslationOrSubstring("number", ["target_temperature_p_3"], "target_temperature_p_3");
    const freezerTarget = findByTranslationOrSubstring("number", ["target_temperature_p_4"], "target_temperature_p_4");
    for (const item of [mode, fridgeTemp, freezerTemp, fridgeTarget, freezerTarget]) {
      if (item) claimed.add(item.entityId);
    }
    const fCur = number(fridgeTemp?.state);
    const zCur = number(freezerTemp?.state);
    const rawFridgeTarget = number(fridgeTarget?.state);
    const rawFreezerTarget = number(freezerTarget?.state);
    const fTgt = rawFridgeTarget ?? 4;
    const zTgt = rawFreezerTarget ?? -18;
    const online = Boolean((mode && mode.state !== "unavailable" && mode.state !== "unknown") || fCur !== null);
    const modeOpts = strings(mode?.attributes.options);
    return {
      kind: {
        kind: "fridge",
        modeEntityId: mode?.entityId ?? null,
        currentMode: mode && mode.state !== "unavailable" && mode.state !== "unknown" ? mode.state : "手动",
        availableModes: modeOpts.length > 0 ? modeOpts : ["手动", "智能", "速冷", "速冻", "假日"],
        fridgeCurrentTemp: fCur,
        fridgeTargetTemp: fTgt,
        fridgeTargetEntityId: fridgeTarget?.entityId ?? null,
        freezerCurrentTemp: zCur,
        freezerTargetTemp: zTgt,
        freezerTargetEntityId: freezerTarget?.entityId ?? null,
        ...(rawFridgeTarget === null ? { fridgeTargetPresent: false } : {}),
        ...(rawFreezerTarget === null ? { freezerTargetPresent: false } : {}),
      },
      online,
    };
  } else if (
    (state =
      find("camera") ??
      (model.includes("camera") || model.includes("cateye") || model.includes("doorbell")
        ? powerSwitch
        : undefined))
  ) {
    const camera = find("camera");
    const power = powerSwitch;
    const motion = find("switch", (entry) =>
      text(entry.entity_id).includes("motion"),
    );
    const night = find("select", (entry) =>
      /night|ir_mode/.test(text(entry.entity_id)),
    );
    for (const item of [camera, power, motion, night]) {
      if (item) claimed.add(item.entityId);
    }
    const powerId = power?.entityId ?? state.entityId;
    const streamEntityId = camera?.entityId ?? null;
    const snapshotPath =
      typeof camera?.attributes.entity_picture === "string"
        ? camera.attributes.entity_picture
        : typeof camera?.attributes.access_token === "string" && camera.entityId
          ? `/api/camera_proxy/${camera.entityId}?token=${camera.attributes.access_token}`
          : null;
    // CameraEntityFeature.ON_OFF = 1: a stream-only camera entity cannot be put to sleep.
    const cameraFeatures = power ? null : haIntFeatures(state.attributes.supported_features);
    kind = {
      kind: "camera",
      entityId: night ? `${powerId}|${night.entityId}` : powerId,
      isOn: power ? power.state === "on" : state.state !== "off",
      nightShot: night && night.state !== "unknown" && night.state !== "unavailable" ? night.state : null,
      availableNightShots: strings(night?.attributes.options),
      motionDetectionEntityId: motion?.entityId ?? null,
      isMotionDetectionOn: motion ? motion.state === "on" : null,
      streamEntityId,
      snapshotPath,
      supportsLiveView: Boolean(streamEntityId?.trim() || snapshotPath?.trim()),
      ...(cameraFeatures !== null && (cameraFeatures & 1) === 0 ? { powerWritable: false } : {}),
    };
  } else if (
    (state = find(
      "cover",
      (entry) => entry.entity_category !== "config" && entry.entity_category !== "diagnostic",
    ))
  ) {
    return buildCoverKind(state, entities, deviceName, reading("battery", true), claimed);
  } else if (
    entities.some(
      (entry) =>
        text(entry.entity_id).startsWith("valve.") &&
        entry.entity_category !== "config" &&
        entry.entity_category !== "diagnostic",
    )
  ) {
    return buildValveKind(entities, states, claimed);
  } else if (
    // Companion switch.* entities must not hide the real lock state.
    isLockModel(model) ||
    entities.some((entry) => text(entry.entity_id).startsWith("lock."))
  ) {
    const lockState = find("lock");
    if (lockState) claimed.add(lockState.entityId);
    const battery = claimSensor("battery");
    const batteryFresh = isHAStateAvailable(battery);
    const lockFresh = isHAStateAvailable(lockState);
    return {
      kind: {
        kind: "sensor",
        temperature: null,
        humidity: null,
        battery: number(battery?.state),
        statusText: haLockStatusText(lockFresh ? lockState : undefined),
        alertKind: "lock",
      },
      online: lockFresh || batteryFresh,
    };
  } else if (
    !entities.some((entry) => text(entry.entity_id).startsWith("media_player.")) &&
    primarySwitches.length > 0 &&
    (model.includes("plug") ||
      entities.some((entry) => text(entry.entity_id).startsWith("switch.cuco")) ||
      outletSwitch !== undefined ||
      (!hasTemperatureSensor && !hasHumiditySensor))
  ) {
    const switchEntry = primarySwitches[0];
    const switchState = switchEntry ? states.get(text(switchEntry.entity_id)) : undefined;
    if (!switchState) return null;
    state = switchState;
    claimed.add(state.entityId);
    const lockEntry = haChildLockSwitchEntity(entities, states);
    const lockState = lockEntry ? states.get(text(lockEntry.entity_id)) : undefined;
    if (lockEntry) claimed.add(text(lockEntry.entity_id));
    kind = {
      kind: "plug",
      switchEntityId: state.entityId,
      isOn: state.state === "on",
      powerWatts: haPowerWatts(claimSensor("power")),
      energyKwh: haEnergyKwh(claimSensor("energy")),
      childLockEntityId: lockEntry ? text(lockEntry.entity_id) : null,
      isChildLocked: lockState?.state === "on",
    };
  } else if (entities.some((entry) => text(entry.entity_id).startsWith("media_player."))) {
    return buildMediaPlayerKind(entities, states, claimed, model, { ...deviceMeta, name: deviceName });
  } else if (
    entities.length === 1 &&
    (state = find(
      "input_boolean",
      (entry) => entry.entity_category !== "config" && entry.entity_category !== "diagnostic",
    ))
  ) {
    claimed.add(state.entityId);
    kind = {
      kind: "plug",
      switchEntityId: state.entityId,
      isOn: state.state === "on",
      powerWatts: null,
      energyKwh: null,
      childLockEntityId: null,
      isChildLocked: false,
    };
  } else {
    const temperature = sensor("temperature"),
      humidity = sensor("humidity");
    state =
      [temperature, humidity].find((entry) => isHAStateAvailable(entry)) ??
      temperature ??
      humidity;
    if (state) {
      if (temperature) claimed.add(temperature.entityId);
      if (humidity) claimed.add(humidity.entityId);
      // macOS `applyingSafetyObservations` keeps a leak/smoke/contact watch on the same card as the
      // thermometer instead of dropping it, so the alert text rides along and the entities are
      // claimed out of 更多设置 (a read-only alarm row there would be noise).
      const safetyStatus = claimSafetyBinarySensors(entities, states, claimed);
      const alertKind = resolveHASafetyAlertKind(entities, states, false);
      const safetyObservations = resolveHASafetyObservations(entities, states, false);
      kind = {
        kind: "sensor",
        temperature: number(temperature?.state),
        humidity: number(humidity?.state),
        battery: reading("battery", true),
        ...(safetyStatus !== null ? { statusText: safetyStatus } : {}),
        ...(alertKind ? { alertKind } : {}),
        ...(safetyObservations.length > 0 ? { safetyObservations } : {}),
      };
    } else {
      const batState = sensor("battery");
      const binaryBuilt = buildBinarySensorKind(
        entities,
        states,
        claimed,
        number(batState?.state),
        batState?.entityId ?? null,
        allowBinaryFallback,
      );
      if (binaryBuilt) {
        const alertKind = resolveHASafetyAlertKind(entities, states, allowBinaryFallback);
        const safetyObservations = resolveHASafetyObservations(entities, states, allowBinaryFallback);
        return binaryBuilt.kind.kind === "sensor" && (alertKind || safetyObservations.length > 0)
          ? {
              ...binaryBuilt,
              kind: {
                ...binaryBuilt.kind,
                ...(alertKind ? { alertKind } : {}),
                ...(safetyObservations.length > 0 ? { safetyObservations } : {}),
              },
            }
          : binaryBuilt;
      }

      const primaryButtons = entities.filter((entry) => {
        const entityId = text(entry.entity_id);
        if (!entityId.startsWith("button.") || entry.entity_category != null) return false;
        const devClass = states.get(entityId)?.attributes.device_class;
        if (devClass === "restart" || devClass === "update" || devClass === "identify") return false;
        const objectId = entityId.slice("button.".length);
        return !/(?:^|_)(?:reboot|restart|reset|identify|calibrate)(?:_|$)/.test(objectId);
      });
      const buttonEntity =
        primaryButtons.find((entry) => text(entry.entity_id).includes("wake_on_lan")) ??
        primaryButtons[0];
      const buttonState = buttonEntity ? states.get(text(buttonEntity.entity_id)) : undefined;
      if (!buttonState) return null;
      claimed.add(buttonState.entityId);
      return {
        kind: {
          kind: "plug",
          switchEntityId: buttonState.entityId,
          isOn: false,
          powerWatts: null,
          energyKwh: null,
          childLockEntityId: null,
          isChildLocked: false,
        },
        online: buttonState.state !== "unavailable",
      };
    }
  }
  return {
    kind,
    online: isHAStateAvailable(state),
  };
}

interface PendingHACard {
  readonly card: SmartDevice;
  readonly entities: readonly Row[];
  readonly claimed: ReadonlySet<string>;
}

const HA_ROOM_IDS: Readonly<Record<string, string>> = {
  客厅: "ke_ting",
  书房: "shu_fang",
  卧室: "wo_shi",
  主卧: "zhu_wo",
  次卧: "ci_wo",
  小卧室: "xiao_wo_shi",
  厨房: "chu_fang",
  阳台: "yang_tai",
};

function haNonEmpty(value: unknown, fallback = ""): string {
  return typeof value === "string" && value.trim().length > 0 ? value.trim() : fallback;
}

function isSkippedHADevice(device: Row): boolean {
  const model = text(device.model);
  return (
    device.disabled_by != null ||
    model === "hyperDLNA" ||
    model.startsWith("Apple TV") ||
    model.startsWith("lumi.gateway")
  );
}

function resolveHARoom(
  areaId: string,
  areaNameById: ReadonlyMap<string, string>,
): { roomId: string; roomName: string } {
  const rawRoomName = (areaNameById.get(areaId) ?? t("全屋")).trim();
  const roomName =
    !rawRoomName || rawRoomName === "默认房间" || rawRoomName === "預設房間"
      ? t("全屋")
      : rawRoomName;
  return {
    roomId: areaId || HA_ROOM_IDS[roomName] || "other",
    roomName,
  };
}

function synthesizeHAOwnerCards(
  id: string,
  rawName: string,
  areaId: string,
  model: string,
  entities: Row[],
  states: Map<string, HAState>,
  areaNameById: ReadonlyMap<string, string>,
  allowBinaryFallback = false,
  deviceMeta?: {
    readonly manufacturer?: string;
    readonly identifiers?: unknown;
    readonly rawNames?: readonly string[];
  },
): PendingHACard[] {
  const out: PendingHACard[] = [];
  const { roomId, roomName } = resolveHARoom(areaId, areaNameById);
  const cleanName = cleanHADeviceName(rawName, roomName);
  const mergedMeta = {
    ...deviceMeta,
    rawNames: [rawName, cleanName, ...(deviceMeta?.rawNames ?? [])],
  };
  const pushSingle = (cardId: string, cardName: string, cardEntities: Row[]) => {
    const claimed = new Set<string>();
    const built = buildKind(
      cardEntities,
      states,
      model,
      cardName,
      claimed,
      allowBinaryFallback,
      mergedMeta,
    );
    if (!built) return;
    out.push({
      card: {
        id: cardId,
        name: cardName,
        roomId,
        roomName,
        model,
        isOnline: built.online,
        kind: built.kind,
      },
      entities: cardEntities,
      claimed,
    });
  };
  const activeCovers = entities.filter((entity) => {
    const eid = text(entity.entity_id);
    return (
      eid.startsWith("cover.") &&
      entity.entity_category !== "config" &&
      entity.entity_category !== "diagnostic" &&
      states.has(eid)
    );
  });
  if (activeCovers.length > 1) {
    const probeClaimed = new Set<string>();
    const probe = buildKind(
      entities,
      states,
      model,
      cleanName,
      probeClaimed,
      allowBinaryFallback,
      deviceMeta,
    );
    if (probe?.kind.kind === "cover") {
      const nonCoverEntities = entities.filter((e) => !text(e.entity_id).startsWith("cover."));
      for (const coverEnt of activeCovers) {
        const coverId = text(coverEnt.entity_id);
        const trackId = `${id}#${coverId}`;
        const coverState = states.get(coverId);
        const rawTrackName = haNonEmpty(
          coverEnt.name,
          haNonEmpty(
            coverState?.attributes.friendly_name,
            haNonEmpty(coverEnt.original_name, rawName),
          ),
        );
        const trackName = cleanHADeviceName(rawTrackName, roomName);
        const trackAux = auxiliaryEntitiesForCover(
          coverEnt,
          activeCovers,
          nonCoverEntities,
          states,
        );
        pushSingle(trackId, trackName, [coverEnt, ...trackAux]);
      }
      return out;
    }
  }
  pushSingle(id, cleanName, entities);
  return out;
}

function buildHARooms(devices: readonly SmartDevice[]): Array<{ id: string; name: string; deviceCount: number }> {
  const byId = new Map<string, { id: string; name: string; deviceCount: number }>();
  for (const device of devices) {
    const existing = byId.get(device.roomId);
    if (existing) {
      existing.deviceCount += 1;
    } else {
      byId.set(device.roomId, { id: device.roomId, name: device.roomName, deviceCount: 1 });
    }
  }
  return [...byId.values()];
}

function buildHAEnvironmentReadings(devices: readonly SmartDevice[]) {
  return [...devices]
    .sort((a, b) => environmentReadingPriority(a.kind) - environmentReadingPriority(b.kind))
    .flatMap((device) => {
      const reading = deviceEnvironmentReading(device);
      return reading ? [reading] : [];
    });
}

export class HomeAssistantSynthesizer {
  static synthesize(raw: unknown): SynthesizedHome {
    const snapshot = decode(raw);
    const states = new Map<string, HAState>();
    for (const state of snapshot.states) states.set(state.entityId, state);

    const areaNameById = new Map<string, string>();
    for (const area of snapshot.areas) {
      const aid = text(area.area_id);
      if (aid && !areaNameById.has(aid)) areaNameById.set(aid, text(area.name, t("全屋")));
    }

    const registered = new Set<string>();
    const disabledDeviceIds = new Set<string>();
    for (const device of snapshot.devices) {
      const id = text(device.id);
      if (!id) continue;
      registered.add(id);
      if (device.disabled_by != null) disabledDeviceIds.add(id);
    }

    // CODING_STANDARDS.md §1: Record EVERY entity registry `entity_id` into `seenEntityIds`
    // (and `seenSceneEntityIds`) BEFORE skipping `disabled_by != null || hidden_by != null`
    // so disabled/hidden entities NEVER leak back through the `states` fallback pass.
    const seenEntityIds = new Set<string>();
    const seenSceneEntityIds = new Set<string>();
    const groups = new Map<string, Row[]>();
    const standaloneEntities: Row[] = [];
    const registryScenes: Array<{ id: string; entityId: string; name: string }> = [];

    for (const entity of snapshot.entities) {
      const entityId = text(entity.entity_id);
      if (!entityId) continue;
      seenEntityIds.add(entityId);
      const isSceneOrScript = /^(scene|script)\./.test(entityId);
      if (isSceneOrScript) {
        seenSceneEntityIds.add(entityId);
      }
      if (entity.disabled_by != null || entity.hidden_by != null) continue;
      const devId = text(entity.device_id);
      if (devId && disabledDeviceIds.has(devId)) continue;

      if (isSceneOrScript) {
        const sceneState = states.get(entityId);
        if (sceneState && isHAStateAvailable(sceneState)) {
          registryScenes.push({
            id: entityId,
            entityId,
            name: haNonEmpty(
              entity.name,
              haNonEmpty(entity.original_name, haNonEmpty(sceneState.attributes.friendly_name, entityId)),
            ),
          });
        }
        continue;
      }

      if (devId && registered.has(devId)) {
        const list = groups.get(devId);
        if (list) list.push(entity);
        else groups.set(devId, [entity]);
      } else {
        standaloneEntities.push(entity);
      }
    }

    // Cards are collected first and split afterwards: only the selection's own verdict can tell a
    // drawn card from one a closed type keeps for its alerts, and the expensive half of a card
    // (its 更多设置 facets) is built only for the two kept groups.
    const pending: PendingHACard[] = [];

    for (const device of snapshot.devices) {
      if (isSkippedHADevice(device)) continue;
      const id = text(device.id);
      const entities = groups.get(id) ?? [];
      const model = text(device.model);
      const cards = synthesizeHAOwnerCards(
        id,
        haNonEmpty(device.name_by_user, haNonEmpty(device.name, t("智能设备"))),
        text(
          device.area_id,
          text(entities.find((entity) => entity.area_id)?.area_id),
        ),
        model,
        entities,
        states,
        areaNameById,
        false,
        {
          manufacturer: text(device.manufacturer),
          identifiers: device.identifiers,
          rawNames: [text(device.name_by_user), text(device.name)].filter(Boolean),
        },
      );
      for (const item of cards) pending.push(item);
    }

    for (const entity of standaloneEntities) {
      const entityId = text(entity.entity_id);
      const state = states.get(entityId);
      if (!state) continue;
      const cards = synthesizeHAOwnerCards(
        entityId,
        haNonEmpty(
          entity.name,
          haNonEmpty(entity.original_name, haNonEmpty(state.attributes.friendly_name, entityId)),
        ),
        text(entity.area_id),
        "",
        [entity],
        states,
        areaNameById,
        true,
      );
      for (const item of cards) pending.push(item);
    }

    for (const state of snapshot.states) {
      if (seenEntityIds.has(state.entityId)) continue;
      const cards = synthesizeHAOwnerCards(
        state.entityId,
        haNonEmpty(state.attributes.friendly_name, state.entityId),
        "",
        "",
        [{ entity_id: state.entityId }],
        states,
        areaNameById,
        true,
      );
      for (const item of cards) pending.push(item);
    }

    const devices: SmartDevice[] = [];
    const deviceFacets: Record<string, FacetControl[]> = {};
    for (const item of pending) {
      const facets = buildHAFacets(item.entities, states, item.claimed, item.card);
      devices.push(item.card);
      if (facets.length > 0) deviceFacets[item.card.id] = facets;
    }

    const fallbackScenes: Array<{ id: string; entityId: string; name: string }> = [];
    for (const state of snapshot.states) {
      if (
        /^(scene|script)\./.test(state.entityId) &&
        !seenSceneEntityIds.has(state.entityId) &&
        isHAStateAvailable(state)
      ) {
        fallbackScenes.push({
          id: state.entityId,
          entityId: state.entityId,
          name: haNonEmpty(state.attributes.friendly_name, state.entityId),
        });
      }
    }

    const scenes = [...registryScenes, ...fallbackScenes];
    return {
      devices,
      rooms: buildHARooms(devices),
      scenes,
      environmentReadings: buildHAEnvironmentReadings(devices),
      ...(Object.keys(deviceFacets).length > 0 ? { deviceFacets } : {}),
    };
  }
}

function finiteCmdNumber(value: number): number {
  if (typeof value !== "number" || !Number.isFinite(value)) {
    throw new Error("Non-finite Home Assistant command value");
  }
  return Object.is(value, -0) ? 0 : value;
}

export function haServiceCall(command: DeviceCommand): HaServiceCall {
  const [powerEntityId = "", selectEntityId] = command.entityId.split("|");
  const rawTarget =
    command.kind === "setSelectOption" && selectEntityId
      ? selectEntityId
      : powerEntityId;
  const hashIdx = rawTarget.indexOf("#");
  const suffix = hashIdx >= 0 ? rawTarget.slice(hashIdx + 1) : "";
  const entity_id = hashIdx >= 0 ? rawTarget.slice(0, hashIdx) : rawTarget;
  const domain = entity_id.split(".")[0] ?? "";
  if (domain === "lock") {
    throw new Error("Home Assistant lock entities are read-only");
  }
  const call = (service: string, data: Row = {}): HaServiceCall => ({
    domain,
    service,
    entity_id,
    data,
  });
  switch (command.kind) {
    case "setLightPower":
    case "setFanPower":
    case "setSwitch":
      if (domain === "button") return call("press");
      if (domain === "valve") return call(command.isOn ? "open_valve" : "close_valve");
      if (domain === "media_player" && suffix === "mute") {
        return call("volume_mute", { is_volume_muted: command.isOn });
      }
      return call(command.isOn ? "turn_on" : "turn_off");
    case "setLightBrightness":
      return call("turn_on", { brightness_pct: finiteCmdNumber(command.percent) });
    case "setLightColorTemp":
      return call("turn_on", { color_temp_kelvin: finiteCmdNumber(command.kelvin) });
    case "setLightEffect":
      return call("turn_on", { effect: command.effect });
    case "setClimatePower":
      return call("set_hvac_mode", {
        hvac_mode: command.isOn ? command.resumeMode : "off",
      });
    case "setClimateMode":
      return call("set_hvac_mode", { hvac_mode: command.hvacMode });
    case "setClimateTemperature":
      return call("set_temperature", { temperature: finiteCmdNumber(command.temperature) });
    case "setClimateFanMode":
      return call("set_fan_mode", { fan_mode: command.fanMode });
    case "setFanPercentage":
      return call("set_percentage", { percentage: finiteCmdNumber(command.percent) });
    case "setFanPresetMode":
      if (domain === "humidifier") return call("set_mode", { mode: command.presetMode });
      return call("set_preset_mode", { preset_mode: command.presetMode });
    case "setFanOscillating":
      return call("oscillate", { oscillating: command.oscillating });
    case "setSelectOption": {
      if (domain === "climate") {
        return call("set_swing_mode", { swing_mode: command.option });
      }
      if (domain === "humidifier") {
        return call("set_mode", { mode: command.option });
      }
      if (domain === "water_heater") {
        return call("set_operation_mode", { operation_mode: command.option });
      }
      if (domain === "media_player") {
        return call("select_source", { source: command.option });
      }
      if (domain === "cover") {
        const lower = command.option.trim().toLowerCase();
        if (lower === "open" || lower === "up" || lower === "raise" || lower === "打开") {
          return call("open_cover");
        }
        if (lower === "close" || lower === "down" || lower === "lower" || lower === "关闭") {
          return call("close_cover");
        }
        if (lower === "pause" || lower === "stop" || lower === "暂停") {
          return call("stop_cover");
        }
        throw new Error(`Unsupported cover motor option: ${command.option}`);
      }
      if (domain === "valve") {
        const lower = command.option.trim().toLowerCase();
        if (lower === "open" || lower === "打开") return call("open_valve");
        if (lower === "close" || lower === "关闭") return call("close_valve");
        if (lower === "pause" || lower === "stop" || lower === "暂停" || lower === "停止") {
          return call("stop_valve");
        }
        throw new Error(`Unsupported valve option: ${command.option}`);
      }
      return call("select_option", { option: command.option });
    }
    case "setNumberValue": {
      const val = finiteCmdNumber(command.value);
      if (domain === "cover") {
        return call("set_cover_position", {
          position: Math.max(0, Math.min(100, Math.round(val))),
        });
      }
      if (domain === "valve") {
        return call("set_valve_position", {
          position: Math.max(0, Math.min(100, Math.round(val))),
        });
      }
      if (domain === "humidifier") {
        return call("set_humidity", {
          humidity: Math.max(0, Math.min(100, Math.round(val))),
        });
      }
      if (domain === "water_heater") {
        return call("set_temperature", { temperature: val });
      }
      if (domain === "media_player") {
        const level = val > 1 ? val / 100 : val;
        return call("volume_set", { volume_level: Math.max(0, Math.min(1, level)) });
      }
      return call("set_value", { value: val });
    }
    case "vacuumAction":
      return call(
        command.action === "returnToBase" ? "return_to_base" : command.action,
      );
    case "mediaSetVolume": {
      const level = finiteCmdNumber(command.level);
      return call("volume_set", { volume_level: Math.max(0, Math.min(1, level)) });
    }
    case "mediaSelectSource":
      return call("select_source", { source: command.source });
    case "setHumidity": {
      const pct = finiteCmdNumber(command.percent);
      return call("set_humidity", { humidity: Math.max(0, Math.min(100, Math.round(pct))) });
    }
    case "pressButton":
      if (domain === "valve") return call("stop_valve");
      if (domain === "media_player") return call("media_play_pause");
      return call("press");
    case "setMiotProperty":
      if (!command.entityId.startsWith("miot:")) {
        return haServiceCall(mapHAFacetCommand(command));
      }
      // A generic MIoT property write has no Home Assistant entity behind it.
      throw new Error("setMiotProperty is a Xiaomi-only command");
    case "activateScene":
      if (domain === "button") return call("press");
      return call("turn_on");
    case "mediaPlayPause":
      return call("media_play_pause");
    case "mediaNextTrack":
      return call("media_next_track");
    case "mediaPreviousTrack":
      return call("media_previous_track");
    case "mediaSeek": {
      const pos = finiteCmdNumber(command.positionSec);
      return call("media_seek", { seek_position: Math.max(0, pos) });
    }
    case "remoteSendKey": {
      if (domain !== "remote" || !isTvRemoteKey(command.key)) {
        throw new Error("Remote keys go to a Home Assistant remote entity");
      }
      const profile = command.profile ?? inferHaRemoteProfile({ entityId: entity_id });
      return call("send_command", { command: haRemoteCommand(command.key, profile) });
    }
  }
}

export interface HADoorbellRing {
  readonly deviceId: string;
  readonly entityId: string;
  readonly firedAt: string;
}

export class HAHomeSnapshotReadError extends Error {
  constructor(public readonly reason: "rejected" | "invalidResponse") {
    super(
      reason === "rejected"
        ? "Home Assistant refused to read devices or registries"
        : "Home Assistant returned invalid device or registry data",
    );
    this.name = "HAHomeSnapshotReadError";
  }
}

function isOptionalStringField(value: unknown): boolean {
  return value === undefined || value === null || typeof value === "string";
}

function isPlainObject(value: unknown): value is Row {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function doorbellTimestamp(state: HAState): string | null {
  if (
    !state.entityId.startsWith("event.") ||
    state.attributes.device_class !== "doorbell" ||
    state.state === "" ||
    state.state === "unknown" ||
    state.state === "unavailable"
  ) {
    return null;
  }
  return state.state;
}

interface CachedHAOwnerSpan {
  readonly start: number;
  readonly count: number;
  readonly cardIds: readonly string[];
}

export class HAHomeSnapshot {
  private areas: Row[] = [];
  private devices: Row[] = [];
  private entities: Row[] = [];
  private states = new Map<string, HAState>();
  private readonly pendingInitialResults = new Set<number>([1, 2, 3, 4]);
  private rings: HADoorbellRing[] = [];
  private readonly doorbellTimestamps = new Map<string, string>();

  // Cached O(1) registry indexes (rebuilt only when areas/devices/entities change).
  private registryDirty = true;
  private areaNameById = new Map<string, string>();
  private deviceById = new Map<string, Row>();
  private entityById = new Map<string, Row>();
  private haDeviceByEntity = new Map<string, string>();
  private activeEntitiesByDeviceId = new Map<string, Row[]>();
  private standaloneEntities: Row[] = [];
  private standaloneEntityById = new Map<string, Row>();
  private sceneRegistryEntities: Row[] = [];
  private seenEntityIds = new Set<string>();
  private seenSceneEntityIds = new Set<string>();

  // Cached synthesis result for O(1) incremental single-device updates.
  private cachedHome: SynthesizedHome | null = null;
  private cachedDevices: SmartDevice[] = [];
  private cachedFacets: Record<string, FacetControl[]> = {};
  private ownerSpanByKey = new Map<string, CachedHAOwnerSpan>();
  private cardIdsByHaDevice = new Map<string, string[]>();
  private cardIdsByEntity = new Map<string, string[]>();
  private cachedDefaultRoomLabel = "";

  get isSeeded(): boolean {
    return this.pendingInitialResults.size === 0;
  }

  private invalidateSynthesisCache(): void {
    this.cachedHome = null;
    this.cachedDevices = [];
    this.cachedFacets = {};
    this.ownerSpanByKey.clear();
    this.cardIdsByHaDevice.clear();
    this.cardIdsByEntity.clear();
  }

  private ensureRegistryIndex(): void {
    if (!this.registryDirty) return;
    this.registryDirty = false;
    this.areaNameById.clear();
    this.deviceById.clear();
    this.entityById.clear();
    this.haDeviceByEntity.clear();
    this.activeEntitiesByDeviceId.clear();
    this.standaloneEntities = [];
    this.standaloneEntityById.clear();
    this.sceneRegistryEntities = [];
    this.seenEntityIds.clear();
    this.seenSceneEntityIds.clear();

    const defaultRoom = t("全屋");
    for (const area of this.areas) {
      const aid = text(area.area_id);
      if (aid && !this.areaNameById.has(aid)) {
        this.areaNameById.set(aid, text(area.name, defaultRoom));
      }
    }
    const disabledDeviceIds = new Set<string>();
    for (const device of this.devices) {
      const id = text(device.id);
      if (!id) continue;
      this.deviceById.set(id, device);
      if (device.disabled_by != null) disabledDeviceIds.add(id);
    }
    for (const entity of this.entities) {
      const entityId = text(entity.entity_id);
      if (!entityId) continue;
      this.entityById.set(entityId, entity);
      this.seenEntityIds.add(entityId);
      const isSceneOrScript = /^(scene|script)\./.test(entityId);
      if (isSceneOrScript) this.seenSceneEntityIds.add(entityId);
      const devId = text(entity.device_id);
      if (devId) this.haDeviceByEntity.set(entityId, devId);
      if (entity.disabled_by != null || entity.hidden_by != null) continue;
      if (devId && disabledDeviceIds.has(devId)) continue;
      if (isSceneOrScript) {
        this.sceneRegistryEntities.push(entity);
        continue;
      }
      if (devId && this.deviceById.has(devId)) {
        const list = this.activeEntitiesByDeviceId.get(devId);
        if (list) list.push(entity);
        else this.activeEntitiesByDeviceId.set(devId, [entity]);
      } else {
        this.standaloneEntities.push(entity);
        this.standaloneEntityById.set(entityId, entity);
      }
    }
  }

  private indexCardLookup(card: SmartDevice, facets: readonly FacetControl[] | undefined): void {
    const addEntityRef = (eid: string) => {
      const list = this.cardIdsByEntity.get(eid);
      if (list) {
        if (!list.includes(card.id)) list.push(card.id);
      } else {
        this.cardIdsByEntity.set(eid, [card.id]);
      }
    };
    addEntityRef(card.id);
    const kindEntityId =
      "entityId" in card.kind && typeof card.kind.entityId === "string"
        ? card.kind.entityId
        : "switchEntityId" in card.kind && typeof card.kind.switchEntityId === "string"
          ? card.kind.switchEntityId
          : null;
    if (kindEntityId) addEntityRef(kindEntityId);
    if (facets) {
      for (const f of facets) {
        if (f.target && "entityId" in f.target && typeof f.target.entityId === "string") {
          addEntityRef(f.target.entityId);
        }
      }
    }
  }

  private synthesizeOwnerByKey(ownerKey: string): PendingHACard[] {
    if (ownerKey.startsWith("dev:")) {
      const devId = ownerKey.slice(4);
      const device = this.deviceById.get(devId);
      if (!device || isSkippedHADevice(device)) return [];
      const entities = this.activeEntitiesByDeviceId.get(devId) ?? [];
      return synthesizeHAOwnerCards(
        devId,
        haNonEmpty(device.name_by_user, haNonEmpty(device.name, t("智能设备"))),
        text(device.area_id, text(entities.find((entity) => entity.area_id)?.area_id)),
        text(device.model),
        entities,
        this.states,
        this.areaNameById,
        false,
        {
          manufacturer: text(device.manufacturer),
          identifiers: device.identifiers,
          rawNames: [text(device.name_by_user), text(device.name)].filter(Boolean),
        },
      );
    }
    if (ownerKey.startsWith("ent:")) {
      const entityId = ownerKey.slice(4);
      const entity = this.standaloneEntityById.get(entityId);
      const state = this.states.get(entityId);
      if (!entity || !state) return [];
      return synthesizeHAOwnerCards(
        entityId,
        haNonEmpty(
          entity.name,
          haNonEmpty(entity.original_name, haNonEmpty(state.attributes.friendly_name, entityId)),
        ),
        text(entity.area_id),
        "",
        [entity],
        this.states,
        this.areaNameById,
        true,
      );
    }
    const entityId = ownerKey.slice(4);
    const state = this.states.get(entityId);
    if (!state || this.seenEntityIds.has(entityId)) return [];
    return synthesizeHAOwnerCards(
      entityId,
      haNonEmpty(state.attributes.friendly_name, entityId),
      "",
      "",
      [{ entity_id: entityId }],
      this.states,
      this.areaNameById,
      true,
    );
  }

  private rebuildSynthesizedCache(): SynthesizedHome {
    this.ensureRegistryIndex();
    this.cachedDefaultRoomLabel = t("全屋");
    this.ownerSpanByKey.clear();
    this.cardIdsByHaDevice.clear();
    this.cardIdsByEntity.clear();

    const devices: SmartDevice[] = [];
    const deviceFacets: Record<string, FacetControl[]> = {};

    const appendOwner = (ownerKey: string, items: PendingHACard[], haDeviceId?: string) => {
      const start = devices.length;
      const cardIds: string[] = [];
      for (const item of items) {
        const facets = buildHAFacets(item.entities, this.states, item.claimed, item.card);
        devices.push(item.card);
        cardIds.push(item.card.id);
        if (facets.length > 0) deviceFacets[item.card.id] = facets;
        this.indexCardLookup(item.card, facets.length > 0 ? facets : undefined);
      }
      this.ownerSpanByKey.set(ownerKey, { start, count: cardIds.length, cardIds });
      if (haDeviceId && cardIds.length > 0) {
        this.cardIdsByHaDevice.set(haDeviceId, cardIds);
      }
    };

    for (const device of this.devices) {
      if (isSkippedHADevice(device)) continue;
      const id = text(device.id);
      const ownerKey = `dev:${id}`;
      appendOwner(ownerKey, this.synthesizeOwnerByKey(ownerKey), id);
    }
    for (const entity of this.standaloneEntities) {
      const entityId = text(entity.entity_id);
      const ownerKey = `ent:${entityId}`;
      appendOwner(ownerKey, this.synthesizeOwnerByKey(ownerKey));
    }
    for (const state of this.states.values()) {
      if (this.seenEntityIds.has(state.entityId)) continue;
      const ownerKey = `raw:${state.entityId}`;
      appendOwner(ownerKey, this.synthesizeOwnerByKey(ownerKey));
    }

    const scenes: Array<{ id: string; entityId: string; name: string }> = [];
    for (const entity of this.sceneRegistryEntities) {
      const entityId = text(entity.entity_id);
      const sceneState = this.states.get(entityId);
      if (sceneState && isHAStateAvailable(sceneState)) {
        scenes.push({
          id: entityId,
          entityId,
          name: haNonEmpty(
            entity.name,
            haNonEmpty(entity.original_name, haNonEmpty(sceneState.attributes.friendly_name, entityId)),
          ),
        });
      }
    }
    for (const state of this.states.values()) {
      if (
        /^(scene|script)\./.test(state.entityId) &&
        !this.seenSceneEntityIds.has(state.entityId) &&
        isHAStateAvailable(state)
      ) {
        scenes.push({
          id: state.entityId,
          entityId: state.entityId,
          name: haNonEmpty(state.attributes.friendly_name, state.entityId),
        });
      }
    }

    this.cachedDevices = devices;
    this.cachedFacets = deviceFacets;
    this.cachedHome = {
      devices: devices.slice(),
      rooms: buildHARooms(devices),
      scenes,
      environmentReadings: buildHAEnvironmentReadings(devices),
      ...(Object.keys(deviceFacets).length > 0 ? { deviceFacets: { ...deviceFacets } } : {}),
    };
    return this.cachedHome;
  }

  private applyIncrementalSynthesis(touchedEntityIds: readonly string[]): SynthesizedHome {
    this.ensureRegistryIndex();
    if (!this.cachedHome || this.cachedDefaultRoomLabel !== t("全屋")) {
      return this.rebuildSynthesizedCache();
    }
    const touchedOwners = new Set<string>();
    for (const entityId of touchedEntityIds) {
      if (/^(scene|script)\./.test(entityId)) {
        return this.rebuildSynthesizedCache();
      }
      const ent = this.entityById.get(entityId);
      if (ent) {
        if (ent.disabled_by != null || ent.hidden_by != null) continue;
        const devId = text(ent.device_id);
        if (devId && this.deviceById.has(devId)) {
          const dev = this.deviceById.get(devId)!;
          if (isSkippedHADevice(dev)) continue;
          touchedOwners.add(`dev:${devId}`);
        } else {
          touchedOwners.add(`ent:${entityId}`);
        }
      } else {
        touchedOwners.add(`raw:${entityId}`);
      }
    }
    if (touchedOwners.size === 0) {
      return this.cachedHome;
    }

    const nextDevices = this.cachedDevices.slice();
    let nextFacets: Record<string, FacetControl[]> | null = null;
    let envDirty = false;
    let lookupDirty = false;

    for (const ownerKey of touchedOwners) {
      const span = this.ownerSpanByKey.get(ownerKey);
      const nextPending = this.synthesizeOwnerByKey(ownerKey);
      if (!span || span.count !== nextPending.length) {
        return this.rebuildSynthesizedCache();
      }
      for (let j = 0; j < span.count; j += 1) {
        const prevCard = nextDevices[span.start + j]!;
        const nextItem = nextPending[j]!;
        if (nextItem.card.id !== span.cardIds[j] || nextItem.card.roomId !== prevCard.roomId) {
          return this.rebuildSynthesizedCache();
        }
        nextDevices[span.start + j] = nextItem.card;
        if (prevCard.kind.kind !== nextItem.card.kind.kind) {
          lookupDirty = true;
        }
        if (
          !envDirty &&
          (deviceEnvironmentReading(prevCard) !== null || deviceEnvironmentReading(nextItem.card) !== null)
        ) {
          envDirty = true;
        }
        const facets = buildHAFacets(nextItem.entities, this.states, nextItem.claimed, nextItem.card);
        const hadFacets = prevCard.id in this.cachedFacets;
        if (facets.length > 0 || hadFacets) {
          if (!nextFacets) nextFacets = { ...this.cachedFacets };
          if (facets.length > 0) nextFacets[nextItem.card.id] = facets;
          else delete nextFacets[nextItem.card.id];
          lookupDirty = true;
        }
      }
    }

    this.cachedDevices = nextDevices;
    if (nextFacets) {
      this.cachedFacets = nextFacets;
    }
    if (lookupDirty) {
      for (const ownerKey of touchedOwners) {
        const span = this.ownerSpanByKey.get(ownerKey)!;
        for (let j = 0; j < span.count; j += 1) {
          const card = nextDevices[span.start + j]!;
          this.indexCardLookup(card, this.cachedFacets[card.id]);
        }
      }
    }
    const hasFacets = Object.keys(this.cachedFacets).length > 0;
    this.cachedHome = {
      devices: nextDevices.slice(),
      rooms: this.cachedHome.rooms,
      scenes: this.cachedHome.scenes,
      environmentReadings: envDirty
        ? buildHAEnvironmentReadings(nextDevices)
        : this.cachedHome.environmentReadings,
      ...(hasFacets ? { deviceFacets: { ...this.cachedFacets } } : {}),
    };
    return this.cachedHome;
  }

  private resolveDeviceIdsForEntityCached(entityId: string): readonly string[] {
    this.ensureRegistryIndex();
    const haDevId = this.haDeviceByEntity.get(entityId) ?? null;
    if (haDevId) {
      const byDev = this.cardIdsByHaDevice.get(haDevId);
      if (byDev && byDev.length > 0) return byDev;
    }
    const direct = this.cardIdsByEntity.get(entityId);
    if (direct && direct.length > 0) return direct;
    return [];
  }

  reset(): void {
    this.areas = [];
    this.devices = [];
    this.entities = [];
    this.states.clear();
    this.rings = [];
    this.doorbellTimestamps.clear();
    this.pendingInitialResults.clear();
    for (const id of [1, 2, 3, 4]) this.pendingInitialResults.add(id);
    this.registryDirty = true;
    this.invalidateSynthesisCache();
  }

  seedFromSnapshot(raw: unknown): boolean {
    if (!isPlainObject(raw) || !Array.isArray(raw.states)) return false;
    try {
      const areas = raw.areas === undefined ? [] : HAHomeSnapshot.decodeAreaEntries(raw.areas);
      const devices = raw.devices === undefined ? [] : HAHomeSnapshot.decodeDeviceEntries(raw.devices);
      const entities = raw.entities === undefined ? [] : HAHomeSnapshot.decodeEntityEntries(raw.entities);
      const nextStates = new Map<string, HAState>();
      const nextDoorbellTimestamps = new Map<string, string>();
      for (const entry of raw.states) {
        const parsed = HAHomeSnapshot.parseState(entry);
        if (!parsed) return false;
        nextStates.set(parsed.entityId, parsed);
        const ts = doorbellTimestamp(parsed);
        if (ts !== null) nextDoorbellTimestamps.set(parsed.entityId, ts);
      }
      this.areas = areas;
      this.devices = devices;
      this.entities = entities;
      this.states = nextStates;
      this.rings = [];
      this.doorbellTimestamps.clear();
      for (const [k, v] of nextDoorbellTimestamps) this.doorbellTimestamps.set(k, v);
      this.pendingInitialResults.clear();
      this.registryDirty = true;
      this.invalidateSynthesisCache();
      return true;
    } catch {
      return false;
    }
  }

  applyStateChanged(payload: unknown): SynthesizedHome | null {
    return this.applyStateChangedBatch([payload]);
  }

  applyStateChangedBatch(payloads: readonly unknown[]): SynthesizedHome | null {
    return this.applyStateChangedBatchWithContext(payloads)?.home ?? null;
  }

  applyStateChangedBatchWithContext(
    payloads: readonly unknown[],
  ): {
    readonly home: SynthesizedHome;
    readonly touchedEntityIds: readonly string[];
    readonly resolveDeviceIdsForEntity: (entityId: string) => readonly string[];
  } | null {
    if (this.pendingInitialResults.size > 0 || payloads.length === 0) return null;
    this.ensureRegistryIndex();
    const touchedEntityIds: string[] = [];
    for (const payload of payloads) {
      if (!isPlainObject(payload)) continue;
      const entityId = this.applyStateChangedData(payload, true);
      if (entityId) touchedEntityIds.push(entityId);
    }
    if (touchedEntityIds.length === 0) return null;
    const home = this.applyIncrementalSynthesis(touchedEntityIds);
    const resolveDeviceIdsForEntity = (entityId: string): readonly string[] =>
      this.resolveDeviceIdsForEntityCached(entityId);
    return { home, touchedEntityIds, resolveDeviceIdsForEntity };
  }

  doorbellSnapshotForRings(rings: readonly HADoorbellRing[]): {
    readonly areas: readonly Row[];
    readonly devices: readonly Row[];
    readonly entities: readonly Row[];
    readonly states: readonly Row[];
  } {
    return {
      areas: this.areas,
      devices: this.devices,
      entities: this.entities,
      states: rings.map((ring) => ({
        entity_id: ring.entityId,
        state: ring.firedAt,
        attributes: { device_class: "doorbell" },
      })),
    };
  }

  takeDoorbellRings(): HADoorbellRing[] {
    const out = this.rings;
    this.rings = [];
    return out;
  }

  private applyStateChangedData(data: Row, acceptCamelCaseState = false): string | null {
    if ("new_state" in data && data.new_state !== null && data.new_state !== undefined) {
      const parsed = HAHomeSnapshot.parseState(data.new_state, acceptCamelCaseState);
      if (!parsed) return null;
      const ts = doorbellTimestamp(parsed);
      if (ts !== null && ts !== this.doorbellTimestamps.get(parsed.entityId)) {
        this.doorbellTimestamps.set(parsed.entityId, ts);
        if (this.pendingInitialResults.size === 0 && this.isActiveEntity(parsed.entityId)) {
          this.ensureRegistryIndex();
          const ent = this.entityById.get(parsed.entityId);
          const deviceId = typeof ent?.device_id === "string" && ent.device_id ? ent.device_id : parsed.entityId;
          this.rings.push({ deviceId, entityId: parsed.entityId, firedAt: ts });
        }
      }
      this.states.set(parsed.entityId, parsed);
      return parsed.entityId;
    }
    if (data.new_state === null) {
      const oldState = isPlainObject(data.old_state) ? data.old_state : null;
      const entityId =
        typeof data.entity_id === "string"
          ? data.entity_id
          : typeof oldState?.entity_id === "string"
            ? oldState.entity_id
            : acceptCamelCaseState && typeof oldState?.entityId === "string"
              ? oldState.entityId
              : null;
      if (!entityId || !this.states.delete(entityId)) {
        return null;
      }
      this.doorbellTimestamps.delete(entityId);
      return entityId;
    }
    return null;
  }

  receive(message: unknown, isRefreshStatesResult = false): SynthesizedHome | null {
    if (!isPlainObject(message)) return null;

    if (message.type === "result") {
      const id = haRoundedInt(message.id);
      if (id === null) return null;
      const inInitial = id >= 1 && id <= 4;
      const inRefreshRange = id >= 1000 && id <= 9999;
      if (!inInitial && !inRefreshRange && !isRefreshStatesResult) return null;
      if (message.success !== true) {
        throw new HAHomeSnapshotReadError("rejected");
      }
      if (!("result" in message) || message.result === undefined) {
        throw new HAHomeSnapshotReadError("invalidResponse");
      }
      if (id === 1) {
        this.areas = HAHomeSnapshot.decodeAreaEntries(message.result);
        this.registryDirty = true;
      } else if (id === 2) {
        this.devices = HAHomeSnapshot.decodeDeviceEntries(message.result);
        this.registryDirty = true;
      } else if (id === 3) {
        this.entities = HAHomeSnapshot.decodeEntityEntries(message.result);
        this.registryDirty = true;
      } else if (id === 4 || inRefreshRange || isRefreshStatesResult) {
        if (!Array.isArray(message.result)) {
          throw new HAHomeSnapshotReadError("invalidResponse");
        }
        const nextStates = new Map<string, HAState>();
        for (const entry of message.result) {
          const parsed = HAHomeSnapshot.parseState(entry);
          if (!parsed) throw new HAHomeSnapshotReadError("invalidResponse");
          nextStates.set(parsed.entityId, parsed);
          const ts = doorbellTimestamp(parsed);
          if (ts !== null) this.doorbellTimestamps.set(parsed.entityId, ts);
        }
        this.states = nextStates;
      } else {
        return null;
      }
      this.invalidateSynthesisCache();
      this.pendingInitialResults.delete(id);
      if (this.pendingInitialResults.size > 0) return null;
      return this.rebuildSynthesizedCache();
    } else if (
      message.type === "event" &&
      isPlainObject(message.event) &&
      message.event.event_type === "state_changed" &&
      isPlainObject(message.event.data)
    ) {
      const touched = this.applyStateChangedData(message.event.data, false);
      if (!touched) return null;
      if (this.pendingInitialResults.size > 0) return null;
      return this.applyIncrementalSynthesis([touched]);
    } else {
      return null;
    }
  }

  private isActiveEntity(entityId: string): boolean {
    this.ensureRegistryIndex();
    const entry = this.entityById.get(entityId);
    if (!entry) return true;
    if (entry.disabled_by != null || entry.hidden_by != null) return false;
    if (typeof entry.device_id === "string") {
      const dev = this.deviceById.get(entry.device_id);
      if (dev && dev.disabled_by != null) return false;
    }
    return true;
  }

  private static decodeAreaEntries(value: unknown): Row[] {
    if (!Array.isArray(value)) throw new HAHomeSnapshotReadError("invalidResponse");
    return value.map((item) => {
      if (!isPlainObject(item) || typeof item.area_id !== "string" || typeof item.name !== "string") {
        throw new HAHomeSnapshotReadError("invalidResponse");
      }
      return { ...item };
    });
  }

  private static decodeDeviceEntries(value: unknown): Row[] {
    if (!Array.isArray(value)) throw new HAHomeSnapshotReadError("invalidResponse");
    const optStrings = [
      "area_id",
      "name",
      "name_by_user",
      "manufacturer",
      "model",
      "disabled_by",
      "serial_number",
      "configuration_url",
    ];
    return value.map((item) => {
      if (!isPlainObject(item) || typeof item.id !== "string") {
        throw new HAHomeSnapshotReadError("invalidResponse");
      }
      for (const k of optStrings) {
        if (!isOptionalStringField(item[k])) throw new HAHomeSnapshotReadError("invalidResponse");
      }
      return { ...item };
    });
  }

  private static decodeEntityEntries(value: unknown): Row[] {
    if (!Array.isArray(value)) throw new HAHomeSnapshotReadError("invalidResponse");
    const optStrings = [
      "device_id",
      "area_id",
      "name",
      "original_name",
      "platform",
      "entity_category",
      "disabled_by",
      "hidden_by",
      "unique_id",
      "translation_key",
    ];
    return value.map((item) => {
      if (!isPlainObject(item) || typeof item.entity_id !== "string") {
        throw new HAHomeSnapshotReadError("invalidResponse");
      }
      for (const k of optStrings) {
        if (!isOptionalStringField(item[k])) throw new HAHomeSnapshotReadError("invalidResponse");
      }
      return { ...item };
    });
  }

  private static parseState(value: unknown, acceptCamelCaseId = false): HAState | null {
    if (!isPlainObject(value) || typeof value.state !== "string") {
      return null;
    }
    const entityId =
      typeof value.entity_id === "string"
        ? value.entity_id
        : acceptCamelCaseId && typeof value.entityId === "string"
          ? value.entityId
          : null;
    if (!entityId) return null;
    const attributes = isPlainObject(value.attributes) ? { ...value.attributes } : {};
    return {
      entityId,
      state: value.state,
      attributes,
    };
  }
}

function haErrorText(error: unknown): string {
  if (error instanceof Error) return error.message.toLowerCase();
  if (typeof error === "string") return error.toLowerCase();
  if (error && typeof error === "object" && "message" in error && typeof (error as { message?: unknown }).message === "string") {
    return (error as { message: string }).message.toLowerCase();
  }
  return String(error ?? "").toLowerCase();
}

function isHaNonFailoverError(error: unknown, msg: string): boolean {
  if (isHaBlockedRequestError(error)) return true;
  if (!msg) return true;
  // Never fail over on auth rejections, explicit disable/cancel, origin/plaintext consent blocks, or decode errors.
  return (
    msg.includes("ha_connection_disabled") ||
    msg.includes("turned off") ||
    msg.includes("401") ||
    msg.includes("403") ||
    msg.includes("unauthorized") ||
    msg.includes("forbidden") ||
    msg.includes("authentication rejected") ||
    msg.includes("invalid_auth") ||
    msg.includes("invalid access token") ||
    msg.includes("token rejected") ||
    msg.includes("allowlist") ||
    msg.includes("not permitted") ||
    msg.includes("plaintext") ||
    msg.includes("unencrypted") ||
    msg.includes("requires confirmation") ||
    msg.includes("declined") ||
    msg.includes("not approved") ||
    msg.includes("cancelled") ||
    msg.includes("canceled") ||
    msg.includes("aborted") ||
    msg.includes("invalid home assistant") ||
    msg.includes("invalid response")
  );
}

/**
 * Whether a read/snapshot failure is eligible to fail over to the alternate HA endpoint.
 * Auth rejections, disabled-connection errors, and origin/plaintext consent blocks never fail over.
 */
export function isHaFailoverEligibleError(error: unknown): boolean {
  const msg = haErrorText(error);
  if (isHaNonFailoverError(error, msg)) return false;
  return (
    msg.includes("timed out") ||
    msg.includes("timeout") ||
    msg.includes("address lookup") ||
    msg.includes("dns") ||
    msg.includes("connection failed") ||
    msg.includes("connection refused") ||
    msg.includes("connection reset") ||
    msg.includes("connection closed") ||
    msg.includes("unreachable") ||
    msg.includes("no route to host") ||
    msg.includes("network") ||
    msg.includes("handshake") ||
    msg.includes("econnrefused") ||
    msg.includes("ehostunreach") ||
    msg.includes("enetunreach") ||
    msg.includes("etimedout") ||
    msg.includes("enotfound") ||
    msg.includes("socket") ||
    msg.includes("broken pipe") ||
    msg.includes("eof") ||
    msg.includes("websocket") ||
    msg.includes("tls") ||
    msg.includes("ssl") ||
    msg.includes("connect error") ||
    msg.includes("failed to fetch") ||
    /\b50[234]\b/.test(msg)
  );
}

/**
 * Whether an `execute()` failure occurred strictly BEFORE sending the service call
 * (DNS/TCP/WS-handshake unreachable), making it safe to fail over without double-triggering.
 * Post-connect timeouts (`Home Assistant request timed out`) MUST NOT fail over.
 */
export function isHaPreConnectUnreachableError(error: unknown): boolean {
  if (!isHaFailoverEligibleError(error)) return false;
  const msg = haErrorText(error);
  if (msg.includes("request timed out")) return false;
  return (
    msg.includes("address lookup") ||
    msg.includes("connection failed") ||
    msg.includes("connection timed out") ||
    msg.includes("handshake timed out") ||
    msg.includes("authentication handshake failed") ||
    msg.includes("websocket handshake") ||
    msg.includes("connection refused") ||
    msg.includes("unreachable") ||
    msg.includes("no route to host") ||
    msg.includes("econnrefused") ||
    msg.includes("ehostunreach") ||
    msg.includes("enetunreach") ||
    msg.includes("enotfound") ||
    msg.includes("dns") ||
    msg.includes("connect error")
  );
}

export class HomeAssistantClient {
  public readonly remoteURL: string;
  constructor(
    public readonly baseURL: string,
    private readonly token: string,
    private readonly invoke: HAInvoke = async (command, args) => {
      if (!window.__TAURI_INTERNALS__?.invoke)
        throw new Error("Home Assistant requires the Windows app");
      return window.__TAURI_INTERNALS__.invoke(command, args);
    },
    remoteURL = "",
  ) {
    this.remoteURL = effectiveHaRemoteURL(baseURL, remoteURL) ?? "";
  }

  private isStickyOnRemote(): boolean {
    if (!this.remoteURL) return false;
    const active = getActiveHaEndpoint(this.baseURL);
    return (
      active?.kind === "remote" &&
      normalizeHomeAssistantScopeUrl(active.url) === normalizeHomeAssistantScopeUrl(this.remoteURL)
    );
  }

  private resolveCandidates(allowPrimaryReprobe: boolean, userInitiated: boolean): Array<{ readonly url: string; readonly kind: HaEndpointKind }> {
    if (!this.remoteURL) {
      return [{ url: this.baseURL, kind: "primary" }];
    }
    if (this.isStickyOnRemote() && (!allowPrimaryReprobe || !shouldReprobeHaPrimary(this.baseURL, userInitiated))) {
      return [
        { url: this.remoteURL, kind: "remote" },
        { url: this.baseURL, kind: "primary" },
      ];
    }
    return [
      { url: this.baseURL, kind: "primary" },
      { url: this.remoteURL, kind: "remote" },
    ];
  }

  /**
   * Probes primary LAN reachability out-of-band via `ha_probe_endpoint` while keeping
   * the live `remote` native connection, WebSocket, caches, and camera proxy untouched.
   * Returns `true` only when primary is confirmed reachable and authenticated.
   */
  private async probePrimaryOutOfBand(): Promise<boolean> {
    markHaPrimaryProbed(this.baseURL);
    const probeLease = acquireHaTransportLease(this.baseURL, {
      token: this.token,
      endpointURL: this.remoteURL,
    });
    if (!probeLease) {
      throw new HaBlockedRequestError(haConnectionScope(this.baseURL) ?? "ha:");
    }
    try {
      await invokeHaWithLease(probeLease, this.invoke, "ha_probe_endpoint", {
        baseUrl: this.baseURL,
        token: this.token,
      });
      if (!probeLease.isCurrent()) {
        throw new HaBlockedRequestError(probeLease.scope ?? "ha:");
      }
      return true;
    } catch (err) {
      if (isHaBlockedRequestError(err) || !probeLease.isCurrent()) {
        throw err;
      }
      if (isHaFailoverEligibleError(err)) {
        return false;
      }
      throw err;
    } finally {
      probeLease.release();
    }
  }

  async snapshot(
    userInitiated = false,
    onRawSnapshot?: (raw: unknown, generation: number) => void,
  ): Promise<SynthesizedHome> {
    let candidates: Array<{ readonly url: string; readonly kind: HaEndpointKind }>;
    if (this.isStickyOnRemote() && shouldReprobeHaPrimary(this.baseURL, userInitiated)) {
      const primaryReachable = await this.probePrimaryOutOfBand();
      candidates = primaryReachable
        ? [
            { url: this.baseURL, kind: "primary" },
            { url: this.remoteURL, kind: "remote" },
          ]
        : [{ url: this.remoteURL, kind: "remote" }];
    } else {
      candidates = this.resolveCandidates(false, false);
    }
    let lastError: unknown;
    for (let i = 0; i < candidates.length; i += 1) {
      const candidate = candidates[i]!;
      const hasFallback = i + 1 < candidates.length;
      if (this.remoteURL && candidate.kind === "primary") {
        markHaPrimaryProbed(this.baseURL);
      }
      const lease = acquireHaTransportLease(this.baseURL, {
        token: this.token,
        endpointURL: candidate.url,
      });
      if (!lease) {
        throw new HaBlockedRequestError(haConnectionScope(this.baseURL) ?? "ha:");
      }
      try {
        const raw = await invokeHaWithLease<unknown>(lease, this.invoke, "ha_snapshot", {
          baseUrl: lease.endpointURL,
          token: this.token,
          ...(userInitiated ? { userInitiated } : {}),
        });
        if (!lease.isCurrent()) {
          throw new HaBlockedRequestError(lease.scope ?? "ha:");
        }
        if (this.remoteURL) {
          setActiveHaEndpoint(this.baseURL, candidate.url, candidate.kind);
        }
        onRawSnapshot?.(raw, lease.generation);
        return HomeAssistantSynthesizer.synthesize(raw);
      } catch (err) {
        lastError = err;
        if (hasFallback && lease.isCurrent() && isHaFailoverEligibleError(err)) {
          continue;
        }
        throw err;
      } finally {
        lease.release();
      }
    }
    throw lastError;
  }

  async execute(command: DeviceCommand, userInitiated = false): Promise<void> {
    const candidates = this.resolveCandidates(false, false);
    const serviceCall = haServiceCall(command);
    let lastError: unknown;
    for (let i = 0; i < candidates.length; i += 1) {
      const candidate = candidates[i]!;
      const hasFallback = i + 1 < candidates.length;
      const lease = acquireHaTransportLease(this.baseURL, {
        token: this.token,
        endpointURL: candidate.url,
      });
      if (!lease) {
        throw new HaBlockedRequestError(haConnectionScope(this.baseURL) ?? "ha:");
      }
      try {
        await invokeHaWithLease(lease, this.invoke, "ha_execute", {
          baseUrl: lease.endpointURL,
          token: this.token,
          command: serviceCall,
          ...(userInitiated ? { userInitiated } : {}),
        });
        if (!lease.isCurrent()) {
          throw new HaBlockedRequestError(lease.scope ?? "ha:");
        }
        if (this.remoteURL) {
          setActiveHaEndpoint(this.baseURL, candidate.url, candidate.kind);
        }
        return;
      } catch (err) {
        lastError = err;
        if (hasFallback && lease.isCurrent() && isHaPreConnectUnreachableError(err)) {
          continue;
        }
        throw err;
      } finally {
        lease.release();
      }
    }
    throw lastError;
  }
}
