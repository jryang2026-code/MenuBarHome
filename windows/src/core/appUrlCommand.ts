import {
  IntentValidator,
  ManualControlPolicy,
  normalizeSceneName,
} from "./assistant.js";
import { inverseCommands, mergeInverseCommands } from "./commandEffects.js";
import { runTrackedDevicePresetCommands } from "./optimisticLock.js";
import {
  deviceCanTogglePower,
  isDeviceActiveOn,
  type DeviceCommand,
  type DeviceIntent,
  type HomeScene,
  type SmartDevice,
} from "./models.js";
import {
  quickActionTitle,
  trText,
} from "./quickActions.js";
import { formatTemperature } from "./temperature.js";
import { evaluateDisabledDeviceUrlGate, evaluateDisabledSceneUrlGate } from "./miAccountControl.js";
import { tr3 } from "./safetyAndHealth.js";

export type AppURLCommand =
  | { readonly kind: "toggle"; readonly deviceId: string }
  | { readonly kind: "scene"; readonly name: string }
  | { readonly kind: "power"; readonly deviceId: string; readonly isOn: boolean }
  | { readonly kind: "brightness"; readonly deviceId: string; readonly percent: number }
  | { readonly kind: "colorTemp"; readonly deviceId: string; readonly kelvin: number }
  | { readonly kind: "temperature"; readonly deviceId: string; readonly celsius: number }
  | { readonly kind: "fan"; readonly deviceId: string; readonly percent: number | null; readonly preset: string | null }
  | { readonly kind: "coverPosition"; readonly deviceId: string; readonly percent: number }
  | { readonly kind: "volume"; readonly deviceId: string; readonly percent: number }
  | { readonly kind: "mute"; readonly deviceId: string; readonly isMuted: boolean }
  | { readonly kind: "mediaPlayPause"; readonly deviceId: string }
  | { readonly kind: "focus"; readonly deviceId: string };

export function appURLCommandControlsDevice(command: AppURLCommand): boolean {
  return command.kind !== "focus";
}

export type AppURLParseResult =
  | { readonly kind: "command"; readonly command: AppURLCommand }
  | { readonly kind: "retiredToken" }
  | { readonly kind: "invalid" };

export type BuiltInURLSceneId =
  | "lightsOff"
  | "softNightLight"
  | "climateSleepOff"
  | "allOff"
  | "undo";

export const BuiltInURLScene = {
  resolve(raw: string): BuiltInURLSceneId | null {
    const trimmed = raw.trim();
    if (!trimmed) return null;
    const stripped = trimmed.toLowerCase().startsWith("quick:")
      ? trimmed.slice("quick:".length).trim()
      : trimmed;
    switch (stripped.toLowerCase()) {
      case "lightsoff":
      case "lights_off":
      case "全屋关灯":
        return "lightsOff";
      case "softnightlight":
      case "soft_night_light":
      case "柔和夜灯":
        return "softNightLight";
      case "climatesleepoff":
      case "climate_sleep_off":
      case "关温控风扇":
      case "睡眠关空调":
        return "climateSleepOff";
      case "alloff":
      case "all_off":
      case "一键全关":
      case "全关":
        return "allOff";
      case "undo":
      case "撤销上一步":
      case "撤销":
        return "undo";
      default:
        return null;
    }
  },
  displayTitle(scene: BuiltInURLSceneId): string {
    switch (scene) {
      case "lightsOff":
      case "softNightLight":
      case "climateSleepOff":
        return quickActionTitle(scene);
      case "allOff":
        return trText("一键全关", "Turn All Off");
      case "undo":
        return trText("撤销上一步", "Undo Last Action");
    }
  },
} as const;

const TRUE_WORDS = new Set(["1", "true", "on", "yes"]);
const FALSE_WORDS = new Set(["0", "false", "off", "no"]);

function parseBooleanWord(raw: string | undefined): boolean | null {
  if (raw === undefined) return null;
  const word = raw.trim().toLowerCase();
  if (TRUE_WORDS.has(word)) return true;
  if (FALSE_WORDS.has(word)) return false;
  return null;
}

function parseStrictInt(raw: string | undefined, min: number, max: number): number | null {
  if (raw === undefined) return null;
  const trimmed = raw.trim();
  if (!/^[+-]?\d+$/.test(trimmed)) return null;
  const value = Number(trimmed);
  if (!Number.isSafeInteger(value) || value < min || value > max) return null;
  return Object.is(value, -0) ? 0 : value;
}

function parseStrictDecimal(raw: string | undefined, min: number, max: number): number | null {
  if (raw === undefined) return null;
  const trimmed = raw.trim();
  if (!/^[+-]?(?:\d+\.?\d*|\.\d+)$/.test(trimmed)) return null;
  const value = Number(trimmed);
  if (!Number.isFinite(value) || value < min || value > max) return null;
  return Object.is(value, -0) ? 0 : value;
}

function hasControlChars(value: string): boolean {
  return /[\x00-\x1f\x7f]/.test(value);
}

function parseRawQuery(rawQuery: string | undefined): Record<string, string> | null {
  const out: Record<string, string> = {};
  if (!rawQuery) return out;
  for (const part of rawQuery.split("&")) {
    if (!part) continue;
    const eqIndex = part.indexOf("=");
    if (eqIndex <= 0) continue;
    let key: string;
    let val: string;
    try {
      key = decodeURIComponent(part.slice(0, eqIndex)).trim().toLowerCase();
      val = decodeURIComponent(part.slice(eqIndex + 1)).trim();
    } catch {
      return null;
    }
    if (hasControlChars(key) || hasControlChars(val)) return null;
    if (!key || !val || Object.prototype.hasOwnProperty.call(out, key)) continue;
    out[key] = val;
  }
  return out;
}

function rawQueryHasToken(rawQuery: string | undefined): boolean {
  if (!rawQuery) return false;
  for (const part of rawQuery.split("&")) {
    if (!part) continue;
    const eqIndex = part.indexOf("=");
    const rawKey = eqIndex >= 0 ? part.slice(0, eqIndex) : part;
    let decodedKey = rawKey;
    try {
      decodedKey = decodeURIComponent(rawKey);
    } catch {
      // Keep rawKey so malformed escapes on other params never mask a token key.
    }
    if (decodedKey.trim().toLowerCase() === "token") return true;
  }
  return false;
}

export const AppURLParser = {
  scheme: "menumijia",
  /** Accepted as an exact synonym of `scheme` (#166). */
  aliasSchemes: ["menubarhome"] as readonly string[],
  maximumNameLength: 200,
  maximumURLLength: 4096,
  brightnessRange: [0, 100] as const,
  colorTempRange: [1000, 20000] as const,
  celsiusRange: [-30, 100] as const,

  parse(rawUrl: string): AppURLCommand | null {
    const result = this.parseResult(rawUrl);
    return result.kind === "command" ? result.command : null;
  },

  parseResult(rawUrl: string): AppURLParseResult {
    if (typeof rawUrl !== "string") return { kind: "invalid" };
    const trimmedUrl = rawUrl.trim();
    if (!trimmedUrl || trimmedUrl.length > this.maximumURLLength) return { kind: "invalid" };
    if (hasControlChars(trimmedUrl)) return { kind: "invalid" };

    const match = /^([a-zA-Z][a-zA-Z0-9+.-]*):(?:\/\/|\/)?([^?#]*)(?:\?([^#]*))?(?:#.*)?$/.exec(
      trimmedUrl,
    );
    if (!match) return { kind: "invalid" };
    const [, schemePart, rawRoute = "", rawQuery] = match;
    if (!schemePart) return { kind: "invalid" };
    const lowerScheme = schemePart.toLowerCase();
    if (lowerScheme !== this.scheme && !this.aliasSchemes.includes(lowerScheme)) return { kind: "invalid" };

    if (rawQueryHasToken(rawQuery)) return { kind: "retiredToken" };

    const strippedRoute = rawRoute.replace(/^\/+|\/+$/g, "");
    if (!strippedRoute || strippedRoute.includes("/")) return { kind: "invalid" };
    const route = strippedRoute.toLowerCase().replace(/[-_]/g, "");

    const query = parseRawQuery(rawQuery);
    if (!query) return { kind: "invalid" };

    let command: AppURLCommand;
    switch (route) {
      case "toggle": {
        const deviceId = query.device;
        if (!deviceId || deviceId.length > this.maximumNameLength) return { kind: "invalid" };
        command = { kind: "toggle", deviceId };
        break;
      }
      case "scene": {
        const name = query.name;
        if (!name || name.length > this.maximumNameLength) return { kind: "invalid" };
        command = { kind: "scene", name };
        break;
      }
      case "power": {
        const deviceId = query.device;
        const isOn = parseBooleanWord(query.on ?? query.state);
        if (!deviceId || deviceId.length > this.maximumNameLength || isOn === null) return { kind: "invalid" };
        command = { kind: "power", deviceId, isOn };
        break;
      }
      case "brightness": {
        const deviceId = query.device;
        const percent = parseStrictInt(
          query.percent,
          this.brightnessRange[0],
          this.brightnessRange[1],
        );
        if (!deviceId || deviceId.length > this.maximumNameLength || percent === null) return { kind: "invalid" };
        command = { kind: "brightness", deviceId, percent };
        break;
      }
      case "colortemp": {
        const deviceId = query.device;
        const kelvin = parseStrictInt(
          query.kelvin ?? query.value,
          this.colorTempRange[0],
          this.colorTempRange[1],
        );
        if (!deviceId || deviceId.length > this.maximumNameLength || kelvin === null) return { kind: "invalid" };
        command = { kind: "colorTemp", deviceId, kelvin };
        break;
      }
      case "temperature": {
        const deviceId = query.device;
        const celsius = parseStrictDecimal(
          query.celsius ?? query.value,
          this.celsiusRange[0],
          this.celsiusRange[1],
        );
        if (!deviceId || deviceId.length > this.maximumNameLength || celsius === null) return { kind: "invalid" };
        command = { kind: "temperature", deviceId, celsius };
        break;
      }
      case "fan": {
        const deviceId = query.device;
        if (!deviceId || deviceId.length > this.maximumNameLength) return { kind: "invalid" };
        const rawPercent = query.percent;
        const rawPreset = query.preset;
        const percent = parseStrictInt(rawPercent, 1, 100);
        const preset =
          rawPreset !== undefined && rawPreset.length <= this.maximumNameLength ? rawPreset : null;
        if (rawPercent !== undefined && percent === null) return { kind: "invalid" };
        if (rawPreset !== undefined && preset === null) return { kind: "invalid" };
        if ((percent !== null) === (preset !== null)) return { kind: "invalid" };
        command = { kind: "fan", deviceId, percent, preset };
        break;
      }
      case "coverposition":
      case "volume": {
        const deviceId = query.device; const percent = parseStrictInt(query.percent ?? query.value, 0, 100);
        if (!deviceId || deviceId.length > this.maximumNameLength || percent === null) return { kind: "invalid" };
        command = route === "volume" ? { kind: "volume", deviceId, percent } : { kind: "coverPosition", deviceId, percent }; break;
      }
      case "mute": {
        const deviceId = query.device; const isMuted = parseBooleanWord(query.muted ?? query.on ?? query.state);
        if (!deviceId || deviceId.length > this.maximumNameLength || isMuted === null) return { kind: "invalid" };
        command = { kind: "mute", deviceId, isMuted }; break;
      }
      case "mediaplaypause": {
        const deviceId = query.device;
        if (!deviceId || deviceId.length > this.maximumNameLength) return { kind: "invalid" };
        command = { kind: "mediaPlayPause", deviceId }; break;
      }
      case "focus": {
        const deviceId = query.device;
        if (!deviceId || deviceId.length > this.maximumNameLength) return { kind: "invalid" };
        command = { kind: "focus", deviceId };
        break;
      }
      default:
        return { kind: "invalid" };
    }

    return { kind: "command", command };
  },
} as const;

export const URLDirectControl = {
  requiresConfirmation(options: { readonly allowDirectControl: boolean }): boolean {
    return !options.allowDirectControl;
  },
} as const;

export function retiredTokenMessage(): string {
  return tr3(
    "伴生令牌（token=）已停用，请移除链接中的 token 参数后重试",
    "伴生權杖（token=）已停用，請移除連結中的 token 參數後重試",
    "Companion tokens (token=) are retired; remove the token parameter and try again",
  );
}

export function formatAppURLCommandLabel(command: AppURLCommand): string {
  switch (command.kind) {
    case "toggle":
      return `toggle:${command.deviceId}`;
    case "scene":
      return `scene:${command.name}`;
    case "power":
      return `power:${command.deviceId}:${command.isOn ? "on" : "off"}`;
    case "brightness":
      return `brightness:${command.deviceId}:${command.percent}`;
    case "colorTemp":
      return `color-temp:${command.deviceId}:${command.kelvin}`;
    case "temperature":
      return `temperature:${command.deviceId}:${formatTemperature(command.celsius).replace(/°[CF]$/, "")}`;
    case "fan":
      return command.percent !== null
        ? `fan:${command.deviceId}:${command.percent}`
        : `fan:${command.deviceId}:${command.preset ?? ""}`;
    case "coverPosition": return `cover-position:${command.deviceId}:${command.percent}`;
    case "volume": return `volume:${command.deviceId}:${command.percent}`;
    case "mute": return `mute:${command.deviceId}:${command.isMuted ? "on" : "off"}`;
    case "mediaPlayPause": return `media-play-pause:${command.deviceId}`;
    case "focus":
      return `focus:${command.deviceId}`;
  }
}

type ResolvedURLTarget =
  | { readonly kind: "toggle"; readonly device: SmartDevice }
  | { readonly kind: "scene"; readonly scene: HomeScene }
  | { readonly kind: "builtInScene"; readonly builtIn: BuiltInURLSceneId }
  | { readonly kind: "power"; readonly device: SmartDevice; readonly isOn: boolean }
  | { readonly kind: "brightness"; readonly device: SmartDevice; readonly percent: number }
  | { readonly kind: "colorTemp"; readonly device: SmartDevice; readonly kelvin: number }
  | { readonly kind: "temperature"; readonly device: SmartDevice; readonly celsius: number }
  | {
      readonly kind: "fan";
      readonly device: SmartDevice;
      readonly percent: number | null;
      readonly preset: string | null;
    }
  | { readonly kind: "coverPosition"; readonly device: SmartDevice; readonly percent: number }
  | { readonly kind: "volume"; readonly device: SmartDevice; readonly percent: number }
  | { readonly kind: "mute"; readonly device: SmartDevice; readonly isMuted: boolean }
  | { readonly kind: "mediaPlayPause"; readonly device: SmartDevice }
  | { readonly kind: "focus"; readonly device: SmartDevice };

export interface AppURLCommandHost {
  readonly lockHost?: object;
  readonly devices: SmartDevice[];
  readonly scenes: HomeScene[];
  readonly sourceRevision: number;
  /** Identity index of every card the device-type selection withholds, both sources (P3a-W, P3b-W). */
  readonly hiddenDevices?: readonly import("./capabilityReferenceVerdict.js").CapabilityIndexedDevice[];
  readonly settings: {
    readonly allowDirectURLControl: boolean;
    readonly blockControlWhileLocked: boolean;
    readonly connectionMode?: string;
    readonly miSession?: import("./miCloudClient.js").MiSession | null;
    readonly haBaseURL?: string;
    readonly haToken?: string;
    readonly dualSourceEnabled?: boolean;
    readonly interfaceLanguage?: import("./i18n.js").LanguagePreference;
  };
  readonly layout: {
    readonly aliases: Readonly<Record<string, string>>;
    readonly roomAliases?: Readonly<Record<string, string>>;
  };
  readonly pendingHighRisk: {
    readonly deviceId: string;
    readonly actionKey: string;
    readonly expiresAtMs: number;
    readonly sourceRevision: number;
    readonly origin?: "url";
    readonly confirm?: {
      readonly command: DeviceCommand;
      readonly summary: string;
      readonly intent: DeviceIntent;
      readonly promptLabel?: string;
    };
  } | null;
  readonly replyBanner: {
    readonly text: string;
    readonly source: string;
    readonly isError?: boolean;
  } | null;
  expandedDeviceId: string | null;

  waitForInitialSnapshotIfNeeded?(): Promise<void>;
  isControlBlockedByScreenLock(): Promise<boolean>;
  requestExternalUrlConfirmation(args: {
    readonly description: string;
    readonly commandLabel: string;
    readonly sourceRevision: number;
  }): Promise<boolean>;
  revealPanelForExternalUrl(): Promise<void>;
  setPendingHighRisk(next: NonNullable<AppURLCommandHost["pendingHighRisk"]>): void;
  clearPendingHighRisk(): void;
  showExternalToast(message: string, isError: boolean): void;
  executeSingleCommand(
    device: SmartDevice,
    command: DeviceCommand,
    summary: string,
    intent?: DeviceIntent,
    readBackPower?: boolean,
  ): Promise<void>;
  applyCommand(command: DeviceCommand, readBackPower?: boolean): Promise<boolean>;
  updateUndoCommandsForDevice?(
    deviceId: string,
    commands: readonly DeviceCommand[],
    previousKind: SmartDevice["kind"],
  ): void;
  executeBuiltInSceneFromUrl(
    scene: BuiltInURLSceneId,
  ): Promise<{ readonly message: string; readonly isError: boolean }>;
  focusDeviceFromUrl(deviceId: string): UrlDeviceFocusResult;
  /** False for cards the panel hides (e.g. offline devices while "hide offline" is on). */
  isDeviceVisibleInPanel?(deviceId: string): boolean;
  /**
   * The host write gate for a device the link resolved to, checked before any confirmation is shown
   * so a type switched off before the refresh lands is refused instead of prompting first (#346).
   */
  evaluateDeviceWriteGate?(deviceId: string): string | null;
}

function deviceOfResolvedTarget(resolved: ResolvedURLTarget): SmartDevice | null {
  return "device" in resolved ? resolved.device : null;
}

export type UrlDeviceFocusResult = "focused" | "unsaved-settings" | "source-changed";

export function screenLockBlockedMessage(): string {
  return trText( "屏幕已锁定，已拦截设备控制指令", "Workstation is locked; device control was blocked");
}

export function unsavedSettingsBlockedMessage(): string {
  return trText(
    "偏好设置有未保存的修改，请先处理未保存修改后再试",
    "Settings has unsaved changes; please save or discard them first",
  );
}

export function sourceChangedBlockedMessage(): string {
  return trText(
    "数据源已切换，已取消外部链接执行",
    "Data source changed; external link cancelled",
  );
}

function displayNameFor(device: SmartDevice, host: AppURLCommandHost): string {
  return host.layout.aliases[device.id]?.trim() || device.name;
}

function displayRoomFor(device: SmartDevice, host: AppURLCommandHost): string {
  return host.layout.roomAliases?.[device.roomId]?.trim() || device.roomName;
}

function resolveTarget(command: AppURLCommand, host: AppURLCommandHost): ResolvedURLTarget | null {
  switch (command.kind) {
    case "toggle": {
      const dev = host.devices.find(
        (d) =>
          (d.id === command.deviceId ||
            d.name === command.deviceId ||
            displayNameFor(d, host) === command.deviceId) &&
          deviceCanTogglePower(d),
      );
      return dev ? { kind: "toggle", device: dev } : null;
    }
    case "scene": {
      if (command.name.toLowerCase().startsWith("quick:")) {
        const builtIn = BuiltInURLScene.resolve(command.name);
        if (builtIn) return { kind: "builtInScene", builtIn };
      }
      const normalizedName = normalizeSceneName(command.name);
      const scene = host.scenes.find(
        (s) =>
          normalizeSceneName(s.name) === normalizedName ||
          s.id === command.name ||
          s.entityId === command.name,
      );
      if (scene) return { kind: "scene", scene };
      const builtIn = BuiltInURLScene.resolve(command.name);
      return builtIn ? { kind: "builtInScene", builtIn } : null;
    }
    case "power": {
      const dev = host.devices.find((d) => d.id === command.deviceId);
      return dev ? { kind: "power", device: dev, isOn: command.isOn } : null;
    }
    case "brightness": {
      const dev = host.devices.find((d) => d.id === command.deviceId);
      return dev ? { kind: "brightness", device: dev, percent: command.percent } : null;
    }
    case "colorTemp": {
      const dev = host.devices.find((d) => d.id === command.deviceId);
      return dev ? { kind: "colorTemp", device: dev, kelvin: command.kelvin } : null;
    }
    case "temperature": {
      const dev = host.devices.find((d) => d.id === command.deviceId);
      return dev ? { kind: "temperature", device: dev, celsius: command.celsius } : null;
    }
    case "fan": {
      const dev = host.devices.find((d) => d.id === command.deviceId);
      return dev
        ? { kind: "fan", device: dev, percent: command.percent, preset: command.preset }
        : null;
    }
    case "coverPosition": { const d = host.devices.find((x) => x.id === command.deviceId); return d ? { kind: "coverPosition", device: d, percent: command.percent } : null; }
    case "volume": { const d = host.devices.find((x) => x.id === command.deviceId); return d ? { kind: "volume", device: d, percent: command.percent } : null; }
    case "mute": { const d = host.devices.find((x) => x.id === command.deviceId); return d ? { kind: "mute", device: d, isMuted: command.isMuted } : null; }
    case "mediaPlayPause": { const d = host.devices.find((x) => x.id === command.deviceId); return d ? { kind: "mediaPlayPause", device: d } : null; }
    case "focus": {
      const dev = host.devices.find((d) => d.id === command.deviceId);
      return dev ? { kind: "focus", device: dev } : null;
    }
  }
}

function describeResolvedTarget(resolved: ResolvedURLTarget, host: AppURLCommandHost): string {
  switch (resolved.kind) {
    case "toggle": {
      const name = displayNameFor(resolved.device, host);
      const room = displayRoomFor(resolved.device, host);
      const verb = isDeviceActiveOn(resolved.device)
        ? trText("关闭", "Turn off")
        : trText("打开", "Turn on");
      return trText("{verb}「{name}」（{room}）", '{verb} "{name}" ({room})', { verb, name, room });
    }
    case "scene":
      return trText("触发场景「{name}」", 'Run scene "{name}"', { name: resolved.scene.name });
    case "builtInScene":
      return trText("执行快捷动作「{name}」", 'Run quick action "{name}"', {
        name: BuiltInURLScene.displayTitle(resolved.builtIn),
      });
    case "power": {
      const name = displayNameFor(resolved.device, host);
      const room = displayRoomFor(resolved.device, host);
      const verb = resolved.isOn ? trText("打开", "Turn on") : trText("关闭", "Turn off");
      return trText("{verb}「{name}」（{room}）", '{verb} "{name}" ({room})', { verb, name, room });
    }
    case "brightness": {
      const name = displayNameFor(resolved.device, host);
      const room = displayRoomFor(resolved.device, host);
      if (resolved.percent === 0) { return trText("关闭「{name}」（{room}）", 'Turn off "{name}" ({room})', { name, room }); }
      return trText( "把{name}亮度调到 {percent}%（{room}）", "Set {name} brightness to {percent}% ({room})", { name, percent: resolved.percent, room });
    }
    case "colorTemp": {
      const name = displayNameFor(resolved.device, host);
      const spec = resolved.device.kind.kind === "light" ? resolved.device.kind : null;
      const kelvin = spec
        ? Math.max(spec.minKelvin, Math.min(spec.maxKelvin, Math.round(resolved.kelvin)))
        : Math.round(resolved.kelvin);
      return trText( "把{name}色温调到 {kelvin}K", "Set {name} colour temperature to {kelvin}K", { name, kelvin });
    }
    case "temperature": {
      const name = displayNameFor(resolved.device, host);
      const spec = resolved.device.kind.kind === "climate" ? resolved.device.kind : null;
      const target = spec
        ? snapTemperature(resolved.celsius, spec.minTemp, spec.maxTemp, spec.step)
        : resolved.celsius;
      const temp = formatTemperature(target);
      return trText("把{name}温度调到 {temp}", "Set {name} to {temp}", { name, temp });
    }
    case "fan": {
      const name = displayNameFor(resolved.device, host);
      if (resolved.percent !== null) {
        const clamped = Math.max(1, Math.min(100, Math.round(resolved.percent)));
        return trText("把{name}风速调到 {percent}%", "Set {name} fan speed to {percent}%", {
          name,
          percent: clamped,
        });
      }
      return trText( "把{name}风速切换到「{preset}」", 'Set {name} fan mode to "{preset}"', { name, preset: resolved.preset ?? "" });
    }
    case "coverPosition": return trText("把{name}位置调到 {percent}%", "Set {name} position to {percent}%", { name: displayNameFor(resolved.device, host), percent: resolved.percent });
    case "volume": return trText("把{name}音量调到 {percent}%", "Set {name} volume to {percent}%", { name: displayNameFor(resolved.device, host), percent: resolved.percent });
    case "mute": {
      const name = displayNameFor(resolved.device, host);
      return resolved.isMuted ? trText("将「{name}」静音", 'Mute "{name}"', { name }) : trText("取消「{name}」静音", 'Unmute "{name}"', { name });
    }
    case "mediaPlayPause": return trText("切换「{name}」播放/暂停", 'Toggle play/pause on "{name}"', { name: displayNameFor(resolved.device, host) });
    case "focus": {
      const name = displayNameFor(resolved.device, host);
      return trText("打开「{name}」详情", 'Open "{name}" details', { name });
    }
  }
}

function requiresHighRiskArm(
  device: SmartDevice,
  intent: DeviceIntent,
  command: DeviceCommand,
  devices: readonly SmartDevice[],
): boolean {
  const stopsMovingCover =
    device.kind.kind === "cover" &&
    device.kind.motion !== "stopped" &&
    device.kind.pauseDescription !== null &&
    command.kind === "setSelectOption" &&
    command.option === device.kind.pauseDescription;
  if (stopsMovingCover) return false;
  return ManualControlPolicy.requiresConfirmation(intent, devices);
}

/** Matches `URLControls.swift` fan presets: exact (case-insensitive) first, then substring. */
export function matchFanPreset(presets: readonly string[], wanted: string): string | null {
  const lowered = wanted.trim().toLowerCase();
  if (lowered === "") return null;
  return (
    presets.find((p) => p.toLowerCase() === lowered) ??
    presets.find((p) => p.toLowerCase().includes(lowered) || lowered.includes(p.toLowerCase())) ??
    null
  );
}

/** Snaps to the thermostat's step grid inside `[minTemp, maxTemp]` (`URLControls.swift`). */
export function snapTemperature(celsius: number, min: number, max: number, step: number): number {
  const clamped = Math.max(min, Math.min(max, celsius));
  if (!(step > 0)) return clamped;
  const snapped = min + Math.round((clamped - min) / step) * step;
  return Math.round(Math.max(min, Math.min(max, snapped)) * 100) / 100;
}

async function runIntentOnDevice(
  host: AppURLCommandHost,
  deviceId: string,
  intent: DeviceIntent,
  summary: string,
  labelForHighRisk: string,
  options: {
    readonly commands?: readonly DeviceCommand[];
    readonly riskIntent?: DeviceIntent;
  } = {},
): Promise<{ readonly message: string; readonly isError: boolean }> {
  const dev = host.devices.find((d) => d.id === deviceId);
  if (!dev) { return { message: trText("设备已不在面板中", "The device is no longer available"), isError: true}; }
  if (!dev.isOnline) { return { message: trText("{name} 当前离线", "{name} is offline", { name: displayNameFor(dev, host) }), isError: true}; }
  const commands = options.commands ?? IntentValidator.commandsForIntent(intent, dev);
  const firstCommand = commands[0];
  if (!firstCommand) { return { message: trText("该设备不支持此控制项", "This device does not support that control"), isError: true}; }

  const aliasedDevices = host.devices.map((d) => {
    const alias = host.layout.aliases[d.id]?.trim();
    return alias ? { ...d, name: alias } : d;
  });
  const effectiveDev = aliasedDevices.find((d) => d.id === dev.id) ?? dev;

  if (requiresHighRiskArm(effectiveDev, options.riskIntent ?? intent, firstCommand, aliasedDevices)) {
    const focusOutcome = host.focusDeviceFromUrl(dev.id);
    if (focusOutcome !== "focused") {
      if (focusOutcome === "unsaved-settings") {
        return { message: unsavedSettingsBlockedMessage(), isError: true };
      }
      return { message: sourceChangedBlockedMessage(), isError: true };
    }
    const actionKey = JSON.stringify(firstCommand);
    host.setPendingHighRisk({ deviceId: dev.id, actionKey, expiresAtMs: Date.now() + 8000, sourceRevision: host.sourceRevision, origin: "url", confirm: { command: firstCommand, summary, intent, promptLabel: labelForHighRisk }});
    const promptMsg = trText( "「{action}」属于高风险设备，请在面板中确认", '"{action}" is high-risk; confirm in the panel', { action: labelForHighRisk });
    host.showExternalToast(promptMsg, false);
    return { message: promptMsg, isError: true };
  }

  const preSnapshot = structuredClone(dev);
  return runTrackedDevicePresetCommands({
    host,
    device: dev,
    commands,
    intent,
    summary,
    preSnapshot,
    computeInverses: (cmd) => inverseCommands(preSnapshot, cmd),
    mergeInverses: mergeInverseCommands,
    failureFallbackText: () =>
      trText("{name} 响应失败", "{name} failed to respond", { name: displayNameFor(dev, host) }),
  });
}

async function runCoverPosition(
  host: AppURLCommandHost, dev: SmartDevice, rawPercent: number,
  options: { readonly alwaysConfirmHazardous?: boolean } = {},
): Promise<{ readonly message: string; readonly isError: boolean }> {
  const name = displayNameFor(dev, host);
  if (dev.kind.kind !== "cover") return { message: trText("{name} 不是窗帘或门窗设备", "{name} is not a cover device", { name }), isError: true };
  const spec = dev.kind; const clamped = Math.max(0, Math.min(100, Math.round(rawPercent)));
  const edgeOpt = clamped === 100 ? spec.openDescription : clamped === 0 ? spec.closeDescription : null;
  const cmd: DeviceCommand | null = spec.positionWritable
    ? { kind: "setNumberValue", entityId: spec.entityId, value: clamped }
    : edgeOpt ? { kind: "setSelectOption", entityId: spec.entityId, option: edgeOpt } : null;
  if (!cmd) return { message: trText("{name} 不支持该位置调节", "{name} does not support that position", { name }), isError: true };
  const summary = clamped === 100 ? trText("已打开{name}", "Opened {name}", { name }) : clamped === 0 ? trText("已关闭{name}", "Closed {name}", { name }) : trText("已将{name}开到 {percent}%", "Set {name} to {percent}%", { name, percent: clamped });
  const actionLabel = clamped === 100 ? trText("打开 {name}", "Open {name}", { name }) : clamped === 0 ? trText("关闭 {name}", "Close {name}", { name }) : summary;
  const riskIsOn = (options.alwaysConfirmHazardous && (spec.subtype === "garage-door" || spec.subtype === "window-opener")) ? true : clamped > 0;
  return runIntentOnDevice(host, dev.id, { targetId: dev.id, operation: { kind: "power", isOn: clamped > 0 } }, summary, actionLabel, {
    commands: [cmd], riskIntent: { targetId: dev.id, operation: { kind: "power", isOn: riskIsOn } },
  });
}

/**
 * Handles an incoming `menumijia://` / `menubarhome://` URL on Windows, enforcing:
 * 1. Strict `AppURLParser` schema/length/range validation and fail-closed rejection of retired `token=`;
 * 2. Workstation lock-screen guard (`blockControlWhileLocked`);
 * 3. Explicit single-run confirmation modal unless `allowDirectURLControl` is opted in;
 * 4. `ManualControlPolicy` high-risk device confirmation even under `allowDirectURLControl`.
 */
export async function onOpenURL(rawUrl: string, host: AppURLCommandHost): Promise<void> {
  const parsed = AppURLParser.parseResult(rawUrl);
  if (parsed.kind === "retiredToken") {
    host.showExternalToast(retiredTokenMessage(), true);
    return;
  }
  if (parsed.kind !== "command") {
    host.showExternalToast(trText("无法识别的控制链接", "Unrecognized control link"), true);
    return;
  }
  const command = parsed.command;
  const commandLabel = formatAppURLCommandLabel(command);
  const finish = (message: string, isError: boolean) => {
    host.showExternalToast(message, isError);
  };

  if (host.waitForInitialSnapshotIfNeeded) {
    await host.waitForInitialSnapshotIfNeeded();
  }

  const urlSettingsWithAliases = () => ({
    ...host.settings,
    deviceAliases: host.layout.aliases,
    hiddenDevices: host.hiddenDevices,
  });
  const checkUrlDisabledGate = (): string | null => {
    if ("deviceId" in command) {
      return evaluateDisabledDeviceUrlGate(command.deviceId, urlSettingsWithAliases());
    }
    if (command.kind === "scene") {
      return evaluateDisabledSceneUrlGate(command.name, host.settings);
    }
    return null;
  };

  const initialResolved = resolveTarget(command, host);
  if (!initialResolved) {
    const disabledMsg = checkUrlDisabledGate();
    if (disabledMsg !== null) {
      finish(disabledMsg, true);
      return;
    }
    finish(
      trText( "链接里的设备或场景不存在，或尚未加载", "The device or scene in the link is missing or not loaded yet"),
      true,
    );
    return;
  }

  const controlsDevice = appURLCommandControlsDevice(command);
  const initialDevice = deviceOfResolvedTarget(initialResolved);
  if (controlsDevice && initialDevice && host.evaluateDeviceWriteGate) {
    const gateMsg = host.evaluateDeviceWriteGate(initialDevice.id);
    if (gateMsg !== null) {
      finish(gateMsg, true);
      return;
    }
  }
  // `focus` is gated too: a locked workstation must not reveal or scroll to a card (`URLControls.swift` parity).
  if (await host.isControlBlockedByScreenLock()) {
    finish(screenLockBlockedMessage(), true);
    return;
  }

  const needsConfirmation =
    controlsDevice &&
    URLDirectControl.requiresConfirmation({
      allowDirectControl: host.settings.allowDirectURLControl,
    });

  const revisionBeforeConfirm = host.sourceRevision;
  if (needsConfirmation) {
    await host.revealPanelForExternalUrl();
    const approved = await host.requestExternalUrlConfirmation({
      description: describeResolvedTarget(initialResolved, host),
      commandLabel,
      sourceRevision: revisionBeforeConfirm,
    });
    if (!approved || host.sourceRevision !== revisionBeforeConfirm) {
      if (host.sourceRevision !== revisionBeforeConfirm) {
        const disabledMsg = checkUrlDisabledGate();
        if (disabledMsg !== null) {
          finish(disabledMsg, true);
          return;
        }
      }
      return;
    }
    if (await host.isControlBlockedByScreenLock()) {
      finish(screenLockBlockedMessage(), true);
      return;
    }
  } else if (controlsDevice) {
    await host.revealPanelForExternalUrl();
  }

  const resolved = resolveTarget(command, host);
  if (!resolved) {
    const disabledMsg = checkUrlDisabledGate();
    if (disabledMsg !== null) {
      finish(disabledMsg, true);
      return;
    }
    finish(
      trText("设备或场景已不在面板中", "The device or scene is no longer available"),
      true,
    );
    return;
  }

  switch (resolved.kind) {
    case "focus": {
      const name = displayNameFor(resolved.device, host);
      if (host.isDeviceVisibleInPanel && !host.isDeviceVisibleInPanel(resolved.device.id)) {
        finish(
          trText("{name} 在面板里被隐藏了", "{name} is hidden in the panel", { name }),
          true,
        );
        return;
      }
      const focusOutcome = host.focusDeviceFromUrl(resolved.device.id);
      if (focusOutcome !== "focused") {
        if (focusOutcome === "unsaved-settings") {
          finish(unsavedSettingsBlockedMessage(), true);
          await host.revealPanelForExternalUrl();
        } else {
          finish(sourceChangedBlockedMessage(), true);
        }
        return;
      }
      finish(trText("已定位到 {name}", "Focused {name}", { name }), false);
      await host.revealPanelForExternalUrl();
      return;
    }
    case "toggle": {
      const dev = resolved.device;
      const isMomentary =
        dev.kind.kind === "plug" && dev.kind.switchEntityId.startsWith("button.");
      const nextOn = isMomentary || !isDeviceActiveOn(dev);
      const name = displayNameFor(dev, host);
      const actionLabel = isMomentary
        ? trText("触发 {name}", "Trigger {name}", { name })
        : nextOn
          ? trText("打开 {name}", "Turn on {name}", { name })
          : trText("关闭 {name}", "Turn off {name}", { name });
      const summary = isMomentary
        ? trText("已触发 {name}", "Triggered {name}", { name })
        : nextOn
          ? trText("已打开 {name}", "Turned on {name}", { name })
          : trText("已关闭 {name}", "Turned off {name}", { name });
      const outcome = await runIntentOnDevice( host, dev.id, { targetId: dev.id, operation: { kind: "power", isOn: nextOn } }, summary, actionLabel);
      finish(outcome.message, outcome.isError);
      return;
    }
    case "power": {
      const dev = resolved.device;
      const name = displayNameFor(dev, host);
      if (!deviceCanTogglePower(dev)) {
        finish(
          trText("{name} 没有可直接开关的功能", "{name} has no direct power switch", { name }),
          true,
        );
        return;
      }
      const isMomentary =
        dev.kind.kind === "plug" && dev.kind.switchEntityId.startsWith("button.");
      if (isMomentary && !resolved.isOn) {
        finish(
          trText("{name} 是按钮类设备，只能触发", "{name} is a button device and can only be triggered", { name }),
          true,
        );
        return;
      }
      if (dev.kind.kind === "cover") {
        const spec = dev.kind;
        const isOn = resolved.isOn;
        // Already travelling the way the link asks for is satisfied; any other motion is a
        // direction change the motor has to be told explicitly.
        if ((isOn && spec.motion === "opening") || (!isOn && spec.motion === "closing")) {
          const already = isOn
            ? trText("{name} 正在打开", "{name} is already opening", { name })
            : trText("{name} 正在关闭", "{name} is already closing", { name });
          finish(already, false);
          return;
        }
        if ( spec.motion === "stopped" && spec.positionPercent !== null && ((isOn && spec.positionPercent >= 100) || (!isOn && spec.positionPercent <= 0)) ) {
          const already = isOn
            ? trText("{name} 已经是打开状态", "{name} is already open", { name })
            : trText("{name} 已经是关闭状态", "{name} is already closed", { name });
          finish(already, false);
          return;
        }
        const actionLabel = isOn
          ? trText("打开 {name}", "Turn on {name}", { name })
          : trText("关闭 {name}", "Turn off {name}", { name });
        const summary = isOn
          ? trText("已打开 {name}", "Turned on {name}", { name })
          : trText("已关闭 {name}", "Turned off {name}", { name });

        let command: DeviceCommand | null = null;
        if (spec.positionWritable) {
          command = { kind: "setNumberValue", entityId: spec.entityId, value: isOn ? 100 : 0 };
        } else {
          const option = isOn ? spec.openDescription : spec.closeDescription;
          if (option) {
            command = { kind: "setSelectOption", entityId: spec.entityId, option };
          }
        }
        if (!command) {
          finish(trText("该设备不支持此控制项", "This device does not support that control"), true);
          return;
        }
        const outcome = await runIntentOnDevice( host, dev.id, { targetId: dev.id, operation: { kind: "power", isOn } }, summary, actionLabel, { commands: [command], riskIntent: { targetId: dev.id, operation: { kind: "power", isOn } }});
        finish(outcome.message, outcome.isError);
        return;
      }
      if (!isMomentary && dev.isOnline && isDeviceActiveOn(dev) === resolved.isOn) {
        const already = resolved.isOn
          ? trText("{name} 已经是打开状态", "{name} is already on", { name })
          : trText("{name} 已经是关闭状态", "{name} is already off", { name });
        finish(already, false);
        return;
      }
      const actionLabel = isMomentary
        ? trText("触发 {name}", "Trigger {name}", { name })
        : resolved.isOn
          ? trText("打开 {name}", "Turn on {name}", { name })
          : trText("关闭 {name}", "Turn off {name}", { name });
      const summary = isMomentary
        ? trText("已触发 {name}", "Triggered {name}", { name })
        : resolved.isOn
          ? trText("已打开 {name}", "Turned on {name}", { name })
          : trText("已关闭 {name}", "Turned off {name}", { name });
      const outcome = await runIntentOnDevice( host, dev.id, { targetId: dev.id, operation: { kind: "power", isOn: resolved.isOn } }, summary, actionLabel);
      finish(outcome.message, outcome.isError);
      return;
    }
    case "brightness": {
      const dev = resolved.device;
      const name = displayNameFor(dev, host);
      // `percent=0` maps to power-off below, so without this a stray slider value would switch
      // off a plug or heater (`URLControls.executeURLBrightness` refuses the same way).
      if (dev.kind.kind !== "light") {
        finish(trText("{name} 不是灯具", "{name} is not a light", { name }), true);
        return;
      }
      const summary =
        resolved.percent === 0
          ? trText("已关闭 {name}", "Turned off {name}", { name })
          : trText("已将{name}亮度设为 {percent}%", "Set {name} brightness to {percent}%", {
              name,
              percent: resolved.percent,
            });
      const outcome = await runIntentOnDevice( host, dev.id, { targetId: dev.id, operation: resolved.percent === 0 ? { kind: "power", isOn: false } : { kind: "brightness", percent: resolved.percent }}, summary, summary);
      finish(outcome.message, outcome.isError);
      return;
    }
    case "colorTemp": {
      const dev = resolved.device;
      const name = displayNameFor(dev, host);
      if (dev.kind.kind !== "light") {
        finish(trText("{name} 不是灯具", "{name} is not a light", { name }), true);
        return;
      }
      if (dev.kind.colorWritable === false) {
        finish(
          trText("{name} 不支持调节色温", "{name} does not support colour temperature", { name }),
          true,
        );
        return;
      }
      const clamped = Math.max(dev.kind.minKelvin, Math.min(dev.kind.maxKelvin, Math.round(resolved.kelvin)));
      const summary = trText( "已将{name}色温设为 {kelvin}K", "Set {name} colour temperature to {kelvin}K", { name, kelvin: clamped });
      const outcome = await runIntentOnDevice( host, dev.id, { targetId: dev.id, operation: { kind: "colorTemperature", kelvin: clamped } }, summary, summary);
      finish(outcome.message, outcome.isError);
      return;
    }
    case "temperature": {
      const dev = resolved.device;
      const name = displayNameFor(dev, host);
      if (dev.kind.kind !== "climate") {
        finish(trText("{name} 不是温控设备", "{name} is not a climate device", { name }), true);
        return;
      }
      if (dev.kind.temperatureWritable === false) {
        finish(
          trText("{name} 不支持设定温度", "{name} does not accept a target temperature", { name }),
          true,
        );
        return;
      }
      const target = snapTemperature(resolved.celsius, dev.kind.minTemp, dev.kind.maxTemp, dev.kind.step);
      const targetText = formatTemperature(target);
      if (target === dev.kind.targetTemperature) {
        finish(
          trText( "{name} 的目标温度已经是 {targetText}", "{name} is already set to {targetText}", { name, targetText }),
          false,
        );
        return;
      }
      const summary = trText("已将{name}温度设为 {temp}", "Set {name} to {temp}", {
        name,
        temp: targetText,
      });
      const outcome = await runIntentOnDevice( host, dev.id, { targetId: dev.id, operation: { kind: "targetTemperature", celsius: target } }, summary, summary);
      finish(outcome.message, outcome.isError);
      return;
    }
    case "fan": {
      const dev = resolved.device;
      const name = displayNameFor(dev, host);
      if (dev.kind.kind !== "fan") {
        finish(
          trText("{name} 不是风扇或空气净化器", "{name} is not a fan or purifier", { name }),
          true,
        );
        return;
      }
      if (dev.kind.speedWritable === false) {
        finish(
          trText("{name} 不支持调节风速", "{name} does not support fan speed", { name }),
          true,
        );
        return;
      }
      if (resolved.percent !== null) {
        const clamped = Math.max(1, Math.min(100, Math.round(resolved.percent)));
        const summary = trText("已将{name}风速设为 {percent}%", "Set {name} fan speed to {percent}%", {
          name,
          percent: clamped,
        });
        const cmd: DeviceCommand = { kind: "setFanPercentage", entityId: dev.kind.entityId, percent: clamped};
        const outcome = await runIntentOnDevice( host, dev.id, { targetId: dev.id, operation: { kind: "fanSpeed", speed: String(clamped) } }, summary, summary, { commands: [cmd], riskIntent: { targetId: dev.id, operation: { kind: "power", isOn: true } }});
        finish(outcome.message, outcome.isError);
        return;
      }
      if (resolved.preset === null) {
        finish(
          trText("缺少风速百分比或档位", "A fan speed or preset is required"),
          true,
        );
        return;
      }
      const wanted = resolved.preset;
      const normalizedOp = IntentValidator.normalize({ kind: "fanSpeed", speed: wanted }, dev);
      const matched =
        (normalizedOp?.kind === "fanSpeed" ? normalizedOp.speed : null) ??
        matchFanPreset(dev.kind.availablePresetModes, wanted);
      if (!matched) {
        const options = dev.kind.availablePresetModes.slice(0, 6).join(", ");
        finish(
          trText( "{name} 没有「{wanted}」档位，可选：{options}", '{name} has no "{wanted}" mode; available: {options}', { name, wanted, options }),
          true,
        );
        return;
      }
      const summary = trText("已将{name}风速设为 {preset}", "Set {name} fan mode to {preset}", {
        name,
        preset: matched,
      });
      const cmd: DeviceCommand = { kind: "setFanPresetMode", entityId: dev.kind.entityId, presetMode: matched};
      const outcome = await runIntentOnDevice( host, dev.id, { targetId: dev.id, operation: { kind: "fanSpeed", speed: matched } }, summary, summary, { commands: [cmd], riskIntent: { targetId: dev.id, operation: { kind: "power", isOn: true } }});
      finish(outcome.message, outcome.isError);
      return;
    }
    case "coverPosition": { const o = await runCoverPosition(host, resolved.device, resolved.percent, { alwaysConfirmHazardous: true }); finish(o.message, o.isError); return; }
    case "volume":
    case "mute":
    case "mediaPlayPause": {
      const dev = resolved.device; const name = displayNameFor(dev, host);
      if (!dev.isOnline) { finish(trText("{name} 当前离线", "{name} is offline", { name }), true); return; }
      if (dev.kind.kind !== "speaker" && dev.kind.kind !== "tv") { finish(trText("{name} 不是电视或音箱", "{name} is not a TV or speaker", { name }), true); return; }
      let cmd: DeviceCommand; let summary: string;
      if (resolved.kind === "volume") {
        if (!dev.kind.volumeWritable) { finish(trText("{name} 不支持调节音量", "{name} does not support volume control", { name }), true); return; }
        const clamped = Math.max(0, Math.min(100, Math.round(resolved.percent)));
        cmd = { kind: "mediaSetVolume", entityId: dev.kind.mediaEntityId, level: clamped / 100 };
        summary = trText("已将{name}音量调到 {percent}%", "Set {name} volume to {percent}%", { name, percent: clamped });
      } else if (resolved.kind === "mute") {
        if (!dev.kind.muteSwitchEntityId) { finish(trText("{name} 不支持静音控制", "{name} does not support mute", { name }), true); return; }
        if (Boolean(dev.kind.isMuted) === resolved.isMuted) { finish(resolved.isMuted ? trText("{name} 已经是静音状态", "{name} is already muted", { name }) : trText("{name} 已经取消静音", "{name} is already unmuted", { name }), false); return; }
        cmd = { kind: "setSwitch", entityId: dev.kind.muteSwitchEntityId, isOn: resolved.isMuted };
        summary = resolved.isMuted ? trText("已将 {name} 静音", "Muted {name}", { name }) : trText("已取消 {name} 静音", "Unmuted {name}", { name });
      } else {
        if (!dev.kind.playback?.canPlayPause) { finish(trText("{name} 不支持播放/暂停控制", "{name} does not support play/pause", { name }), true); return; }
        cmd = { kind: "mediaPlayPause", entityId: dev.kind.mediaEntityId };
        summary = trText("已切换 {name} 播放状态", "Toggled playback on {name}", { name });
      }
      const preSnapshot = structuredClone(dev);
      const outcome = await runTrackedDevicePresetCommands({ host, device: dev, commands: [cmd], intent: undefined, summary, preSnapshot, computeInverses: (c) => inverseCommands(preSnapshot, c), mergeInverses: mergeInverseCommands, failureFallbackText: () => trText("{name} 响应失败", "{name} failed to respond", { name }) });
      finish(outcome.message, outcome.isError); return;
    }
    case "scene": {
      const ok = await host.applyCommand({
        kind: "activateScene",
        entityId: resolved.scene.entityId,
      });
      const message = ok
        ? trText("已触发场景：{name}", "Activated scene: {name}", { name: resolved.scene.name })
        : trText("场景「{name}」执行失败", 'Scene "{name}" failed', { name: resolved.scene.name });
      finish(message, !ok);
      return;
    }
    case "builtInScene": {
      const outcome = await host.executeBuiltInSceneFromUrl(resolved.builtIn);
      finish(outcome.message, outcome.isError);
      return;
    }
  }
}
