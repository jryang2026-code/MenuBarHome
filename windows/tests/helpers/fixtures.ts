import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import type { DoorbellCoordinatorScheduler } from "../../src/core/doorbell.js";
import { MiCloudCrypto } from "../../src/core/miCloudCrypto.js";
import type {
  HttpRequest,
  HttpResponse,
  HttpTransport,
  MiSession,
  MiotDeviceSpec,
} from "../../src/core/miCloudClient.js";
import { parseMiotDeviceSpec } from "../../src/core/miCloud/spec.js";
import type {
  ApplianceSpec,
  CameraSpec,
  ClimateSpec,
  CoverSpec,
  DeviceKind,
  FacetControl,
  GenericSpec,
  PlugSpec,
  SensorSpec,
  SmartDevice,
  SpeakerSpec,
  TvSpec,
  VacuumSpec,
} from "../../src/core/models.js";
import type { KeyValueStorageLike } from "../../src/core/safetyAndHealth.js";
import { CredentialVault, type SecureInvoke } from "../../src/core/secureStore.js";
import type { MenuMijiaWindowsApp } from "../../src/ui/app.js";
import type { LifecycleEventTarget, LifecycleScheduler } from "../../src/ui/appLifecycle.js";

export type LightKindSpec = Extract<DeviceKind, { kind: "light" }>;
export type FanKindSpec = Extract<DeviceKind, { kind: "fan" }>;

export const TEST_MI_SSECURITY = "AQIDBAUGBwgJCgsMDQ4PEA==";

export function makeMiSession(overrides: Partial<MiSession> = {}): MiSession {
  const userId = overrides.userId ?? "10001";
  return {
    userId,
    cUserId: overrides.cUserId ?? `c-${userId}`,
    ssecurity: overrides.ssecurity ?? TEST_MI_SSECURITY,
    serviceToken: overrides.serviceToken ?? `tok-${userId}`,
    passToken: overrides.passToken ?? "",
    region: overrides.region ?? "cn",
    ...(overrides.expiresAt !== undefined ? { expiresAt: overrides.expiresAt } : {}),
  };
}

export const LIGHT_SPEC_RAW = {
  type: "urn:miot-spec-v2:device:light:0000A001:yeelink-lamp4:1",
  services: [
    {
      iid: 2,
      type: "urn:miot-spec-v2:service:light:00007802:yeelink-lamp4:1",
      properties: [
        { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:yeelink-lamp4:1", format: "bool", access: ["read", "write"] },
        { iid: 2, type: "urn:miot-spec-v2:property:brightness:0000000D:yeelink-lamp4:1", format: "uint8", access: ["read", "write"], valueRange: [1, 100, 1] },
      ],
      actions: [],
    },
  ],
} as const;

export const PLUG_SPEC_RAW = {
  type: "urn:miot-spec-v2:device:outlet:0000A002:chuangmi-v3:1",
  services: [
    {
      iid: 2,
      type: "urn:miot-spec-v2:service:switch:0000780C:chuangmi-v3:1",
      properties: [
        { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:chuangmi-v3:1", format: "bool", access: ["read", "write"] },
      ],
      actions: [],
    },
  ],
} as const;

export const CAMERA_SPEC_RAW = {
  type: "urn:miot-spec-v2:device:camera:0000A01C:isa-hlc7:1",
  services: [
    {
      iid: 2,
      type: "urn:miot-spec-v2:service:camera-control:0000782F:isa-hlc7:1",
      properties: [
        { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:isa-hlc7:1", format: "bool", access: ["read", "write"] },
      ],
      actions: [],
    },
  ],
} as const;

export const CAMERA_P2P_SPEC_RAW = {
  type: "urn:miot-spec-v2:device:camera:0000A01C:isa-hlc7:1",
  services: [
    ...CAMERA_SPEC_RAW.services,
    {
      iid: 9,
      type: "urn:miot-spec-v2:service:p2p-stream:00007881:isa-hlc7:1",
      properties: [],
      actions: [
        { iid: 1, type: "urn:miot-spec-v2:action:start-p2p-stream:00002839:isa-hlc7:1" },
        { iid: 2, type: "urn:miot-spec-v2:action:stop-stream:00002822:isa-hlc7:1" },
      ],
    },
  ],
} as const;

export const TEST_LIGHT_SPEC: MiotDeviceSpec = parseMiotDeviceSpec(LIGHT_SPEC_RAW)!;
export const TEST_PLUG_SPEC: MiotDeviceSpec = parseMiotDeviceSpec(PLUG_SPEC_RAW)!;
export const TEST_CAMERA_SPEC: MiotDeviceSpec = parseMiotDeviceSpec(CAMERA_SPEC_RAW)!;
export const TEST_CAMERA_P2P_SPEC: MiotDeviceSpec = parseMiotDeviceSpec(CAMERA_P2P_SPEC_RAW)!;

export function makeSimpleLightSpec(vendor = "unit-light"): MiotDeviceSpec {
  return {
    type: `urn:miot-spec-v2:device:light:0000A001:${vendor}:1`,
    services: [
      {
        iid: 2,
        type: `urn:miot-spec-v2:service:light:00007802:${vendor}:1`,
        properties: [
          { iid: 1, type: `urn:miot-spec-v2:property:on:00000006:${vendor}:1`, format: "bool", access: ["read", "write"] },
        ],
        actions: [],
      },
    ],
  };
}

export function loadMiotFixtureSpec(fileName: string): MiotDeviceSpec {
  const raw = JSON.parse(
    readFileSync(resolve(import.meta.dirname, "../../../Tests/Fixtures/miot", fileName), "utf8"),
  ) as unknown;
  const spec = parseMiotDeviceSpec(raw);
  assert.ok(spec, `${fileName} fixture must parse`);
  return spec;
}

export function stubMiCloudRuntime(
  app: MenuMijiaWindowsApp,
  specsByModel: Readonly<Record<string, MiotDeviceSpec>>,
  transport: HttpTransport,
): void {
  const mockResolver = {
    resolve: async (rec: { readonly model: string }) => specsByModel[rec.model]!,
    resolveForDevices: async () => ({ ...specsByModel }),
    exportCachedSpecs: () => ({ ...specsByModel }),
    exportKnownModelTypes: () => ({}),
  };
  const runtimeApp = app as unknown as { transport: HttpTransport; specResolver: typeof mockResolver };
  runtimeApp.transport = transport;
  runtimeApp.specResolver = mockResolver;
}

export function jsonHttpResponse(payload: unknown, status = 200): HttpResponse {
  return { status, headers: {}, body: JSON.stringify(payload) };
}

export function okMiResponse(result: unknown): HttpResponse {
  return jsonHttpResponse({ code: 0, message: "ok", result });
}

export function encryptedOkMiResponse(req: HttpRequest, result: unknown, ssecurity = TEST_MI_SSECURITY): HttpResponse {
  const fields = new URLSearchParams(req.body ?? "");
  const signed = MiCloudCrypto.signedNonce(ssecurity, fields.get("_nonce") ?? "");
  return { status: 200, headers: {}, body: MiCloudCrypto.encrypt(JSON.stringify({ code: 0, message: "ok", result }), signed) };
}

export function decryptMiPayload(body: string, ssecurity = TEST_MI_SSECURITY): Record<string, unknown> {
  const fields = new URLSearchParams(body);
  const nonce = fields.get("_nonce") ?? "";
  const data = fields.get("data") ?? "";
  assert.ok(nonce !== "" && data !== "", "the request must be an encrypted form body");
  return JSON.parse(MiCloudCrypto.decryptResponse(data, MiCloudCrypto.signedNonce(ssecurity, nonce))) as Record<string, unknown>;
}

export function miApiPath(urlOrReq: string | HttpRequest): string {
  const rawUrl = typeof urlOrReq === "string" ? urlOrReq : urlOrReq.url;
  return new URL(rawUrl).pathname.replace(/^\/(?:app\/)?/, "");
}

export function parseMiCookieRequest(req: HttpRequest): {
  userId: string;
  serviceToken: string;
  host: string;
  path: string;
} {
  const url = new URL(req.url);
  const cookie = req.headers?.["Cookie"] ?? req.headers?.["cookie"] ?? "";
  return {
    userId: /userId=([^;\s]+)/.exec(cookie)?.[1] ?? "",
    serviceToken: /serviceToken=([^;\s]+)/.exec(cookie)?.[1] ?? "",
    host: url.host,
    path: url.pathname.replace(/^\/(?:app\/)?/, ""),
  };
}

export interface InMemorySecureStore {
  readonly invoke: SecureInvoke;
  readonly vault: CredentialVault;
  readonly data: Map<string, string>;
  readonly writes: Array<[string, string]>;
  readonly deletes: string[];
  readonly calls: Array<{ cmd: string; args: Record<string, unknown> }>;
  readonly failOnSet: Set<string>;
  readonly failOnDelete: Set<string>;
}

export function makeInMemorySecureStore(options: {
  initial?: Record<string, string>;
  failOnSet?: Iterable<string>;
  failOnDelete?: Iterable<string>;
} = {}): InMemorySecureStore {
  const data = new Map<string, string>(Object.entries(options.initial ?? {}));
  const writes: Array<[string, string]> = [];
  const deletes: string[] = [];
  const calls: Array<{ cmd: string; args: Record<string, unknown> }> = [];
  const failOnSet = options.failOnSet instanceof Set ? options.failOnSet : new Set<string>(options.failOnSet);
  const failOnDelete = options.failOnDelete instanceof Set ? options.failOnDelete : new Set<string>(options.failOnDelete);
  const invoke: SecureInvoke = async <T>(cmd: string, args: Record<string, unknown> = {}): Promise<T | null> => {
    calls.push({ cmd, args });
    const name = String(args["name"] ?? "");
    if (cmd === "secure_store_get") return ((data.get(name) ?? null) as unknown) as T | null;
    if (cmd === "secure_store_set") {
      if (failOnSet.has(name)) throw new Error(`simulated set failure for ${name}`);
      const value = String(args["value"] ?? "");
      writes.push([name, value]);
      data.set(name, value);
      return null;
    }
    if (cmd === "secure_store_delete") {
      if (failOnDelete.has(name)) throw new Error(`simulated delete failure for ${name}`);
      deletes.push(name);
      data.delete(name);
      return null;
    }
    if (cmd === "secure_store_list_mi_account_slots") {
      return [...data.keys()]
        .filter((key) => key.startsWith("mi_session_"))
        .map((key) => key.slice("mi_session_".length)) as unknown as T;
    }
    return null;
  };
  return { invoke, vault: new CredentialVault(invoke), data, writes, deletes, calls, failOnSet, failOnDelete };
}

export class MemoryStorage implements Storage, KeyValueStorageLike {
  public readonly data = new Map<string, string>();
  public length = 0;
  public readonly clear = (): void => { this.data.clear(); this.length = 0; };
  public readonly getItem = (key: string): string | null => this.data.get(key) ?? null;
  public readonly key = (index: number): string | null => [...this.data.keys()][index] ?? null;
  public readonly removeItem = (key: string): void => { this.data.delete(key); this.length = this.data.size; };
  public readonly setItem = (key: string, value: string): void => { this.data.set(key, `${value}`); this.length = this.data.size; };
}

export class FakeTimeoutScheduler implements DoorbellCoordinatorScheduler {
  private nextId = 1;
  private readonly tasks = new Map<number, { dueMs: number; fn: () => void }>();
  public nowMs: number;

  constructor(initialMs = 1_000_000) {
    this.nowMs = initialMs;
  }

  public setTimeout(handler: () => void, delayMs: number): ReturnType<typeof setTimeout> {
    const id = this.nextId++;
    this.tasks.set(id, { dueMs: this.nowMs + delayMs, fn: handler });
    return id as unknown as ReturnType<typeof setTimeout>;
  }

  public clearTimeout(handle: ReturnType<typeof setTimeout>): void {
    this.tasks.delete(handle as unknown as number);
  }

  public advanceBy(ms: number): void {
    this.nowMs += ms;
    for (const [id, task] of [...this.tasks.entries()]) {
      if (task.dueMs <= this.nowMs) {
        this.tasks.delete(id);
        task.fn();
      }
    }
  }
}

interface ScheduledLifecycleTask {
  readonly id: number;
  readonly kind: "timeout" | "interval";
  readonly handler: () => void;
  readonly delayMs: number;
  nextRunAtMs: number;
  cancelled: boolean;
}

export class FakeLifecycleScheduler implements LifecycleScheduler {
  public currentMs: number;
  public activeTimeoutCount = 0;
  public activeIntervalCount = 0;
  public totalIntervalsCreated = 0;
  public totalIntervalsCleared = 0;
  private nextId = 1;
  private readonly tasks = new Map<number, ScheduledLifecycleTask>();

  constructor(initialMs = 10_000) {
    this.currentMs = initialMs;
  }

  public get activeTimers(): number {
    return this.activeTimeoutCount + this.activeIntervalCount;
  }

  public readonly now = (): number => this.currentMs;

  public readonly setTimeout = (handler: () => void, delayMs: number): number => {
    const id = this.nextId++;
    this.activeTimeoutCount += 1;
    this.tasks.set(id, { id, kind: "timeout", handler, delayMs, nextRunAtMs: this.currentMs + Math.max(0, delayMs), cancelled: false });
    return id;
  };

  public readonly clearTimeout = (handle: unknown): void => {
    const task = this.tasks.get(handle as number);
    if (!task || task.kind !== "timeout" || task.cancelled) return;
    task.cancelled = true;
    this.tasks.delete(task.id);
    this.activeTimeoutCount -= 1;
  };

  public readonly setInterval = (handler: () => void, intervalMs: number): number => {
    const id = this.nextId++;
    this.activeIntervalCount += 1;
    this.totalIntervalsCreated += 1;
    const step = Math.max(1, intervalMs);
    this.tasks.set(id, { id, kind: "interval", handler, delayMs: step, nextRunAtMs: this.currentMs + step, cancelled: false });
    return id;
  };

  public readonly clearInterval = (handle: unknown): void => {
    const task = this.tasks.get(handle as number);
    if (!task || task.kind !== "interval" || task.cancelled) return;
    task.cancelled = true;
    this.tasks.delete(task.id);
    this.activeIntervalCount -= 1;
    this.totalIntervalsCleared += 1;
  };

  public advanceBy(ms: number): void {
    const targetMs = this.currentMs + ms;
    while (true) {
      let nextTask: ScheduledLifecycleTask | null = null;
      for (const task of this.tasks.values()) {
        if (task.cancelled || task.nextRunAtMs > targetMs) continue;
        if (!nextTask || task.nextRunAtMs < nextTask.nextRunAtMs || (task.nextRunAtMs === nextTask.nextRunAtMs && task.id < nextTask.id)) {
          nextTask = task;
        }
      }
      if (!nextTask) break;
      this.currentMs = nextTask.nextRunAtMs;
      if (nextTask.kind === "timeout") {
        nextTask.cancelled = true;
        this.tasks.delete(nextTask.id);
        this.activeTimeoutCount -= 1;
        nextTask.handler();
      } else {
        nextTask.nextRunAtMs += nextTask.delayMs;
        nextTask.handler();
      }
    }
    this.currentMs = targetMs;
  }

  public advance(ms: number): void {
    this.advanceBy(ms);
  }
}

export class FakeEventTarget implements LifecycleEventTarget {
  private readonly listeners = new Map<string, Set<(event: Event) => void>>();

  public addEventListener(type: string, listener: (event: Event) => void): void {
    let set = this.listeners.get(type);
    if (!set) {
      set = new Set();
      this.listeners.set(type, set);
    }
    set.add(listener);
  }

  public removeEventListener(type: string, listener: (event: Event) => void): void {
    this.listeners.get(type)?.delete(listener);
  }

  public dispatch(type: string, eventOrDetail?: Event | unknown): void {
    const set = this.listeners.get(type);
    if (!set) return;
    const evt =
      eventOrDetail && typeof eventOrDetail === "object" && "type" in eventOrDetail
        ? (eventOrDetail as Event)
        : ({ type, detail: eventOrDetail } as unknown as Event);
    for (const listener of [...set]) listener(evt);
  }

  public listenerCount(type?: string): number {
    if (type !== undefined) return this.listeners.get(type)?.size ?? 0;
    let total = 0;
    for (const set of this.listeners.values()) total += set.size;
    return total;
  }
}

export type DeviceMetaOverrides = Partial<Omit<SmartDevice, "kind">>;

function splitMeta<K extends Record<string, unknown>>(
  overrides: DeviceMetaOverrides & K,
  defaults: { id: string; name: string; roomId: string; roomName: string; model: string },
): { meta: Omit<SmartDevice, "kind">; kindRest: K } {
  const {
    id = defaults.id,
    name = defaults.name,
    roomId = defaults.roomId,
    roomName = defaults.roomName,
    model = defaults.model,
    isOnline = true,
    isSharedHome,
    accountId,
    accountLabel,
    sourceBackend,
    pinnedBackend,
    fallbackActive,
    fallbackLabel,
    telemetryStale,
    ...kindRest
  } = overrides;
  const { kind: _ignoredDeviceKind, ...cleanedKind } = kindRest as K & { kind?: unknown };
  void _ignoredDeviceKind;
  return {
    meta: {
      id,
      name,
      roomId,
      roomName,
      model,
      isOnline,
      ...(isSharedHome !== undefined ? { isSharedHome } : {}),
      ...(accountId !== undefined ? { accountId } : {}),
      ...(accountLabel !== undefined ? { accountLabel } : {}),
      ...(sourceBackend !== undefined ? { sourceBackend } : {}),
      ...(pinnedBackend !== undefined ? { pinnedBackend } : {}),
      ...(fallbackActive !== undefined ? { fallbackActive } : {}),
      ...(fallbackLabel !== undefined ? { fallbackLabel } : {}),
      ...(telemetryStale !== undefined ? { telemetryStale } : {}),
    },
    kindRest: cleanedKind as K,
  };
}

export function makeDevice(
  id: string,
  kind: DeviceKind,
  overrides: Partial<Omit<SmartDevice, "id" | "kind">> = {},
): SmartDevice {
  const { meta } = splitMeta({ id, ...overrides }, { id, name: id, roomId: "living", roomName: "客厅", model: "xiaomi.dev.v1" });
  return { ...meta, kind };
}

export type LightFixtureOptions = DeviceMetaOverrides & Partial<Omit<LightKindSpec, "kind">>;
export function makeLightDevice(overrides: LightFixtureOptions = {}): SmartDevice {
  const { meta, kindRest } = splitMeta(overrides, {
    id: "light.study", name: "书房台灯", roomId: "room_study", roomName: "书房", model: "yeelink.light.lamp4",
  });
  return {
    ...meta,
    kind: {
      kind: "light", entityId: `light.${meta.id}`, isOn: true, brightnessPercent: 80, colorTempKelvin: 4000,
      minKelvin: 2700, maxKelvin: 6500, currentEffect: null, availableEffects: [], ...kindRest,
    },
  };
}

export type PlugFixtureOptions = DeviceMetaOverrides & Partial<Omit<PlugSpec, "kind">>;
export function makePlugDevice(overrides: PlugFixtureOptions = {}): SmartDevice {
  const { meta, kindRest } = splitMeta(overrides, {
    id: "plug.main", name: "插座", roomId: "room_living", roomName: "客厅", model: "chuangmi.plug.212a01",
  });
  return {
    ...meta,
    kind: {
      kind: "plug", switchEntityId: `switch.${meta.id}`, isOn: false, powerWatts: null,
      childLockEntityId: null, isChildLocked: false, ...kindRest,
    },
  };
}

export type ClimateFixtureOptions = DeviceMetaOverrides & Partial<Omit<ClimateSpec, "kind">>;
export function makeClimateDevice(overrides: ClimateFixtureOptions = {}): SmartDevice {
  const { meta, kindRest } = splitMeta(overrides, {
    id: "climate.bedroom", name: "主卧空调", roomId: "room_bedroom", roomName: "主卧", model: "xiaomi.aircondition.mc5",
  });
  return {
    ...meta,
    kind: {
      kind: "climate", entityId: meta.id, isOn: true, hvacMode: "cool",
      availableModes: ["off", "cool", "heat", "dry", "fan_only", "auto"],
      targetTemperature: 25, currentTemperature: 27, minTemp: 16, maxTemp: 30, step: 1,
      fanMode: "auto", availableFanModes: ["auto", "low", "high"], ...kindRest,
    },
  };
}

export type FanFixtureOptions = DeviceMetaOverrides & Partial<Omit<FanKindSpec, "kind">>;
export function makeFanDevice(overrides: FanFixtureOptions = {}): SmartDevice {
  const { meta, kindRest } = splitMeta(overrides, {
    id: "fan.living", name: "客厅风扇", roomId: "room_living", roomName: "客厅", model: "zhimi.fan.za5",
  });
  return {
    ...meta,
    kind: {
      kind: "fan", entityId: `miot:${meta.id}:2`, isOn: true, percentage: 55, presetMode: "Level 2",
      availablePresetModes: ["Level 1", "Level 2", "Level 3"], isOscillating: false, ...kindRest,
    },
  };
}

export type SensorFixtureOptions = DeviceMetaOverrides & Partial<Omit<SensorSpec, "kind">>;
export function makeSensorDevice(overrides: SensorFixtureOptions = {}): SmartDevice {
  const { meta, kindRest } = splitMeta(overrides, {
    id: "sensor.th", name: "客厅温湿度计", roomId: "room_living", roomName: "客厅", model: "miaomiaoce.sensor_ht.t2",
  });
  return { ...meta, kind: { kind: "sensor", temperature: null, humidity: null, battery: 90, ...kindRest } };
}

export type CoverFixtureOptions = DeviceMetaOverrides & Partial<Omit<CoverSpec, "kind">>;
export function makeCoverDevice(overrides: CoverFixtureOptions = {}): SmartDevice {
  const { meta, kindRest } = splitMeta(overrides, {
    id: "cover.curtain", name: "客厅窗帘", roomId: "room_living", roomName: "客厅", model: "lumi.curtain.v1",
  });
  return {
    ...meta,
    kind: {
      kind: "cover", entityId: `miot:${meta.id}:2`, subtype: "curtain", positionPercent: 40, positionWritable: true,
      openDescription: "Open", closeDescription: "Close", pauseDescription: "Pause",
      batteryPercent: 88, faultText: null, motion: "stopped", ...kindRest,
    },
  };
}

export type VacuumFixtureOptions = DeviceMetaOverrides & Partial<Omit<VacuumSpec, "kind">>;
export function makeVacuumDevice(overrides: VacuumFixtureOptions = {}): SmartDevice {
  const { meta, kindRest } = splitMeta(overrides, {
    id: "vacuum.main", name: "扫拖机器人", roomId: "room_living", roomName: "客厅", model: "roborock.vacuum.a15",
  });
  return {
    ...meta,
    kind: {
      kind: "vacuum", entityId: `miot:${meta.id}:2`, status: "docked", battery: 95,
      modeEntityId: null, currentMode: "Balanced", availableModes: ["Silent", "Balanced", "Turbo"], ...kindRest,
    },
  };
}

export type CameraFixtureOptions = DeviceMetaOverrides & Partial<Omit<CameraSpec, "kind">>;
export function makeCameraDevice(overrides: CameraFixtureOptions = {}): SmartDevice {
  const { meta, kindRest } = splitMeta(overrides, {
    id: "ha:dev_front_door", name: "玄关门铃摄像机", roomId: "area_entry", roomName: "玄关", model: "isa.camera.hlc7",
  });
  const entityId = kindRest.entityId ?? "camera.front_door";
  return {
    ...meta,
    kind: {
      kind: "camera", entityId, isOn: true, nightShot: null, availableNightShots: [],
      motionDetectionEntityId: null, isMotionDetectionOn: null, streamEntityId: entityId,
      snapshotPath: `/api/camera_proxy/${entityId}`, powerWritable: true, ...kindRest,
    },
  };
}

export type SpeakerFixtureOptions = DeviceMetaOverrides & Partial<Omit<SpeakerSpec, "kind">>;
export function makeSpeakerDevice(overrides: SpeakerFixtureOptions = {}): SmartDevice {
  const { meta, kindRest } = splitMeta(overrides, {
    id: "sp_pro", name: "客厅小爱", roomId: "room_living", roomName: "客厅", model: "xiaomi.wifispeaker.l17a",
  });
  return {
    ...meta,
    kind: {
      kind: "speaker", mediaEntityId: `miot:${meta.id}:2`, state: "idle", volumePercent: 35, isMuted: false,
      muteSwitchEntityId: `miot:${meta.id}:2`, sleepModeEntityId: `miot:${meta.id}:7`,
      isSleepMode: false, volumeWritable: true, ...kindRest,
    },
  };
}

export type TvFixtureOptions = DeviceMetaOverrides & Partial<Omit<TvSpec, "kind">>;
export function makeTvDevice(overrides: TvFixtureOptions = {}): SmartDevice {
  const { meta, kindRest } = splitMeta(overrides, {
    id: "tv.living", name: "客厅电视", roomId: "room_living", roomName: "客厅", model: "xiaomi.tv.mitv5h1",
  });
  return {
    ...meta,
    kind: {
      kind: "tv", mediaEntityId: `media_player.${meta.id}`, state: "idle", volumePercent: 30,
      currentSource: null, availableSources: [], volumeWritable: true, ...kindRest,
    },
  };
}

export function makeApplianceSpec(overrides: Partial<ApplianceSpec> = {}): ApplianceSpec {
  return {
    kind: "appliance", entityId: "select.washer_mode", isOn: true, powerPresent: true, powerWritable: true,
    currentMode: "Quick Wash", availableModes: ["Quick Wash", "Delicate Wash", "Heavy Wash"], modeWritable: true,
    targetTemperature: null, currentTemperature: null, minTemp: 20, maxTemp: 90, step: 10, temperatureWritable: false,
    statusText: null, faultText: null, remainingMinutes: null, startAction: null, pauseAction: null, stopAction: null,
    powerEntityId: "switch.washer", modeEntityId: "select.washer_mode", temperatureEntityId: "climate.washer_temp",
    light: null, fanLevel: null, currentHumidity: null, symbolName: "washer", roomReading: false, heats: false,
    ...overrides,
  };
}

export type ApplianceFixtureOptions = DeviceMetaOverrides & Partial<Omit<ApplianceSpec, "kind">>;
export function makeApplianceDevice(overrides: ApplianceFixtureOptions = {}): SmartDevice {
  const { meta, kindRest } = splitMeta(overrides, {
    id: "did_appliance", name: "洗衣机", roomId: "room_living", roomName: "客厅", model: "xiaomi.washer.v1",
  });
  return { ...meta, kind: makeApplianceSpec(kindRest) };
}

export type GenericFixtureOptions = DeviceMetaOverrides & Partial<Omit<GenericSpec, "kind">>;
export function makeGenericDevice(overrides: GenericFixtureOptions = {}): SmartDevice {
  const deviceType = overrides.deviceType ?? "vendor-box";
  const { meta, kindRest } = splitMeta(overrides, {
    id: `did_${deviceType}`, name: deviceType, roomId: "room", roomName: "Room", model: `generic.${deviceType}`,
  });
  return {
    ...meta,
    kind: {
      kind: "generic", deviceType, typeTitle: deviceType, isOn: false, powerControl: null,
      isReadOnly: false, readouts: [], symbolName: null, ...kindRest,
    },
  };
}

export function makeFacetControl(overrides: Partial<FacetControl> & { id?: string; name?: string } = {}): FacetControl {
  const { id = "2.2", name = "speed", ...rest } = overrides;
  const serviceId = Number(id.split(".")[0]) || 2;
  const propPart = id.split(".")[1] ?? "1";
  const isAction = propPart.startsWith("a");
  const itemIid = Number(isAction ? propPart.slice(1) : propPart) || 1;
  return {
    id, name, kind: "toggle", serviceName: "setting", title: null, value: false, unit: null, scale: null,
    range: null, options: [], isWritable: true, writesByDefault: false, isHighValue: false,
    target: isAction
      ? { kind: "action", entityId: `miot:dev:${serviceId}:${itemIid}` }
      : { kind: "property", entityId: `miot:dev:${serviceId}`, piid: itemIid },
    ...rest,
  };
}
