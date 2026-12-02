import { catalogEntry, currentLanguage, t } from "./i18n.js";
import { formatTemperature } from "./temperature.js";

export type HomeBackend = "xiaomiCloud" | "homeAssistant";

export type ConnectionStatus =
  | { readonly kind: "connected" }
  | { readonly kind: "connecting" }
  | { readonly kind: "disconnected"; readonly reason: string };

interface LightSpec {
  readonly kind: "light";
  readonly entityId: string;
  isOn: boolean;
  brightnessPercent: number | null;
  colorTempKelvin: number | null;
  hueDegrees?: number | null;
  readonly minKelvin: number;
  readonly maxKelvin: number;
  currentEffect: string | null;
  readonly availableEffects: readonly string[];
  /** Absent means the control is writable. False follows a read-only MIoT property (#154). */
  readonly powerWritable?: boolean;
  readonly brightnessWritable?: boolean;
  readonly colorWritable?: boolean;
}

export interface ClimateSpec {
  readonly kind: "climate";
  readonly entityId: string;
  isOn: boolean;
  hvacMode: string;
  readonly availableModes: readonly string[];
  targetTemperature: number;
  readonly currentTemperature: number | null;
  readonly minTemp: number;
  readonly maxTemp: number;
  readonly step: number;
  fanMode: string | null;
  readonly availableFanModes: readonly string[];
  swingMode?: string | null;
  readonly availableSwingModes?: readonly string[];
  /** Absent means the control is writable. False follows a read-only MIoT property (#154). */
  readonly powerWritable?: boolean;
  readonly temperatureWritable?: boolean;
}

interface FanSpec {
  readonly kind: "fan";
  readonly entityId: string;
  isOn: boolean;
  percentage: number | null;
  presetMode: string | null;
  readonly availablePresetModes: readonly string[];
  isOscillating: boolean | null;
  readonly pm25Density?: number | null;
  readonly airQuality?: string | null;
  readonly temperature?: number | null;
  readonly humidity?: number | null;
  readonly filterLifePercent?: number | null;
  /** Absent means the control is writable. False follows a read-only MIoT property (#154). */
  readonly powerWritable?: boolean;
  readonly speedWritable?: boolean;
  readonly swingWritable?: boolean;
}

export interface PlugSpec {
  readonly kind: "plug";
  readonly switchEntityId: string;
  isOn: boolean;
  readonly powerWatts: number | null;
  readonly energyKwh?: number | null;
  readonly childLockEntityId: string | null;
  isChildLocked: boolean;
  readonly powerWritable?: boolean;
  /** False for a mains breaker (#265): it meters the downstream plugs, so the total would double count. */
  readonly countsInTotalPower?: boolean;
}

interface FridgeSpec {
  readonly kind: "fridge";
  readonly modeEntityId: string | null;
  currentMode: string;
  readonly availableModes: readonly string[];
  readonly fridgeCurrentTemp: number | null;
  fridgeTargetTemp: number;
  readonly fridgeTargetEntityId: string | null;
  readonly freezerCurrentTemp: number | null;
  freezerTargetTemp: number;
  readonly freezerTargetEntityId: string | null;
  fridgeTargetPresent?: boolean;
  freezerTargetPresent?: boolean;
}

export interface VacuumSpec {
  readonly kind: "vacuum";
  readonly entityId: string;
  status: string;
  readonly battery: number | null;
  readonly modeEntityId: string | null;
  currentMode: string | null;
  readonly availableModes: readonly string[];
  readonly actionsWritable?: boolean;
}

export interface CameraSpec {
  readonly kind: "camera";
  readonly entityId: string;
  isOn: boolean;
  nightShot: string | null;
  readonly availableNightShots: readonly string[];
  readonly motionDetectionEntityId: string | null;
  isMotionDetectionOn: boolean | null;
  readonly streamEntityId: string | null;
  /** HA-only still frame URL; always absent on the MIoT backend (model parity with macOS). */
  readonly snapshotPath?: string | null;
  /** True only for non-MIoT (Home Assistant / demo) cameras with a stream entity or snapshot path (B3). */
  readonly supportsLiveView?: boolean;
  readonly powerWritable?: boolean;
}

/** True only for non-MIoT (Home Assistant / demo) cameras with a stream entity or snapshot path. */
export function cameraSupportsLiveView(spec: CameraSpec): boolean {
  if (spec.entityId.startsWith("miot:") || spec.supportsLiveView === false) return false;
  const stream = spec.streamEntityId?.trim() ?? "";
  if (stream.length > 0 && !stream.startsWith("miot:")) return true;
  const snapshot = spec.snapshotPath?.trim() ?? "";
  return snapshot.length > 0;
}

export interface SensorSafetyObservationSpec {
  readonly entityId: string;
  readonly kind: "smoke" | "gas" | "leak" | "contact" | "motion" | "vibration" | "lock";
  readonly alarming: boolean;
}

export interface SensorSpec {
  readonly kind: "sensor";
  readonly temperature: number | null;
  readonly humidity: number | null;
  readonly battery: number | null;
  readonly statusText?: string | null;
  readonly alertKind?: "smoke" | "gas" | "leak" | "contact" | "motion" | "vibration" | "lock" | null;
  readonly safetyObservations?: readonly SensorSafetyObservationSpec[];
}

export interface CoverSpec {
  readonly kind: "cover";
  readonly entityId: string;
  readonly subtype: "curtain" | "window-opener" | "garage-door" | "clothes-airer";
  positionPercent: number | null;
  readonly positionWritable: boolean;
  readonly openDescription: string | null;
  readonly closeDescription: string | null;
  readonly pauseDescription: string | null;
  readonly batteryPercent: number | null;
  readonly faultText: string | null;
  motion: "stopped" | "opening" | "closing";
}

/** Media card for a MIoT `speaker` service or HA `media_player.*`, with optional Now Playing (#564). */
export interface SpeakerSpec {
  readonly kind: "speaker";
  readonly mediaEntityId: string;
  state: "idle" | "playing" | "paused";
  volumePercent: number;
  isMuted: boolean;
  readonly muteSwitchEntityId: string | null;
  readonly sleepModeEntityId: string | null;
  isSleepMode: boolean;
  readonly volumeWritable: boolean;
  volumePresent?: boolean;
  readonly ttsActionId?: string | null;
  readonly directiveActionId?: string | null;
  readonly playMusicButtonId?: string | null;
  readonly stopAlarmButtonId?: string | null;
  readonly playback?: MediaPlaybackState | null;
}

export const HA_REMOTE_PROFILES = ["appleTV", "androidTV", "sonyBravia", "roku", "generic"] as const;
export type HaRemoteProfile = (typeof HA_REMOTE_PROFILES)[number];

export interface TvSpec {
  readonly kind: "tv";
  readonly mediaEntityId: string;
  state: string;
  volumePercent: number;
  isMuted?: boolean;
  readonly muteSwitchEntityId?: string | null;
  currentSource: string | null;
  readonly availableSources: readonly string[];
  readonly turnOnButtonId?: string | null;
  readonly powerOnActionId?: string | null;
  readonly powerOffActionId?: string | null;
  readonly powerWritable?: boolean;
  readonly volumeWritable: boolean;
  volumePresent?: boolean;
  /** What the TV is playing; absent keeps the drawer exactly as before Now Playing existed. */
  readonly playback?: MediaPlaybackState | null;
  /** Home Assistant `remote.*` on the same device, the target of `remoteSendKey`. */
  readonly remoteEntityId?: string | null;
  readonly remoteProfile?: HaRemoteProfile;
  readonly supportsRemotePad?: boolean;
  /** `TvRemoteKey` → MIoT action address on a Xiaomi TV. */
  readonly miotRemoteActions?: Readonly<Partial<Record<TvRemoteKey, string>>>;
}

/** Mirrors macOS `MediaPlaybackState`; dates are epoch milliseconds. */
export interface MediaPlaybackState {
  readonly state: "playing" | "paused" | "buffering" | "idle" | "off";
  readonly title: string | null;
  readonly subtitle: string | null;
  readonly appName: string | null;
  readonly artworkURL: string | null;
  readonly durationSec: number | null;
  readonly positionSec: number | null;
  readonly positionUpdatedAt: number | null;
  readonly playbackRate: number;
  readonly canPlayPause: boolean;
  readonly canSeek: boolean;
  readonly canSkipTrack: boolean;
}

export const TV_REMOTE_KEYS = [
  "up", "down", "left", "right", "select", "back", "home", "menu", "volumeUp", "volumeDown", "mute", "source",
] as const;
export type TvRemoteKey = (typeof TV_REMOTE_KEYS)[number];

interface HumidifierSpec {
  readonly kind: "humidifier";
  readonly entityId: string;
  isOn: boolean;
  currentMode: string | null;
  readonly availableModes: readonly string[];
  readonly modeWritable: boolean;
  targetHumidity: number | null;
  readonly minHumidity: number;
  readonly maxHumidity: number;
  readonly step: number;
  readonly humidityWritable: boolean;
  readonly currentHumidity: number | null;
  readonly powerWritable: boolean;
}

export type ApplianceActionKind = "start" | "pause" | "stop";

/** One no-argument appliance action addressed on the MIoT service that declares it (#300). */
export interface ApplianceAction {
  readonly kind: ApplianceActionKind;
  readonly entityId: string;
}

/** A hood's or bath heater's light service, merged into the appliance card as a secondary switch (#4). */
export interface ApplianceLight {
  readonly entityId: string;
  isOn: boolean;
  readonly writable: boolean;
}

/** A hood's exhaust speed (`fan-level`), merged into the appliance card as a second select (#4). */
export interface ApplianceFanLevel {
  readonly entityId: string;
  current: string | null;
  readonly options: readonly string[];
  readonly writable: boolean;
}

/**
 * The shared appliance card (GLOSSARY `ApplianceDevice`): water heater, bath heater, hood, washer,
 * dryer and dishwasher. Every control is optional and driven by what the spec publishes.
 */
export interface ApplianceSpec {
  readonly kind: "appliance";
  readonly entityId: string;
  isOn: boolean;
  readonly powerPresent: boolean;
  readonly powerWritable: boolean;
  currentMode: string | null;
  readonly availableModes: readonly string[];
  readonly modeWritable: boolean;
  targetTemperature: number | null;
  readonly currentTemperature: number | null;
  readonly minTemp: number;
  readonly maxTemp: number;
  readonly step: number;
  readonly temperatureWritable: boolean;
  readonly statusText: string | null;
  readonly faultText: string | null;
  readonly remainingMinutes: number | null;
  readonly startAction: ApplianceAction | null;
  readonly pauseAction: ApplianceAction | null;
  readonly stopAction: ApplianceAction | null;
  /** A companion service may own a control while `entityId` stays the main function's service. */
  readonly powerEntityId: string;
  readonly modeEntityId: string;
  readonly temperatureEntityId: string;
  readonly light: ApplianceLight | null;
  readonly fanLevel: ApplianceFanLevel | null;
  readonly currentHumidity: number | null;
  readonly symbolName: string | null;
  /** The current temperature is the room's, not the appliance's own tank or cavity. */
  readonly roomReading: boolean;
  /** The card can start a heater; high-risk confirmation applies to power-on and warmer targets. */
  readonly heats: boolean;
}

export type FacetKind = "toggle" | "select" | "slider" | "reading" | "button";

export interface FacetOption {
  readonly value: number;
  readonly label: string;
}

export interface FacetRange {
  readonly min: number;
  readonly max: number;
  readonly step: number;
}

export interface FacetArgument {
  readonly propertyId: number;
  readonly name: string;
  readonly format: string;
  readonly range?: FacetRange;
  readonly options?: readonly FacetOption[];
}

/** Where a facet write goes: a MIoT property with the new value, or an action. */
export type FacetTarget =
  | { readonly kind: "property"; readonly entityId: string; readonly piid: number }
  | { readonly kind: "action"; readonly entityId: string };

/** One row under 更多设置 (#5): a generic facet plus the value the last snapshot carried. */
export interface FacetControl {
  /** Stable facet id inside one device (`siid.piid` for properties, `siid.aAiid` for actions). */
  readonly id: string;
  readonly kind: FacetKind;
  /** MIoT short name, kept for localization and for tests. */
  readonly name: string;
  /** Spec description; often Chinese or English depending on the vendor, so the UI may override. */
  readonly title: string | null;
  /** Service short name, used to tell same-named facets apart. */
  readonly serviceName: string;
  readonly unit: string | null;
  /** Display scale from a spec comment (`0.01平方米`); readings multiply the raw value by it. */
  readonly scale: number | null;
  value: unknown;
  readonly options: readonly FacetOption[];
  readonly range: FacetRange | null;
  readonly isWritable: boolean;
  /** False when the facet writes outside the low-risk whitelist in `deviceProfiles.json`. */
  readonly writesByDefault: boolean;
  readonly isHighValue: boolean;
  readonly target: FacetTarget | null;
  /** Action input properties in spec order (#7). Absent or empty for properties and 0-arg actions. */
  readonly arguments?: readonly FacetArgument[];
  /** Index in `arguments` the drawer asks the user for; set only on a feeding action (#7). */
  readonly portionArgumentIndex?: number | null;
  /** Portions already dispensed today, shown beside the button and in the confirmation (#7). */
  fedToday?: string | null;
  /** Offered without the advanced-writes opt-in because policy always confirms it first (#7). */
  readonly isConfirmedWrite?: boolean;
}

/**
 * The fallback card for a controllable MIoT device whose type has no dedicated builder (#6).
 * It keeps the few readings the card can show and one low-risk main switch; everything else
 * lives in the 更多设置 drawer.
 */
export interface GenericSpec {
  readonly kind: "generic";
  /** MIoT device type short name, e.g. `fish-tank`. */
  readonly deviceType: string;
  /** Device-type label used while there is no reading to show. */
  readonly typeTitle: string;
  isOn: boolean;
  /** A low-risk writable `on` facet; null when the card has no safe main switch. */
  readonly powerControl: FacetControl | null;
  /** No facet accepts any write, so the card is a status surface and says 只读. */
  readonly isReadOnly: boolean;
  /** At most two readings on the card, family preferences before high-value facets. */
  readonly readouts: readonly string[];
  readonly alerts?: readonly string[];
  readonly symbolName: string | null;
}

export type DeviceKind =
  | LightSpec
  | ClimateSpec
  | FanSpec
  | PlugSpec
  | FridgeSpec
  | VacuumSpec
  | CameraSpec
  | SensorSpec
  | CoverSpec
  | SpeakerSpec
  | TvSpec
  | HumidifierSpec
  | ApplianceSpec
  | GenericSpec;
export interface SmartDevice {
  readonly id: string;
  readonly name: string;
  readonly roomId: string;
  readonly roomName: string;
  readonly model: string;
  readonly isOnline: boolean;
  kind: DeviceKind;
  readonly isSharedHome?: boolean;
  readonly accountId?: string;
  readonly accountLabel?: string;
  readonly sourceBackend?: HomeBackend;
  readonly pinnedBackend?: HomeBackend | null;
  readonly fallbackActive?: boolean;
  readonly fallbackLabel?: string | null;
  readonly telemetryStale?: boolean;
}

export interface RoomCategory {
  readonly id: string;
  readonly name: string;
  readonly deviceCount: number;
}

export interface EnvironmentReading {
  readonly id: string;
  readonly label: string;
  readonly roomName: string;
  readonly temperature: number | null;
  readonly humidity: number | null;
  readonly battery: number | null;
}

export interface HomeScene {
  readonly miScene?: import("./miCloud/scenes.js").MiCloudScene;
  readonly id: string;
  readonly name: string;
  readonly entityId: string;
  readonly accountId?: string;
  readonly sourceBackend?: HomeBackend;
}

export interface SynthesizedHome {
  readonly devices: SmartDevice[];
  readonly rooms: RoomCategory[];
  readonly environmentReadings: EnvironmentReading[];
  readonly scenes: HomeScene[];
  /** Device id → 更多设置 rows (#5). Absent means the card has no auxiliary controls. */
  readonly deviceFacets?: Readonly<Record<string, readonly FacetControl[]>>;
}

type VacuumAction = "start" | "pause" | "returnToBase";

export type DeviceCommand =
  | { readonly kind: "setLightPower"; readonly entityId: string; readonly isOn: boolean }
  | { readonly kind: "setLightBrightness"; readonly entityId: string; readonly percent: number }
  | { readonly kind: "setLightColorTemp"; readonly entityId: string; readonly kelvin: number }
  | { readonly kind: "setLightEffect"; readonly entityId: string; readonly effect: string }
  | { readonly kind: "setClimatePower"; readonly entityId: string; readonly isOn: boolean; readonly resumeMode: string }
  | { readonly kind: "setClimateMode"; readonly entityId: string; readonly hvacMode: string }
  | { readonly kind: "setClimateTemperature"; readonly entityId: string; readonly temperature: number }
  | { readonly kind: "setClimateFanMode"; readonly entityId: string; readonly fanMode: string }
  | { readonly kind: "setFanPower"; readonly entityId: string; readonly isOn: boolean }
  | { readonly kind: "setFanPercentage"; readonly entityId: string; readonly percent: number }
  | { readonly kind: "setFanPresetMode"; readonly entityId: string; readonly presetMode: string }
  | { readonly kind: "setFanOscillating"; readonly entityId: string; readonly oscillating: boolean }
  | { readonly kind: "setSwitch"; readonly entityId: string; readonly isOn: boolean }
  | { readonly kind: "setSelectOption"; readonly entityId: string; readonly option: string }
  | { readonly kind: "setNumberValue"; readonly entityId: string; readonly value: number }
  | { readonly kind: "setHumidity"; readonly entityId: string; readonly percent: number }
  /** `level` is 0…1, scaled onto the volume property's range (macOS `mediaSetVolume`). */
  | { readonly kind: "mediaSetVolume"; readonly entityId: string; readonly level: number }
  | { readonly kind: "mediaSelectSource"; readonly entityId: string; readonly source: string }
  | { readonly kind: "vacuumAction"; readonly entityId: string; readonly action: VacuumAction }
  /** A MIoT action: an appliance start/pause/stop, a 更多设置 button, or a portioned feed (#300, #5, #7). */
  | { readonly kind: "pressButton"; readonly entityId: string; readonly arguments?: readonly unknown[] }
  /** A generic 更多设置 write (#5); `entityId` is the service address and `piid` its property. */
  | { readonly kind: "setMiotProperty"; readonly entityId: string; readonly piid: number; readonly value: unknown }
  | { readonly kind: "activateScene"; readonly entityId: string }
  | { readonly kind: "mediaPlayPause"; readonly entityId: string }
  | { readonly kind: "mediaNextTrack"; readonly entityId: string }
  | { readonly kind: "mediaPreviousTrack"; readonly entityId: string }
  | { readonly kind: "mediaSeek"; readonly entityId: string; readonly positionSec: number }
  /** HA `remote.send_command`, or a MIoT action address from `miotRemoteActions`. */
  | { readonly kind: "remoteSendKey"; readonly entityId: string; readonly key: TvRemoteKey; readonly profile?: HaRemoteProfile };

export type IntentOperation =
  | { readonly kind: "power"; readonly isOn: boolean }
  | { readonly kind: "brightness"; readonly percent: number }
  | { readonly kind: "brightnessStep"; readonly delta: number }
  | { readonly kind: "colorTemperature"; readonly kelvin: number }
  | { readonly kind: "lightEffect"; readonly effect: string }
  | { readonly kind: "hvacMode"; readonly mode: string }
  | { readonly kind: "targetTemperature"; readonly celsius: number }
  | { readonly kind: "temperatureStep"; readonly delta: number }
  | { readonly kind: "fanSpeed"; readonly speed: string }
  | { readonly kind: "fanPercentage"; readonly percent: number }
  | { readonly kind: "coverPosition"; readonly percent: number }
  | { readonly kind: "oscillation"; readonly enabled: boolean }
  | { readonly kind: "activateScene" };

export interface DeviceIntent {
  readonly targetId: string;
  readonly operation: IntentOperation;
}

export interface AssistantSuggestion {
  readonly id: string;
  readonly title: string;
  readonly confidencePercent: number | null;
  readonly intents: readonly DeviceIntent[];
}

export interface IntentPlan {
  readonly intents: readonly DeviceIntent[];
  readonly reply: string;
  readonly source: "local" | "model";
  readonly suggestions: readonly AssistantSuggestion[];
}

/** The entity a card's controls address, from its kind alone. */
export function primaryEntityIdForKind(k: DeviceKind): string | null {
  switch (k.kind) {
    case "light":
    case "climate":
    case "fan":
    case "vacuum":
    case "camera":
    case "cover":
    case "humidifier":
    case "appliance":
      return k.entityId;
    case "plug":
      return k.switchEntityId;
    case "speaker":
    case "tv":
      return k.mediaEntityId;
    case "generic":
      return k.powerControl?.target?.kind === "property" ? k.powerControl.target.entityId : null;
    case "fridge":
      return k.modeEntityId ?? k.fridgeTargetEntityId ?? k.freezerTargetEntityId;
    case "sensor":
      return null;
    default: {
      const _exhaustive: never = k;
      return _exhaustive;
    }
  }
}

export function devicePrimaryEntityId(device: SmartDevice): string | null {
  return primaryEntityIdForKind(device.kind);
}

/**
 * The card facts the device-type mapping reads (P3c-W).
 *
 * Only the *shape* of a card — its kind, the entity its controls address and the model/symbol hints
 * the synthesizers already publish — never a live value such as online-gated writability, so a
 * card classifies identically on an empty snapshot, once its reads arrive, and while it is offline. Both platforms draw from the same card vocabulary:
 * this is the Windows side of `DeviceKind`, the macOS side is `DeviceKind.capabilityCategoryID`
 * plus the same hints.
 */
export interface DeviceCardShape {
  /** Card id (`<did>`, `<did>.s<siid>` for a split key, `<did>#<entity>` for a HA cover track). */
  readonly id: string;
  readonly kind: DeviceKind["kind"];
  readonly entityId: string;
  readonly model: string;
  readonly name: string;
  readonly symbolName: string | null;
  /** `ApplianceSpec.heats`: the card can start a heater, which keeps it an appliance. */
  readonly heats: boolean;
}

/** The card shape of a synthesized device. */
export function deviceCardShape(device: SmartDevice): DeviceCardShape {
  return deviceCardShapeForKind(device.kind, device);
}

/**
 * The card shape of a card that has no `SmartDevice` yet — a MIoT plan before synthesis, or a case
 * from the shared type-mapping corpus. `identity` only needs the three fields the mapping reads.
 */
export function deviceCardShapeForKind(
  kind: DeviceKind,
  identity: { readonly id: string; readonly model: string; readonly name: string },
): DeviceCardShape {
  return {
    id: identity.id,
    kind: kind.kind,
    entityId: primaryEntityIdForKind(kind) ?? identity.id,
    model: identity.model,
    name: identity.name,
    symbolName: "symbolName" in kind ? kind.symbolName ?? null : null,
    heats: kind.kind === "appliance" && kind.heats,
  };
}

/** Plugs often power a router, fridge or NAS, and 全关 should not send a cleaning vacuum home (#23). */
export function deviceCanTogglePower(device: SmartDevice): boolean {
  const kind = device.kind;
  switch (kind.kind) {
    case "light":
    case "climate":
    case "fan":
    case "plug":
    case "camera":
    case "tv":
      return kind.powerWritable !== false;
    case "humidifier":
      return kind.powerWritable;
    case "vacuum":
      return kind.actionsWritable !== false;
    case "cover":
      return kind.openDescription !== null && kind.closeDescription !== null;
    case "appliance":
      return kind.powerPresent && kind.powerWritable;
    case "generic":
      return kind.powerControl !== null;
    case "speaker":
    case "fridge":
    case "sensor":
      return false;
    default: {
      const _exhaustive: never = kind;
      return _exhaustive;
    }
  }
}

export function deviceAcceptsControlWrites(device: SmartDevice): boolean {
  const kind = device.kind;
  switch (kind.kind) {
    case "light":
      return (
        kind.powerWritable !== false ||
        kind.brightnessWritable !== false ||
        kind.colorWritable !== false ||
        kind.availableEffects.length > 0
      );
    case "climate":
      return (
        kind.powerWritable !== false ||
        kind.temperatureWritable !== false ||
        kind.availableModes.length > 0 ||
        kind.availableFanModes.length > 0 ||
        (kind.availableSwingModes?.length ?? 0) > 0
      );
    case "fan":
      return (
        kind.powerWritable !== false ||
        (kind.speedWritable !== false && kind.percentage !== null) ||
        (kind.swingWritable !== false && kind.isOscillating !== null) ||
        kind.availablePresetModes.length > 0
      );
    case "plug":
      return kind.powerWritable !== false || kind.childLockEntityId !== null;
    case "camera":
      return kind.powerWritable !== false || kind.availableNightShots.length > 0 || kind.motionDetectionEntityId !== null;
    case "vacuum":
      return kind.actionsWritable !== false;
    case "cover":
      return (kind.openDescription !== null && kind.closeDescription !== null) || kind.positionWritable;
    case "fridge":
      return kind.modeEntityId !== null || kind.fridgeTargetEntityId !== null || kind.freezerTargetEntityId !== null;
    case "speaker":
      return (
        kind.volumeWritable ||
        kind.muteSwitchEntityId !== null ||
        kind.sleepModeEntityId !== null ||
        Boolean(kind.ttsActionId) ||
        Boolean(kind.directiveActionId) ||
        Boolean(kind.playMusicButtonId) ||
        Boolean(kind.stopAlarmButtonId) ||
        Boolean(kind.playback && (kind.playback.canPlayPause || kind.playback.canSeek || kind.playback.canSkipTrack))
      );
    case "tv":
      return (
        kind.powerWritable !== false ||
        kind.volumeWritable ||
        Boolean(kind.muteSwitchEntityId) ||
        kind.availableSources.length > 0
      );
    case "humidifier":
      return (
        kind.powerWritable ||
        kind.humidityWritable ||
        (kind.modeWritable && kind.availableModes.length > 0)
      );
    case "appliance":
      return (
        kind.powerWritable ||
        kind.modeWritable ||
        kind.temperatureWritable ||
        kind.fanLevel?.writable === true ||
        kind.light?.writable === true ||
        kind.startAction !== null ||
        kind.pauseAction !== null ||
        kind.stopAction !== null
      );
    case "generic":
      return !kind.isReadOnly;
    case "sensor":
      return false;
    default: {
      const _exhaustive: never = kind;
      return _exhaustive;
    }
  }
}

/**
 * Whether a card opens a detail drawer, mirroring MijiaCore.SmartDevice.hasDetailDrawer plus the
 * facet rule of HomeStore.hasDetailDrawer(for:). A card opens only when the drawer has something
 * to show: an empty drawer is a dead tap (§16).
 */
export function hasDetailDrawer(device: SmartDevice, facets: readonly FacetControl[] = []): boolean {
  if (facets.length > 0) return true;
  const kind = device.kind;
  switch (kind.kind) {
    case "light":
      return (
        kind.brightnessWritable !== false ||
        kind.colorWritable !== false ||
        kind.availableEffects.length > 0
      );
    case "climate": {
      // Mirrors the drawer's rows: the temperature stepper, a mode pill the renderer keeps
      // (it drops "off"), fan-speed pills, and swing-mode pills.
      const showsModes =
        kind.availableModes.some((mode) => mode !== "off") ||
        (!kind.entityId.startsWith("miot:") && kind.powerWritable !== false);
      return (
        kind.temperatureWritable !== false ||
        showsModes ||
        kind.availableFanModes.length > 0 ||
        (kind.availableSwingModes?.length ?? 0) > 0
      );
    }
    case "fan": {
      const hasReadings =
        kind.pm25Density != null ||
        kind.airQuality != null ||
        kind.temperature != null ||
        kind.humidity != null ||
        kind.filterLifePercent != null;
      const speed = kind.speedWritable !== false && kind.percentage !== null;
      const swing = kind.swingWritable !== false && kind.isOscillating !== null;
      return speed || swing || kind.availablePresetModes.length > 0 || hasReadings;
    }
    case "camera":
      return (
        kind.powerWritable !== false ||
        kind.availableNightShots.length > 0 ||
        kind.motionDetectionEntityId !== null
      );
    case "vacuum":
      return kind.actionsWritable !== false;
    case "speaker":
      return (
        kind.volumeWritable ||
        kind.muteSwitchEntityId !== null ||
        kind.sleepModeEntityId !== null ||
        Boolean(kind.ttsActionId) ||
        Boolean(kind.directiveActionId) ||
        Boolean(kind.playMusicButtonId) ||
        Boolean(kind.stopAlarmButtonId) ||
        Boolean(kind.playback)
      );
    case "tv":
      return (
        kind.volumeWritable ||
        Boolean(kind.muteSwitchEntityId) ||
        kind.availableSources.length > 0 ||
        Boolean(kind.playback) ||
        kind.supportsRemotePad === true
      );
    case "humidifier":
      return (
        kind.humidityWritable ||
        (kind.modeWritable && kind.availableModes.length > 0) ||
        (kind.currentHumidity !== null && Number.isFinite(kind.currentHumidity) && Number.isSafeInteger(Math.round(kind.currentHumidity)))
      );
    case "fridge":
      return true;
    case "appliance":
      // Line by line with `renderPrimaryDrawer`'s appliance rows: an empty mode list, a writable
      // fan level without options, or humidity on an appliance that is not a room reading draws
      // nothing, so they must not advertise a drawer.
      return (
        (kind.temperatureWritable && kind.targetTemperature !== null) ||
        (kind.modeWritable && kind.availableModes.length > 0) ||
        (kind.fanLevel?.writable === true && kind.fanLevel.options.length > 0) ||
        kind.light?.writable === true ||
        (kind.roomReading && kind.currentHumidity !== null) ||
        Boolean(kind.statusText) ||
        Boolean(kind.faultText) ||
        kind.remainingMinutes !== null ||
        kind.startAction !== null ||
        kind.pauseAction !== null ||
        kind.stopAction !== null
      );
    case "sensor":
      return false;
    case "plug": {
      const hasWatts = kind.powerWatts !== null && Number.isFinite(kind.powerWatts);
      const hasEnergy =
        kind.energyKwh !== undefined &&
        kind.energyKwh !== null &&
        Number.isFinite(kind.energyKwh) &&
        kind.energyKwh >= 0;
      return hasWatts || hasEnergy || kind.childLockEntityId !== null;
    }
    case "cover":
      return (
        kind.positionWritable ||
        kind.openDescription !== null ||
        kind.closeDescription !== null ||
        kind.pauseDescription !== null ||
        kind.batteryPercent !== null ||
        Boolean(kind.faultText)
      );
    case "generic":
      return (kind.alerts?.length ?? 0) > 0;
    default: {
      const _exhaustive: never = kind;
      return _exhaustive;
    }
  }
}

/**
 * Whether `device` can be configured to participate in 全关, mirroring macOS
 * `HomeStore.canConfigureAllOff` / `allOffChange` (`HomeStore+Undo.swift`).
 * TVs, speakers, fridges, sensors, covers, cameras, and generic devices never join 全关.
 */
export function canConfigureAllOff(device: SmartDevice): boolean {
  switch (device.kind.kind) {
    case "light":
    case "climate":
    case "fan":
    case "plug":
    case "vacuum":
    case "humidifier":
    case "appliance":
      return deviceCanTogglePower(device);
    case "tv":
    case "speaker":
    case "fridge":
    case "sensor":
    case "cover":
    case "camera":
    case "generic":
      return false;
    default: {
      const _exhaustive: never = device.kind;
      return _exhaustive;
    }
  }
}

export function joinsAllOffByDefault(device: SmartDevice): boolean {
  if (!canConfigureAllOff(device)) return false;
  switch (device.kind.kind) {
    case "light":
    case "climate":
    case "fan":
    case "humidifier":
      return true;
    case "appliance":
      return device.kind.entityId.startsWith("humidifier.");
    case "plug":
    case "vacuum":
      return false;
    default:
      return false;
  }
}

export function joinsAllOff(device: SmartDevice, overrides: Readonly<Record<string, boolean>>): boolean {
  if (!canConfigureAllOff(device)) return false;
  return overrides[device.id] ?? joinsAllOffByDefault(device);
}

/**
 * A card kept on screen after its source went away. Stale alone is not enough: with several Xiaomi
 * accounts and no dual source, a throttled account's devices are stale but online and still writable.
 */
export function isRetainedOffline(device: SmartDevice): boolean {
  return device.telemetryStale === true && !device.isOnline;
}

/**
 * Whether `device` counts as actively on for 全关, matching macOS `SmartDevice.isActiveOn`
 * (`Models.swift`): offline devices and climate cards in `"off"` mode are excluded even if `isOn` is true.
 */
function isActiveForAllOff(device: SmartDevice): boolean {
  if (!device.isOnline) return false;
  if (device.kind.kind === "climate") {
    return device.kind.isOn && device.kind.hvacMode !== "off";
  }
  return isDeviceActiveOn(device);
}

/** What 全关 turns off: the devices on screen that are on and take part in 全关. */
export function allOffTargets(
  visible: readonly SmartDevice[],
  overrides: Readonly<Record<string, boolean>>
): SmartDevice[] {
  return visible.filter(
    (d) =>
      isActiveForAllOff(d) &&
      joinsAllOff(d, overrides),
  );
}

export function isDeviceActiveOn(device: SmartDevice): boolean {
  switch (device.kind.kind) {
    case "light":
    case "climate":
    case "fan":
    case "plug":
    case "camera":
      return device.kind.isOn;
    case "vacuum":
      // macOS `VacuumSpec.isCleaning` treats both "cleaning" and Home Assistant's "on" as running,
      // so a reported "on" docks instead of asking to start again.
      return device.kind.status === "cleaning" || device.kind.status === "on";
    case "cover":
      return (device.kind.positionPercent ?? 0) > 0;
    case "speaker":
      return device.kind.state === "playing";
    case "tv":
      return device.kind.state !== "off" && device.kind.state !== "standby";
    case "humidifier":
    case "appliance":
    case "generic":
      return device.kind.isOn;
    case "fridge":
    case "sensor":
      return false;
    default: {
      const _exhaustive: never = device.kind;
      return _exhaustive;
    }
  }
}

/** GLOSSARY ActiveDevice: an open cover is not switched on, so it stays out of counts and summaries. */
export function isActiveDevice(device: SmartDevice): boolean {
  return !isRetainedOffline(device) && device.kind.kind !== "cover" && isDeviceActiveOn(device);
}

/**
 * Total home power in Watts, matching macOS `HomeStore.totalPowerWatts` (`HomeStore+Metrics.swift:17`):
 * only online, switched-on plugs that count toward total power (`countsInTotalPower !== false`)
 * with a positive `powerWatts` reading are summed.
 */
export function computeTotalPowerWatts(devices: readonly SmartDevice[]): number {
  let watts = 0;
  for (const d of devices) {
    if (
      d.isOnline &&
      d.kind.kind === "plug" &&
      d.kind.isOn &&
      d.kind.countsInTotalPower !== false &&
      d.kind.powerWatts !== null &&
      Number.isFinite(d.kind.powerWatts) &&
      d.kind.powerWatts > 0
    ) {
      watts += d.kind.powerWatts;
    }
  }
  return watts;
}

/**
 * Whether a card may present its lit active highlight, matching macOS `HomeStore.presentsAsActive`
 * (`DeviceReadout.swift:45-48`): a stale cloud snapshot or an offline device never claims to be on.
 */
export function devicePresentsAsActive(device: SmartDevice, valuesAreStale = false): boolean {
  if (valuesAreStale || !device.isOnline) return false;
  return isDeviceActiveOn(device);
}

/** Dedicated sensors sort ahead of air purifiers and AC return-air thermistors (#103). */
export function environmentReadingPriority(kind: DeviceKind): number {
  switch (kind.kind) {
    case "sensor":
      return 0;
    case "fan":
    case "humidifier":
      return 1;
    case "climate":
      return 2;
    default:
      return 3;
  }
}

/**
 * Ambient temperature / humidity reading exposed by this device for the status strip and menu bar (#103).
 * Offline devices or devices without a live reading are excluded.
 */
export function deviceEnvironmentReading(device: SmartDevice): EnvironmentReading | null {
  if (!device.isOnline) return null;
  switch (device.kind.kind) {
    case "sensor": {
      if (device.kind.temperature === null && device.kind.humidity === null) return null;
      const stripped = device.name.replace("温湿度计", "").replace(t("温湿度计"), "").trim();
      return {
        id: device.id,
        label: stripped || device.roomName,
        roomName: device.roomName,
        temperature: device.kind.temperature,
        humidity: device.kind.humidity,
        battery: device.kind.battery,
      };
    }
    case "fan": {
      const temperature = device.kind.temperature ?? null;
      const humidity = device.kind.humidity ?? null;
      if (temperature === null && humidity === null) return null;
      const trimmed = device.name.trim();
      return {
        id: device.id,
        label: trimmed || device.roomName,
        roomName: device.roomName,
        temperature,
        humidity,
        battery: null,
      };
    }
    case "climate": {
      if (device.kind.currentTemperature === null) return null;
      const trimmed = device.name.trim();
      return {
        id: device.id,
        label: trimmed || device.roomName,
        roomName: device.roomName,
        temperature: device.kind.currentTemperature,
        humidity: null,
        battery: null,
      };
    }
    case "humidifier": {
      const h = device.kind.currentHumidity;
      if (h === null || !Number.isFinite(h) || !Number.isSafeInteger(Math.round(h))) return null;
      return { id: device.id, label: device.name.trim() || device.roomName, roomName: device.roomName, temperature: null, humidity: h, battery: null };
    }
    case "appliance": {
      const { roomReading, currentTemperature, currentHumidity } = device.kind;
      if (!roomReading || (currentTemperature === null && currentHumidity === null)) return null;
      const trimmed = device.name.trim();
      return {
        id: device.id,
        label: trimmed || device.roomName,
        roomName: device.roomName,
        temperature: currentTemperature,
        humidity: currentHumidity,
        battery: null,
      };
    }
    default:
      return null;
  }
}

export function localizeNightShot(mode: string): string {
  switch (mode.trim().toLowerCase()) {
    case "off":
    case "close":
      return t("夜视关");
    case "on":
    case "open":
      return t("夜视开");
    case "auto":
    case "automatic":
      return t("自动夜视");
    case "auto full color":
    case "smart full color":
    case "auto smart full color":
      return t("智能全彩");
    case "on full color":
    case "full color":
      return t("全彩夜视");
    default:
      return mode;
  }
}

export function localizeFanPreset(mode: string): string {
  switch (mode.trim().toLowerCase()) {
    case "auto":
    case "automatic":
      return t("自动");
    case "sleep":
      return t("睡眠");
    case "smart":
      return t("智能");
    case "clothes drying":
      return t("干衣");
    case "favorite":
    case "favourite":
      return t("最爱");
    case "manual":
    case "none":
      return t("手动");
    case "silent":
      return t("静音");
    default:
      return mode;
  }
}

export function localizeFridgeMode(mode: string): string {
  switch (mode.trim().toLowerCase()) {
    case "none":
    case "manual":
      return t("手动");
    case "smart":
    case "auto":
      return t("智能");
    case "holiday":
      return t("假日");
    case "quick cooling":
    case "super cool":
      return t("速冷");
    case "quick frozen":
    case "super freeze":
      return t("速冻");
    default:
      return mode;
  }
}

/** The HVAC modes the card offers; mirrors macOS `SmartDevice.localizeHVACMode` for prompts. */
export function localizeHvacMode(mode: string): string {
  switch (mode.trim().toLowerCase()) {
    case "cool":
      return t("制冷");
    case "heat":
      return t("制热");
    case "dry":
      return t("除湿");
    case "fan_only":
      return t("送风");
    case "auto":
      return t("自动");
    case "off":
      return t("已关闭");
    default:
      return mode;
  }
}

/** One air-quality grade; mirrors macOS `AirQualityLevel`, pinned by Tests/Fixtures/air_quality_golden.json. */
type AirQualityLevel = "excellent" | "good" | "moderate" | "poor" | "heavy" | "hazardous";

const AIR_QUALITY_LABEL: Record<AirQualityLevel, string> = {
  excellent: "优",
  good: "良",
  moderate: "轻度污染",
  poor: "中度污染",
  heavy: "重度污染",
  hazardous: "严重污染",
};

function airQualityFromRaw(raw: string): AirQualityLevel | null {
  const trimmed = raw.trim();
  switch (trimmed.toLowerCase()) {
    case "excellent":
    case "空气优":
    case "优":
      return "excellent";
    case "good":
    case "空气良":
    case "良":
      return "good";
    case "moderate":
    case "轻度污染":
      return "moderate";
    case "poor":
    case "中度污染":
      return "poor";
    case "heavy pollution":
    case "heavy":
    case "重度污染":
      return "heavy";
    case "hazardous":
    case "严重污染":
      return "hazardous";
    default: {
      if (!/^[+-]?(?:\d+\.?\d*|\.\d+)$/.test(trimmed)) return null;
      const parsed = Number(trimmed);
      if (!Number.isFinite(parsed) || parsed < 0 || !Number.isSafeInteger(Math.round(parsed))) return null;
      const aqi = Math.round(parsed);
      if (aqi <= 50) return "excellent";
      if (aqi <= 100) return "good";
      if (aqi <= 150) return "moderate";
      if (aqi <= 200) return "poor";
      if (aqi <= 300) return "heavy";
      return "hazardous";
    }
  }
}

function airQualityFromPm25(pm25: number): AirQualityLevel {
  if (pm25 <= 35) return "excellent";
  if (pm25 <= 75) return "good";
  if (pm25 <= 115) return "moderate";
  if (pm25 <= 150) return "poor";
  if (pm25 <= 250) return "heavy";
  return "hazardous";
}

export function localizeAirQuality(raw: string | null | undefined, pm25?: number | null): string | null {
  if (raw && raw.trim() !== "") {
    const level = airQualityFromRaw(raw);
    return level ? t(AIR_QUALITY_LABEL[level]) : raw;
  }
  if (pm25 === undefined || pm25 === null) return null;
  return t(AIR_QUALITY_LABEL[airQualityFromPm25(pm25)]);
}

export type DeviceReadout = "live" | "waiting" | "possiblyStale";

export function deviceReadout(isWaiting: boolean, valuesAreStale: boolean): DeviceReadout {
  if (isWaiting) return "waiting";
  if (valuesAreStale) return "possiblyStale";
  return "live";
}

/** MIoT `on` is a bool on some devices and 0/1 on others. Anything else is not a power reading. */
export function readMiotPower(value: unknown): boolean | null {
  if (typeof value === "boolean") return value;
  if (typeof value === "number" && (value === 0 || value === 1)) return value === 1;
  return null;
}

export function deviceStatusSummary(device: SmartDevice): string {
  if (!device.isOnline) return t("离线");
  const k = device.kind;
  switch (k.kind) {
    case "light": {
      if (!k.isOn) return t("已关闭");
      const parts: string[] = [t("已开启")];
      if (k.currentEffect) {
        const effect = k.currentEffect.toLowerCase();
        parts.push(
          effect === "night" ? t("月光") : effect === "day" ? t("日光") : k.currentEffect
        );
      }
      if (k.brightnessPercent !== null) parts.push(`${k.brightnessPercent}%`);
      if (k.colorTempKelvin !== null) parts.push(`${k.colorTempKelvin}K`);
      return parts.join(" · ");
    }
    case "climate": {
      const modeMap: Record<string, string> = {
        cool: t("制冷"),
        heat: t("制热"),
        dry: t("除湿"),
        fan_only: t("送风"),
        auto: t("自动"),
        off: t("已关闭"),
      };
      if (!k.isOn || k.hvacMode === "off") {
        return k.currentTemperature !== null
          ? t("已关闭 · 室温 {temp}", { temp: formatTemperature(k.currentTemperature) })
          : t("已关闭");
      }
      const modeLabel = modeMap[k.hvacMode] ?? k.hvacMode;
      const roomPart = k.currentTemperature !== null
        ? ` · ${t("室温 {temp}", { temp: formatTemperature(k.currentTemperature) })}`
        : "";
      return `${modeLabel} ${formatTemperature(k.targetTemperature)}${roomPart}`;
    }
    case "fan": {
      const envParts: string[] = [];
      if (k.pm25Density !== undefined && k.pm25Density !== null) {
        const aq = localizeAirQuality(k.airQuality, k.pm25Density);
        envParts.push(aq ? `PM2.5 ${k.pm25Density} ${aq}` : `PM2.5 ${k.pm25Density}`);
      } else if (k.airQuality) {
        const aq = localizeAirQuality(k.airQuality, null);
        if (aq) envParts.push(aq);
      }
      if (k.temperature !== undefined && k.temperature !== null && k.humidity !== undefined && k.humidity !== null) {
        envParts.push(`${formatTemperature(k.temperature, undefined, 0)} ${Math.round(k.humidity)}%`);
      } else if (k.temperature !== undefined && k.temperature !== null) {
        envParts.push(formatTemperature(k.temperature, undefined, 1));
      } else if (k.humidity !== undefined && k.humidity !== null) {
        envParts.push(`${Math.round(k.humidity)}%`);
      }
      if (!k.isOn) {
        return envParts.length > 0 ? [t("已关闭"), ...envParts].join(" · ") : t("已关闭");
      }
      const parts: string[] = [t("运行中")];
      if (k.presetMode) parts.push(localizeFanPreset(k.presetMode));
      if (k.percentage !== null) parts.push(`${k.percentage}%`);
      if (k.isOscillating) parts.push(t("摇头"));
      parts.push(...envParts);
      return parts.join(" · ");
    }
    case "plug": {
      if (!k.isOn) return t("已断电");
      return k.powerWatts !== null ? t("供电中 · {watts}W", { watts: k.powerWatts.toFixed(1) }) : t("供电中");
    }
    case "fridge": {
      if (k.fridgeCurrentTemp === null && k.freezerCurrentTemp === null) {
        const cStr =
          k.fridgeTargetPresent !== false
            ? `${t("冷藏")} ${formatTemperature(k.fridgeTargetTemp)}`
            : t("冷藏 --");
        const fStr =
          k.freezerTargetPresent !== false
            ? `${t("冷冻")} ${formatTemperature(k.freezerTargetTemp)}`
            : t("冷冻 --");
        const mStr = localizeFridgeMode(k.currentMode);
        return mStr ? `${mStr} · ${cStr} · ${fStr}` : `${cStr} · ${fStr}`;
      }
      const cStr =
        k.fridgeCurrentTemp !== null
          ? `${t("冷藏")} ${formatTemperature(k.fridgeCurrentTemp)}`
          : t("冷藏 --");
      const fStr =
        k.freezerCurrentTemp !== null
          ? `${t("冷冻")} ${formatTemperature(k.freezerCurrentTemp)}`
          : t("冷冻 --");
      return `${cStr} · ${fStr}`;
    }
    case "vacuum": {
      const map: Record<string, string> = {
        cleaning: t("清扫中"),
        paused: t("已暂停"),
        returning: t("回充中"),
        docked: t("充电座待命"),
        idle: t("待命"),
      };
      const base = map[k.status] ?? k.status;
      return k.battery !== null ? `${base} · ${k.battery}%` : base;
    }
    case "camera": {
      if (!k.isOn) return t("休眠中 · 点击唤醒");
      const parts: string[] = [t("监控中")];
      if (k.nightShot) parts.push(localizeNightShot(k.nightShot));
      if (k.isMotionDetectionOn) parts.push(t("侦测开"));
      if (cameraSupportsLiveView(k)) parts.push(t("点击看画面"));
      return parts.join(" · ");
    }
    case "sensor": {
      const parts: string[] = [];
      if (k.temperature !== null) parts.push(formatTemperature(k.temperature, undefined, 1));
      if (k.humidity !== null) parts.push(`${Math.round(k.humidity)}%`);
      if (parts.length > 0) return parts.join(" · ");
      if (k.statusText) {
        const label = t(k.statusText);
        return k.battery !== null ? `${label} · ${t("电量")} ${k.battery}%` : label;
      }
      return t("在线");
    }
    case "cover": {
      if (k.faultText) return k.faultText;
      if (k.positionPercent === null) return t("可控制");
      if (k.positionPercent <= 0) return t("已关上");
      if (k.positionPercent >= 100) return t("已打开");
      return t("开 {percent}%", { percent: k.positionPercent });
    }
    case "speaker": {
      const play = k.state === "playing" ? t("播放中") : t("待机");
      if (k.isMuted) return `${play} · ${t("已静音")}`;
      if (k.volumePresent === false) return play;
      return `${play} · ${t("音量 {percent}%", { percent: k.volumePercent })}`;
    }
    case "tv": {
      if (k.state === "off" || k.state === "standby") return t("待机");
      const src = k.currentSource?.trim() ?? "";
      if (k.isMuted) {
        return src ? `${src} · ${t("已静音")}` : t("已静音");
      }
      if (src) {
        return k.volumePresent === false ? src : `${src} · ${k.volumePercent}%`;
      }
      return k.volumePresent === false ? t("已开启") : t("音量 {percent}%", { percent: k.volumePercent });
    }
    case "humidifier": {
      const roundedCur =
        k.currentHumidity !== null && Number.isFinite(k.currentHumidity)
          ? Math.round(k.currentHumidity)
          : null;
      const cur = roundedCur !== null && Number.isSafeInteger(roundedCur) ? roundedCur : null;
      if (!k.isOn) {
        return cur !== null ? `${t("已关闭")} · ${cur}%` : t("已关闭");
      }
      const parts: string[] = [];
      if (cur !== null) parts.push(`${cur}%`);
      if (k.targetHumidity !== null) {
        parts.push(t("目标 {percent}%", { percent: k.targetHumidity }));
      }
      if (k.currentMode) parts.push(localizeApplianceMode(k.currentMode));
      return parts.length > 0 ? parts.join(" · ") : t("已开启");
    }
    case "appliance": {
      const parts: string[] = [];
      if (k.currentTemperature !== null) parts.push(formatTemperature(k.currentTemperature, undefined, 1));
      if (k.targetTemperature !== null) {
        parts.push(t("目标 {temp}", { temp: formatTemperature(k.targetTemperature) }));
      }
      if (k.currentMode) parts.push(localizeApplianceMode(k.currentMode));
      if (k.fanLevel?.current) parts.push(localizeApplianceFanLevel(k.fanLevel.current));
      if (k.statusText) parts.push(localizeApplianceStatus(k.statusText));
      if (k.remainingMinutes !== null) parts.push(t("剩余 {minutes} 分", { minutes: k.remainingMinutes }));
      if (k.faultText) parts.push(applianceFaultSubtitle(k.faultText));
      if (parts.length > 0) return parts.join(" · ");
      return k.isOn ? t("运行中") : t("已关闭");
    }
    case "generic": {
      const readings = [...(k.alerts ?? []), ...k.readouts].join(" · ");
      if (readings) return readings;
      if (k.isReadOnly) return t("只读 · {type}", { type: k.typeTitle });
      return k.typeTitle;
    }
    default: {
      const _exhaustive: never = k;
      return _exhaustive;
    }
  }
}

interface FaultNotice {
  readonly message: string;
  readonly copyText: string;
}

function normalizeMiotText(raw: string): string {
  return raw
    .toLowerCase()
    .replace(/-/g, " ")
    .trim()
    .split(/\s+/)
    .filter(Boolean)
    .join(" ");
}

const MIOT_PROGRAMMES: Readonly<Record<string, string>> = {
  mix: "混合",
  "quick wash": "快速洗",
  "delicate wash": "轻柔洗",
  "heavy wash": "大件洗",
  "rinse spin": "漂加脱",
  spin: "单脱水",
  intensive: "强力",
  "baby care": "婴童",
  "drum clean": "筒清洁",
  wool: "羊毛",
  "down coat": "羽绒",
  cotton: "棉麻",
  synthetic: "化纤",
  underwear: "内衣",
  jacket: "冲锋衣",
  smart: "智能",
  sportswear: "运动服",
  "new clothes wash": "新衣洗",
  silk: "真丝",
  jeans: "牛仔服",
  "pleased wash": "随心洗",
  turban: "头巾",
  "user define": "自定义",
  bedding: "被子",
  shirt: "衬衣",
  rinse: "漂洗",
  day: "白天",
  night: "夜晚",
  "night light": "夜灯",
  auto: "自动",
  sleep: "睡眠",
  favorite: "最爱",
  favourite: "最爱",
  silent: "静音",
  strong: "强力",
};

export const PROGRAMME_KEYS: readonly string[] = Object.keys(MIOT_PROGRAMMES).sort();

/**
 * MIoT value-list display text (`MiotValueText.display`): English passes through;
 * Simplified and Traditional Chinese translate known programmes and `LevelN`.
 */
export function displayMiotValue(raw: string): string {
  const trimmed = raw.trim();
  if (!trimmed || currentLanguage() === "en") return trimmed;
  const key = normalizeMiotText(trimmed);
  const hansKey = MIOT_PROGRAMMES[key];
  if (hansKey) return t(hansKey);
  const levelMatch = /^level\s*(\d+)$/.exec(key);
  if (levelMatch?.[1]) {
    return t("{level} 档", { level: Number(levelMatch[1]) });
  }
  return trimmed;
}

const MIOT_FAULTS: Readonly<Record<string, { readonly hansKey: string; readonly code?: string }>> = {
  "dehydration fault": { hansKey: "衣物分布不平衡", code: "E3" },
  "door lock malfunction": { hansKey: "门未关好", code: "E2" },
  "motor driver board communication malfunction": { hansKey: "电脑板通讯异常", code: "FC2" },
  "overflow malfunction": { hansKey: "水位过高", code: "E6" },
  "water level sensor malfunction": { hansKey: "水位异常", code: "F1" },
  "water temperature sensor malfunction": { hansKey: "水温异常", code: "E8" },
  "water weating tube malfunction": { hansKey: "洗涤加热管异常", code: "E7" },
  aquastopoccured: { hansKey: "防漏水系统已激活" },
  containerfull: { hansKey: "冷凝水盒已满" },
  doornotlock: { hansKey: "门锁无法使用" },
  errors: { hansKey: "家电故障" },
  "excessive vibration": { hansKey: "整机震动过大" },
  "fan fault": { hansKey: "风机故障" },
  faults: { hansKey: "出现异常" },
  "light panel fault": { hansKey: "灯板开合故障" },
  lintfilter: { hansKey: "绒毛收集器已满" },
  "low power": { hansKey: "低电量" },
  "abnormal voltage": { hansKey: "电源电压异常" },
  "power error": { hansKey: "电源故障" },
  "temp humidity sensor fault": { hansKey: "温湿度传感器故障" },
  "the pump is short circuited or disconnected": { hansKey: "水泵短路或断路" },
  "uneven load": { hansKey: "衣物分布不均" },
  "motor fault": { hansKey: "电机故障" },
  "water draining malfunction": { hansKey: "排水故障" },
  "water intake malfunction": { hansKey: "进水故障" },
  "encounter obstacles": { hansKey: "遇阻" },
  overweight: { hansKey: "超重" },
};

export const FAULT_KEYS: readonly string[] = Object.keys(MIOT_FAULTS).sort();

function bareFaultCode(text: string): string | null {
  if (!text) return null;
  if (/^\d+$/.test(text) || /^[A-Za-z]{1,4}\d{1,4}$/.test(text)) return text;
  return null;
}

/**
 * Structured fault notice for the appliance fault banner + copy button (`MiotValueText.faultNotice`).
 */
export function applianceFaultNotice(raw: string): FaultNotice {
  const text = raw.trim();
  const code = bareFaultCode(text);
  if (code) {
    return {
      message: t("设备上报故障代码 {code}，请查看说明书或米家 App", { code }),
      copyText: code,
    };
  }
  const phrase = MIOT_FAULTS[normalizeMiotText(text)];
  if (phrase) {
    if (currentLanguage() === "en") {
      return phrase.code
        ? { message: `Fault ${phrase.code} · ${text}`, copyText: phrase.code }
        : { message: `Fault · ${text}`, copyText: text };
    }
    const detail = t(phrase.hansKey);
    return phrase.code
      ? { message: t("故障 {code} · {detail}", { code: phrase.code, detail }), copyText: phrase.code }
      : { message: t("故障 · {detail}", { detail }), copyText: text };
  }
  return {
    message: t("设备上报故障「{text}」，请查看说明书或米家 App", { text }),
    copyText: text,
  };
}

function applianceFaultSubtitle(raw: string): string {
  const text = raw.trim();
  if (MIOT_FAULTS[normalizeMiotText(text)]) {
    return applianceFaultNotice(text).message;
  }
  return t("故障 {fault}", { fault: text });
}

/** Localizes an appliance `statusText` across cached Chinese snapshots and raw MIoT/HA status words. */
export function localizeApplianceStatus(status: string): string {
  const trimmed = status.trim();
  if (!trimmed) return "";
  if (catalogEntry(trimmed)) return t(trimmed);
  switch (normalizeMiotText(trimmed)) {
    case "washing": return t("洗涤中");
    case "rinsing": return t("漂洗中");
    case "spinning": return t("脱水中");
    case "draining": return t("排水中");
    case "drying": return t("烘干中");
    case "prewash": case "prewashing": return t("预洗中");
    case "soaking": return t("浸泡中");
    case "weighing": return t("称重中");
    case "sterilizing": case "sterilization": return t("除菌中");
    case "paused": case "pause": return t("已暂停");
    case "completed": case "complete": case "finished": case "done": return t("已完成");
    case "scheduled": case "reservation": case "delay": case "delayed": return t("预约中");
    case "keep warm": case "warming": case "insulation": return t("保温中");
    case "preheat": case "preheating": return t("预热中");
    case "cleaning": return t("清洗中");
    case "bathing": return t("洗浴中");
    case "running": case "busy": return t("运行中");
    case "working": return t("工作中");
    case "standby": case "idle": case "ready": return t("待机");
    default: return localizeApplianceMode(trimmed);
  }
}

/** An appliance programme word; a word this table does not know delegates to `displayMiotValue`. */
export function localizeApplianceMode(mode: string): string {
  const trimmed = mode.trim();
  switch (trimmed.toLowerCase()) {
    case "standard": case "normal": case "标准": return t("标准");
    case "energy1": case "eco": case "节能": return t("节能①");
    case "energy2": return t("节能②");
    case "quick": case "fast": case "快速": return t("快速");
    case "electricheating": case "electric heating": case "电加热": return t("电加热");
    case "auto": case "automatic": case "自动": return t("自动");
    case "sleep": case "睡眠": return t("睡眠");
    case "strong": case "high": case "强力": case "强": return t("强力");
    case "baby": case "婴儿": return t("婴儿");
    case "manual": case "手动": return t("手动");
    case "off": case "关闭": return t("关闭");
    case "idle": case "待机": return t("待机");
    case "working": case "工作中": return t("工作中");
    case "shower": case "bath": case "洗浴": case "沐浴": return t("洗浴");
    case "dry": case "dryer": case "干燥": return t("干燥");
    case "defog": case "除雾": return t("除雾");
    case "quick defog": case "快速除雾": return t("快速除雾");
    case "heat": return t("弱暖");
    case "quick heat": return t("强暖");
    case "ventilate": case "ventilation": case "换气": return t("换气");
    case "fan": case "blow": case "吹风": return t("吹风");
    case "cool": case "凉风": return t("凉风");
    case "deodorize": case "除味": return t("除味");
    case "other": case "其他": return t("其他");
    default: return catalogEntry(trimmed) ? t(trimmed) : displayMiotValue(mode);
  }
}

/** A hood's `fan-level` list uses `Level1…Level10` or `Low`/`High`/`Stir Fry`. */
export function localizeApplianceFanLevel(level: string): string {
  const trimmed = level.trim();
  switch (trimmed.toLowerCase()) {
    case "low": case "低速": return t("低速");
    case "mid": case "middle": case "中速": return t("中速");
    case "high": case "高速": return t("高速");
    case "stir fry": case "stir-fry": case "爆炒": return t("爆炒");
    default: {
      const match = /^level\s*([0-9]+)$/i.exec(trimmed);
      return match?.[1] ? t("{level}档", { level: match[1] }) : trimmed;
    }
  }
}

/**
 * Whether choosing this mode starts heating from standby (macOS `ApplianceSpec.modeStartsHeating`).
 * Idle/off/standby modes do not, so picking one from standby needs no confirmation (#4).
 */
export function applianceModeStartsHeating(mode: string): boolean {
  const normalized = mode.trim().toLowerCase();
  const idleWords = [
    "idle", "off", "standby", "close", "closed", "none", "fan", "ventilate", "ventilation",
    "blow", "cool", "吹风", "换气", "凉风", "待机", "关闭", "无",
  ];
  return !idleWords.some((word) => normalized.includes(word));
}

export function localizeSwingMode(mode: string): string {
  switch (mode.trim().toLowerCase()) {
    case "off": case "none": case "fixed": case "关闭": return t("关闭");
    case "on": case "开启": return t("开启");
    case "vertical": case "up_down": case "上下": return t("上下扫风");
    case "horizontal": case "left_right": case "左右": return t("左右扫风");
    case "both": case "all": case "立体": return t("立体扫风");
    case "auto": case "自动": return t("自动");
    default: return mode;
  }
}
