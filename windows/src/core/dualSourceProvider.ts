import { miSceneAccount } from "./miCloud/scenes.js";
import {
  HaBlockedRequestError,
  acquireHaTransportLease,
  invokeHaWithLease,
  haConnectionScope,
  isHaBlockedRequestError,
} from "./haTransportGate.js";
import { HomeAssistantSynthesizer, type HAInvoke } from "./homeAssistant.js";
import type { ExecuteOptions, HomeCommandProvider } from "./homeProvider.js";
import { tr3, type LanguagePreference } from "./i18n.js";
import { MiAccountScope, type AccountScopedHomeOption, type AccountScopedSmartDevice,
} from "./miAccountsStore.js";
import { parseMiotActionAddress, parseMiotAddress } from "./miCloud/spec.js";
import type { MiDeviceRecord } from "./miCloudClient.js";
import { cameraSupportsLiveView, deviceEnvironmentReading, environmentReadingPriority, type ConnectionStatus, type DeviceCommand,
  type DeviceKind, type EnvironmentReading, type FacetControl, type HomeBackend, type HomeScene, type RoomCategory,
  type SmartDevice, type SynthesizedHome,
} from "./models.js";
import { defaultStorage } from "./pollingPolicy.js";
import { classifyControlFailure } from "./controlFailure.js";
import { CanonicalDeviceRegistry, type NativeCanonicalRegistry } from "./canonicalDeviceRegistry.js";

const SOURCE_FALLBACK_GRACE_MS = 15_000;

async function awakeTimeMs(): Promise<number | null> {
  const native = typeof window === "undefined" ? undefined : window.__TAURI_INTERNALS__;
  if (!native?.invoke) return performance.now();
  try {
    const now = await native.invoke<number | null>("awake_time_ms");
    return typeof now === "number" && Number.isFinite(now) ? now : null;
  } catch {
    return null;
  }
}

function isAuthenticationFailure(error: unknown): boolean {
  const kind = classifyControlFailure(error)?.kind;
  return kind === "sessionExpired" || kind === "tokenRejected" || kind === "signedOut";
}

export const PINNED_DEVICE_SOURCES_STORAGE_KEY = "menumijia.windows.pinnedDeviceSources.v1";
export { CanonicalDeviceRegistry, CANONICAL_DEVICE_REGISTRY_STORAGE_KEY } from "./canonicalDeviceRegistry.js";
export const ROOM_IDENTITY_REGISTRY_STORAGE_KEY = "menumijia.windows.roomIdentities.v1";
export const DUAL_SOURCE_ENABLED_STORAGE_KEY = "menumijia.windows.dualSourceEnabled.v1";

export type DeviceKindTag = DeviceKind["kind"];

export interface DeviceSourceIdentity { readonly dids: readonly string[];
  readonly macAddresses: readonly string[];
  readonly uniqueIds: readonly string[];
  readonly model: string;
  readonly name: string;
  readonly roomName: string;
  readonly kindTag: DeviceKindTag;
}

function sortedUnique(values: readonly string[]): string[] {
  return [...new Set(values.filter((v) => v.length > 0))].sort(); } 
function normalizeDisplayRoomName(raw: string, languagePreference?: LanguagePreference): string {
  if (isRoomUnassigned(raw)) {
    return tr3("全屋", "全屋", "Whole Home", undefined, languagePreference);
  }
  return raw.trim();
}
export function isRoomUnassigned(roomName: string): boolean { const name = roomName.trim();
  const lower = name.toLowerCase(); return (name === "" ||
    name === "全屋" ||
    name === "默认房间" ||
    name === "預設房間" ||
    name === "未分配" ||
    lower === "whole home" ||
    lower === "all rooms" ||
    lower === "default" ||
    lower === "default room" ||
    lower === "unassigned"
  );
}

export const DeviceIdentityNormalizer = {
  isDidLike(token: string): boolean { const value = token.trim().toLowerCase();
    if (!value) return false; if (value.startsWith("blt.") ||
      value.startsWith("group.") ||
      value.startsWith("miot.")
    ) { return true;
    }
    const dotIdx = value.indexOf("."); const head = dotIdx >= 0 ? value.slice(0, dotIdx) : value;
    return head.length >= 6 && /^\d+$/.test(head); }, 
    didCandidates(rawValues: readonly string[]): string[] { const candidates: string[] = [];
    for (const raw of rawValues) { const value = raw.trim().toLowerCase();
      if (!value) continue; if (this.isDidLike(value)) { candidates.push(value); }
      const groupMatch = /(?:^|[_:])group[_.]([a-z0-9]+)/i.exec(value);
      if (groupMatch?.[1]) { candidates.push(`group.${groupMatch[1].toLowerCase()}`); }
      const parts = value.split(/[_ :]+/);
      for (const part of parts) { if (this.isDidLike(part)) { candidates.push(part);
        }
      }
    }
    return sortedUnique(candidates); }, 
    macAddress(raw: string): string | null { const trimmed = raw.trim();
    if (!trimmed) return null; const isFormattedMac = /^[0-9a-fA-F]{2}(?:[:-][0-9a-fA-F]{2}){5}$/.test(trimmed) ||
      /^[0-9a-fA-F]{4}(?:\.[0-9a-fA-F]{4}){2}$/.test(trimmed) ||
      /^[0-9a-fA-F]{12}$/.test(trimmed);
    if (!isFormattedMac) return null; const hex = trimmed.replace(/[^0-9a-fA-F]/g, "").toLowerCase();
    if (hex.length !== 12) return null; if (hex === "000000000000" || hex === "ffffffffffff") return null; return hex;
  }, 
  normalizedRoomName(raw: string): string { return isRoomUnassigned(raw) ? "全屋" : raw.trim().toLowerCase();
  }, 
  normalizedToken(raw: string): string { return raw
      .toLowerCase()
      .replace(/[\s\p{P}\p{S}]+/gu, "");
  }, 
  sortedUnique,
} as const;

export function makeDeviceSourceIdentity(input: { readonly dids?: readonly string[];
  readonly macAddresses?: readonly string[];
  readonly uniqueIds?: readonly string[];
  readonly model?: string;
  readonly name?: string;
  readonly roomName?: string;
  readonly kindTag?: DeviceKindTag;
}): DeviceSourceIdentity { return {
    dids: sortedUnique((input.dids ?? []).map((v) => v.trim().toLowerCase())),
    macAddresses: sortedUnique((input.macAddresses ?? [])
        .map((v) => DeviceIdentityNormalizer.macAddress(v))
        .filter((v): v is string => v !== null)),
    uniqueIds: sortedUnique((input.uniqueIds ?? []).map((v) => v.trim().toLowerCase())),
    model: (input.model ?? "").trim(),
    name: (input.name ?? "").trim(),
    roomName: (input.roomName ?? "").trim(),
    kindTag: input.kindTag ?? "sensor",
  };
}

function stripTrackSuffix(deviceId: string): string { return deviceId.replace(/\.s\d+$/, "");
}

export function extractMiDeviceIdentities(records: readonly MiDeviceRecord[], synthesized: SynthesizedHome,
): Record<string, DeviceSourceIdentity> { const byDid = new Map<string, MiDeviceRecord>();
  for (const rec of records) { if (!byDid.has(rec.did)) byDid.set(rec.did, rec);
  }
  const out: Record<string, DeviceSourceIdentity> = {}; for (const device of synthesized.devices) {
    const slash = device.id.indexOf("/");
    const unscopedId = slash >= 0 ? device.id.slice(slash + 1) : device.id;
    const rec =
      byDid.get(device.id) ??
      byDid.get(stripTrackSuffix(device.id)) ??
      byDid.get(unscopedId) ??
      byDid.get(stripTrackSuffix(unscopedId));
    const did = rec?.did ?? stripTrackSuffix(unscopedId);
    const macs = rec && !rec.splitParentDid && rec.mac ? [rec.mac] : []; out[device.id] = makeDeviceSourceIdentity({
      dids: did ? [did] : [],
      macAddresses: macs,
      model: rec?.model ?? device.model,
      name: device.name,
      roomName: device.roomName,
      kindTag: device.kind.kind,
    });
  }
  return out; }

function readTuplePairs(raw: unknown): Array<[string, string]> { if (!Array.isArray(raw)) return [];
  const pairs: Array<[string, string]> = []; for (const item of raw) { if (Array.isArray(item) && item.length >= 2) {
      const k = typeof item[0] === "string" ? item[0] : ""; const v = typeof item[1] === "string" ? item[1] : "";
      if (k && v) pairs.push([k, v]);
    } else if (item && typeof item === "object") { const obj = item as Record<string, unknown>;
      const k = typeof obj["domain"] === "string" ? obj["domain"] : typeof obj["type"] === "string" ? obj["type"] : "";
      const v = typeof obj["id"] === "string" ? obj["id"] : typeof obj["value"] === "string" ? obj["value"] : "";
      if (k && v) pairs.push([k, v]); } } return pairs; } 
export function extractHADeviceIdentities(rawSnapshot: unknown, synthesized: SynthesizedHome,
): Record<string, DeviceSourceIdentity> { const devicesById = new Map<string, Record<string, unknown>>();
  const entitiesByDeviceId = new Map<string, Array<Record<string, unknown>>>();
  const entitiesByEntityId = new Map<string, Record<string, unknown>>(); 
  if (rawSnapshot && typeof rawSnapshot === "object" && !Array.isArray(rawSnapshot)) {
    const snap = rawSnapshot as Record<string, unknown>;
    if (Array.isArray(snap["devices"])) { for (const dev of snap["devices"]) {
        if (dev && typeof dev === "object" && !Array.isArray(dev)) { const rec = dev as Record<string, unknown>;
          if (typeof rec["id"] === "string" && rec["id"]) { devicesById.set(rec["id"], rec); } } } }
    if (Array.isArray(snap["entities"])) { for (const ent of snap["entities"]) {
        if (ent && typeof ent === "object" && !Array.isArray(ent)) { const rec = ent as Record<string, unknown>;
          const entityId = typeof rec["entity_id"] === "string" ? rec["entity_id"] : "";
          if (entityId) entitiesByEntityId.set(entityId, rec);
          if (rec["disabled_by"] != null || rec["hidden_by"] != null) continue;
          const devId = typeof rec["device_id"] === "string" ? rec["device_id"] : "";
          if (devId) { const list = entitiesByDeviceId.get(devId) ?? []; list.push(rec);
            entitiesByDeviceId.set(devId, list);
          }
        }
      }
    }
  }

  const out: Record<string, DeviceSourceIdentity> = {};
  for (const device of synthesized.devices) { const hashIdx = device.id.indexOf("#");
    const baseId = hashIdx >= 0 ? device.id.slice(0, hashIdx) : device.id;
    const splitEntityId = hashIdx >= 0 ? device.id.slice(hashIdx + 1) : null; const registry = devicesById.get(baseId);
    const entities = splitEntityId
      ? [entitiesByEntityId.get(splitEntityId)].filter((e): e is Record<string, unknown> => Boolean(e))
      : registry
        ? (entitiesByDeviceId.get(baseId) ?? [])
        : [entitiesByEntityId.get(device.id)].filter((e): e is Record<string, unknown> => Boolean(e));

    const rawDidValues: string[] = []; const rawMacValues: string[] = [];
    if (registry) { for (const [domainRaw, idValue] of readTuplePairs(registry["identifiers"])) {
        const domain = domainRaw.toLowerCase();
        if (domain.includes("xiaomi") || domain === "miio" || domain === "miot") { rawDidValues.push(idValue);
        } else if (domain === "mac") { rawMacValues.push(idValue);
        }
      }
      for (const [connType, connValue] of readTuplePairs(registry["connections"])) {
        if (connType.toLowerCase() === "mac") { rawMacValues.push(connValue); } } } const uniqueIds: string[] = [];
    for (const ent of entities) { const uid = typeof ent["unique_id"] === "string" ? ent["unique_id"].trim() : "";
      if (uid) { uniqueIds.push(uid); rawDidValues.push(uid); } }
    if (!registry && DeviceIdentityNormalizer.isDidLike(baseId)) { rawDidValues.push(baseId); } 
    out[device.id] = makeDeviceSourceIdentity({
      dids: DeviceIdentityNormalizer.didCandidates(rawDidValues),
      macAddresses: rawMacValues,
      uniqueIds,
      model: device.model,
      name: device.name,
      roomName: device.roomName,
      kindTag: device.kind.kind,
    });
  }
  return out; } 

export class RoomIdentityRegistry { public readonly idsByName: Record<string, string>;
  public readonly displayNames: Record<string, string>;

  constructor(idsByName: Readonly<Record<string, string>> = {}, displayNames: Readonly<Record<string, string>> = {},
  ) { this.idsByName = { ...idsByName };
    this.displayNames = { ...displayNames };
  }

  clone(): RoomIdentityRegistry { return new RoomIdentityRegistry(this.idsByName, this.displayNames);
  }

  static load(storage: Storage | null = defaultStorage()): RoomIdentityRegistry {
    if (!storage) return new RoomIdentityRegistry();
    try { const raw = storage.getItem(ROOM_IDENTITY_REGISTRY_STORAGE_KEY);
      if (!raw) return new RoomIdentityRegistry(); const parsed: unknown = JSON.parse(raw);
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) { return new RoomIdentityRegistry(); }
      const obj = parsed as Record<string, unknown>; const toStringRecord = (val: unknown): Record<string, string> => {
        if (!val || typeof val !== "object" || Array.isArray(val)) return {}; const res: Record<string, string> = {};
        for (const [k, v] of Object.entries(val as Record<string, unknown>)) {
          if (k && typeof v === "string" && v) res[k] = v; } return res; };
      return new RoomIdentityRegistry(toStringRecord(obj["idsByName"]), toStringRecord(obj["displayNames"]));
    } catch { return new RoomIdentityRegistry();
    }
  }

  save(storage: Storage | null = defaultStorage()): void { if (!storage) return;
    try { if (Object.keys(this.idsByName).length === 0 &&
        Object.keys(this.displayNames).length === 0
      ) { storage.removeItem(ROOM_IDENTITY_REGISTRY_STORAGE_KEY);
      } else { storage.setItem(ROOM_IDENTITY_REGISTRY_STORAGE_KEY, JSON.stringify({
            idsByName: this.idsByName,
            displayNames: this.displayNames,
          }));
      }
    } catch {
    }
  }
}

export function homeBackendShortTitle(backend: HomeBackend, preference?: LanguagePreference,
): string { if (backend === "homeAssistant") return "Home Assistant";
  return tr3("米家云端", "米家雲端", "Xiaomi Cloud", undefined, preference); } 
export function offlineFallbackBadgeText(preference?: LanguagePreference): string {
  return tr3("离线，临时兜底", "離線，暫時兜底", "Offline, fallback", undefined, preference); } 
export function currentSourceMenuTitle(activeBackend: HomeBackend, pinnedBackend: HomeBackend | null | undefined,
  fallbackActive: boolean, preference?: LanguagePreference,
): string { const activeTitle = homeBackendShortTitle(activeBackend, preference);
  if (pinnedBackend && pinnedBackend !== activeBackend && fallbackActive) {
    const pinnedTitle = homeBackendShortTitle(pinnedBackend, preference); return tr3("当前来源：{active}（{pinned}离线，临时兜底）",
      "目前來源：{active}（{pinned}離線，暫時兜底）", "Current source: {active} ({pinned} offline, fallback)",
      { active: activeTitle, pinned: pinnedTitle }, preference);
  }
  return tr3("当前来源：{active}", "目前來源：{active}", "Current source: {active}", { active: activeTitle }, preference); } 
function isValidHomeBackend(raw: unknown): raw is HomeBackend { return raw === "homeAssistant" || raw === "xiaomiCloud";
}

export class DeviceSourcePinBox { private pins: Record<string, HomeBackend>;

  constructor(initial: Readonly<Record<string, HomeBackend>> = {}) { this.pins = { ...initial };
  }

  get(): Record<string, HomeBackend> { return { ...this.pins };
  }

  getPin(deviceId: string): HomeBackend | null { return this.pins[deviceId] ?? null;
  }

  set(next: Readonly<Record<string, HomeBackend>>): void { const clean: Record<string, HomeBackend> = {};
    for (const [id, backend] of Object.entries(next)) { if (id && isValidHomeBackend(backend)) clean[id] = backend;
    }
    this.pins = clean;
  }
}

export class DeviceSourcePinStorage { private readonly box: DeviceSourcePinBox;
  private readonly onRecompute?: () => void;

  constructor(private readonly storage: Storage | null = defaultStorage(),
    options: { readonly initial?: Readonly<Record<string, HomeBackend>>;
      readonly onRecompute?: () => void;
    } = {}) { const loaded = options.initial ?? DeviceSourcePinStorage.load(storage);
    this.box = new DeviceSourcePinBox(loaded);
    this.onRecompute = options.onRecompute;
  }

  static load(storage: Storage | null = defaultStorage()): Record<string, HomeBackend> { if (!storage) return {};
    try { const raw = storage.getItem(PINNED_DEVICE_SOURCES_STORAGE_KEY);
      if (!raw) return {}; const parsed: unknown = JSON.parse(raw);
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};
      const out: Record<string, HomeBackend> = {};
      for (const [key, value] of Object.entries(parsed as Record<string, unknown>)) {
        if (key && isValidHomeBackend(value)) { out[key] = value; } } return out; } catch { return {}; } } 
  static save(pins: Readonly<Record<string, HomeBackend>>, storage: Storage | null = defaultStorage(),
  ): void { if (!storage) return;
    const clean: Record<string, HomeBackend> = {};
    for (const [key, value] of Object.entries(pins)) { if (key && isValidHomeBackend(value)) { clean[key] = value;
      }
    }
    try { if (Object.keys(clean).length === 0) { storage.removeItem(PINNED_DEVICE_SOURCES_STORAGE_KEY);
      } else { storage.setItem(PINNED_DEVICE_SOURCES_STORAGE_KEY, JSON.stringify(clean));
      }
    } catch {
    }
  }

  getAll(): Record<string, HomeBackend> { return this.box.get();
  }

  get(deviceId: string): HomeBackend | null { return this.box.getPin(deviceId);
  }

    pin(deviceId: string, backend: HomeBackend | null): Record<string, HomeBackend> {
    if (!deviceId) return this.box.get(); const next = this.box.get(); if (backend === null) { delete next[deviceId];
    } else if (isValidHomeBackend(backend)) { next[deviceId] = backend;
    }
    this.box.set(next);
    DeviceSourcePinStorage.save(next, this.storage);
    this.onRecompute?.();
    return this.box.get(); } setAll(next: Readonly<Record<string, HomeBackend>>): void { this.box.set(next);
    DeviceSourcePinStorage.save(this.box.get(), this.storage);
    this.onRecompute?.();
  }
}

export interface DualSourceInputSnapshot { readonly home: SynthesizedHome;
  readonly pollCapturedEpoch?: number;
  readonly identity?: string | null;
  readonly haScope?: string | null;
  readonly identities?: Readonly<Record<string, DeviceSourceIdentity>>;
  readonly outOfScopeIdentities?: readonly DeviceSourceIdentity[];
  readonly lightGroupOwners?: ReadonlyMap<string, string> | Readonly<Record<string, string>>;
  readonly homes?: readonly AccountScopedHomeOption[];
  readonly accountStatuses?: Readonly<Record<string, ConnectionStatus>>;
}

export interface DeviceMergeRoute { readonly backend: HomeBackend;
  readonly sourceDeviceId: string;
  readonly sourceDevice: AccountScopedSmartDevice;
  readonly alternateBackend: HomeBackend | null;
  readonly alternateDevice: AccountScopedSmartDevice | null;
  readonly pinnedBackend: HomeBackend | null;
    readonly fallbackActive: boolean;
    readonly fallbackLabel: string | null;
    readonly menuTitle: string;
}

export interface MergedSmartDevice extends AccountScopedSmartDevice { readonly sourceBackend?: HomeBackend;
  readonly pinnedBackend?: HomeBackend | null;
  readonly fallbackActive?: boolean;
  readonly fallbackLabel?: string | null;
}

export interface DeviceMergeResult {
  readonly home: Omit<SynthesizedHome, "devices"> & { readonly devices: MergedSmartDevice[] };
  readonly routes: Readonly<Record<string, DeviceMergeRoute>>;
  readonly deviceIdentities: Readonly<Record<string, DeviceSourceIdentity>>;
  readonly pollCapturedEpochs?: Readonly<Record<string, number>>;
  readonly deviceBackends: Readonly<Record<string, HomeBackend>>;
  readonly pairedDeviceIds: ReadonlySet<string>;
  readonly activeBackends: ReadonlySet<HomeBackend>;
  readonly canonical: CanonicalDeviceRegistry;
  readonly rooms: RoomIdentityRegistry;
  readonly haCanonicalIds: Readonly<Record<string, string>>;
  readonly miCanonicalIds: Readonly<Record<string, string>>;
  /** Canonical card id → the paired source id whose stored preferences lost the card (#24). */
  readonly preferenceAdoptions: Readonly<Record<string, string>>;
  readonly lightGroupOwners: Map<string, string>;
  readonly homes: readonly AccountScopedHomeOption[];
  readonly accountStatuses: Readonly<Record<string, ConnectionStatus>>;
}

interface Candidate { readonly backend: HomeBackend;
  device: AccountScopedSmartDevice;
  decisionOnline: boolean;
  readonly identity: DeviceSourceIdentity | null;
}

interface DraftCard { readonly winner: Candidate;
  readonly other: Candidate | null;
  readonly strongKeys: readonly string[];
  readonly fallbackKeys: readonly string[];
  readonly defaultPairedCanonical: string | null;
}

interface ResolvedCard { winner: Candidate;
  other: Candidate | null;
  readonly canonicalKeys: readonly string[];
  readonly haIdentityKeys: readonly string[];
  readonly chosenCanonical: string | null;
  readonly hadStaleCanonicalConflict: boolean;
}

class PairingState { readonly pairedHA = new Set<number>();
  readonly pairedMi = new Set<number>();
  readonly miIndexForHA = new Map<number, number>();

  pair(haIndex: number, miIndex: number): void { this.pairedHA.add(haIndex);
    this.pairedMi.add(miIndex);
    this.miIndexForHA.set(haIndex, miIndex);
  }
}

function sharesDID(a: DeviceSourceIdentity, b: DeviceSourceIdentity): boolean {
  if (a.dids.length === 0 || b.dids.length === 0) return false; const setB = new Set(b.dids);
  return a.dids.some((did) => setB.has(did)); } 
function sharesMAC(a: DeviceSourceIdentity, b: DeviceSourceIdentity): boolean {
  if (a.macAddresses.length === 0 || b.macAddresses.length === 0) return false; const setB = new Set(b.macAddresses);
  return a.macAddresses.some((mac) => setB.has(mac)); } 
function modelWitnessKey(identity: DeviceSourceIdentity): string | null {
  const token = DeviceIdentityNormalizer.normalizedToken(identity.model); if (!token) return null;
  const room = DeviceIdentityNormalizer.normalizedRoomName(identity.roomName);
  return `${room}|${token}`;
}
function nameWitnessKey(identity: DeviceSourceIdentity): string | null {
  const token = DeviceIdentityNormalizer.normalizedToken(identity.name); if (!token) return null;
  const room = DeviceIdentityNormalizer.normalizedRoomName(identity.roomName);
  return `${room}|${token}`;
}
function modelFallbackKey(identity: DeviceSourceIdentity): string | null {
  const token = DeviceIdentityNormalizer.normalizedToken(identity.model); if (!token) return null;
  const room = DeviceIdentityNormalizer.normalizedRoomName(identity.roomName);
  return `fallback-model:${room}|${token}|${identity.kindTag}`; } 
function nameFallbackKey(identity: DeviceSourceIdentity): string | null {
  const token = DeviceIdentityNormalizer.normalizedToken(identity.name); if (!token) return null;
  const room = DeviceIdentityNormalizer.normalizedRoomName(identity.roomName);
  return `fallback-name:${room}|${token}|${identity.kindTag}`; } 
interface WitnessKeyCounts {
  readonly model: Record<string, number>;
  readonly name: Record<string, number>;
}
function witnessKeyCounts(witnesses: readonly DeviceSourceIdentity[]): WitnessKeyCounts {
  const model: Record<string, number> = {};
  const name: Record<string, number> = {};
  for (const w of witnesses) {
    const mk = modelWitnessKey(w); if (mk) model[mk] = (model[mk] ?? 0) + 1;
    const nk = nameWitnessKey(w); if (nk) name[nk] = (name[nk] ?? 0) + 1;
  }
  return { model, name };
}
function fallbackKeyCounts(candidates: readonly Candidate[]): Record<string, number> {
  const counts: Record<string, number> = {}; for (const c of candidates) { if (!c.identity) continue;
    const mk = modelFallbackKey(c.identity); if (mk) counts[mk] = (counts[mk] ?? 0) + 1;
    const nk = nameFallbackKey(c.identity); if (nk) counts[nk] = (counts[nk] ?? 0) + 1; } return counts; } 
function uniqueFallbackKeys(identity: DeviceSourceIdentity | null, haCounts: Readonly<Record<string, number>>,
  miCounts: Readonly<Record<string, number>>, miWitnessCounts: WitnessKeyCounts): string[] { if (!identity) return [];
  const keys: string[] = []; const mk = modelFallbackKey(identity); const mwk = modelWitnessKey(identity);
  if (mk && (haCounts[mk] ?? 0) <= 1 && (miCounts[mk] ?? 0) + (mwk ? (miWitnessCounts.model[mwk] ?? 0) : 0) <= 1) { keys.push(mk); }
  const nk = nameFallbackKey(identity); const nwk = nameWitnessKey(identity);
  if (nk && (haCounts[nk] ?? 0) <= 1 && (miCounts[nk] ?? 0) + (nwk ? (miWitnessCounts.name[nwk] ?? 0) : 0) <= 1) { keys.push(nk);
  }
  return keys; } 
function deduplicatedPreservingOrder(keys: readonly string[]): string[] { const seen = new Set<string>();
  const out: string[] = []; for (const k of keys) { if (!seen.has(k)) { seen.add(k); out.push(k); } } return out; } 
function hasDistinctAccountScope(lhs: string, rhs: string): boolean { const lhsSlash = lhs.indexOf("/");
  const rhsSlash = rhs.indexOf("/"); if (lhsSlash < 0 || rhsSlash < 0) return false;
  return lhs.slice(0, lhsSlash) !== rhs.slice(0, rhsSlash); } 
function normalizeOwnersRecord(owners?: ReadonlyMap<string, string> | Readonly<Record<string, string>>,
): Record<string, string> { if (!owners) return {};
  if (owners instanceof Map) { const out: Record<string, string> = {}; for (const [k, v] of owners) out[k] = v;
    return out; } return { ...(owners as Readonly<Record<string, string>>) }; } 
function clampLightGroupDevice<T extends AccountScopedSmartDevice>(device: T,
  memberStates: ReadonlyArray<{ readonly isOnline: boolean; readonly isOn: boolean }>, forceOfflineAndOff = false,
): T { if (device.kind.kind !== "light") return device;
  if (forceOfflineAndOff) { return {
      ...device,
      isOnline: false,
      kind: { ...device.kind, isOn: false },
    };
  }
  if (memberStates.length === 0) return device; const anyOnline = memberStates.some((m) => m.isOnline);
  const anyOnlineAndOn = memberStates.some((m) => m.isOnline && m.isOn); return {
    ...device,
    isOnline: anyOnline,
    kind: { ...device.kind, isOn: anyOnlineAndOn },
  };
}

function reconcilePairedHALightGroups(haCandidates: Candidate[], miCandidates: readonly Candidate[],
  pairing: PairingState, miLightGroupOwners: Readonly<Record<string, string>>,
): void { const ownerEntries = Object.entries(miLightGroupOwners);
  if (ownerEntries.length === 0 || pairing.miIndexForHA.size === 0) return; 
  const memberMiIdsByGroup = new Map<string, string[]>();
  for (const [memberId, groupId] of ownerEntries) { const list = memberMiIdsByGroup.get(groupId) ?? [];
    list.push(memberId);
    memberMiIdsByGroup.set(groupId, list);
  }
  const miIndexById = new Map<string, number>();
  miCandidates.forEach((c, idx) => { if (!miIndexById.has(c.device.id)) miIndexById.set(c.device.id, idx);
  });
  const haIndexForMi = new Map<number, number>();
  for (const [haIdx, miIdx] of pairing.miIndexForHA) { if (!haIndexForMi.has(miIdx)) haIndexForMi.set(miIdx, haIdx);
  }

  for (const [haIdx, miIdx] of pairing.miIndexForHA) { const groupMi = miCandidates[miIdx]?.device;
    const haCandidate = haCandidates[haIdx]; if (!groupMi || groupMi.telemetryStale || !haCandidate || !groupMi.id.startsWith("group.")) continue;
    const memberMiIds = memberMiIdsByGroup.get(groupMi.id); if (!memberMiIds || memberMiIds.length === 0) continue; 
    const haLightMembers: Array<{ isOnline: boolean; isOn: boolean }> = [];
    const miLightMembers: Array<{ isOnline: boolean; isOn: boolean }> = [];
    for (const memberMiId of memberMiIds) { const miMemberIdx = miIndexById.get(memberMiId);
      if (miMemberIdx === undefined) continue; const miMember = miCandidates[miMemberIdx]!.device;
      if (!miMember.telemetryStale && miMember.kind.kind === "light") {
        miLightMembers.push({ isOnline: miMember.isOnline, isOn: miMember.kind.isOn });
      }
      const haMemberIdx = haIndexForMi.get(miMemberIdx);
      if (haMemberIdx !== undefined) { const haMember = haCandidates[haMemberIdx]!.device;
        if (haMember.kind.kind === "light") {
          haLightMembers.push({ isOnline: haMember.isOnline, isOn: haMember.kind.isOn });
        }
      }
    }

    const applyClamp = (next: AccountScopedSmartDevice): void => {
      haCandidate.decisionOnline = next.isOnline;
      haCandidate.device = haCandidate.device.telemetryStale ? { ...next, isOnline: false } : next;
    };
    if (haLightMembers.length > 0) { applyClamp(clampLightGroupDevice(haCandidate.device, haLightMembers)); }
    if (!groupMi.isOnline && miLightMembers.length > 0 && miLightMembers.every((m) => !m.isOnline)) {
      applyClamp(clampLightGroupDevice(haCandidate.device, [], true));
    } else if (haLightMembers.length === 0 &&
      groupMi.kind.kind === "light" &&
      !groupMi.kind.isOn &&
      miLightMembers.length > 0 &&
      miLightMembers.filter((m) => m.isOnline).every((m) => !m.isOn)
    ) { applyClamp(clampLightGroupDevice(haCandidate.device, miLightMembers));
    }
  }
}

export const DeviceDeduplicator = {
    capabilityScore(device: SmartDevice): number { const spec = device.kind;
    switch (spec.kind) { case "light": { let score = 0;
        if (spec.powerWritable !== false) score += 1;
        if (spec.brightnessWritable !== false && spec.brightnessPercent !== null) score += 1;
        if (spec.colorWritable !== false && spec.colorTempKelvin !== null) score += 1;
        if (spec.availableEffects.length > 0) score += 2; return score; } case "climate": { let score = 0;
        if (spec.powerWritable !== false) score += 1; if (spec.temperatureWritable !== false) score += 1;
        if (spec.availableModes.length > 0) score += 1; if (spec.availableFanModes.length > 0) score += 1;
        if ((spec.availableSwingModes?.length ?? 0) > 0) score += 1; if (spec.currentTemperature !== null) score += 1;
        return score; } case "fan": { let score = 0; if (spec.powerWritable !== false) score += 1;
        if (spec.speedWritable !== false && spec.percentage !== null) score += 1;
        if (spec.availablePresetModes.length > 0) score += 1; if (spec.isOscillating !== null) score += 1;
        if (spec.pm25Density != null) score += 1; if (spec.airQuality != null) score += 1;
        if (spec.temperature != null) score += 1; if (spec.humidity != null) score += 1;
        if (spec.filterLifePercent != null) score += 1; return score; } case "plug": { let score = 0;
        if (spec.powerWritable !== false) score += 1; if (spec.powerWatts !== null) score += 1;
        if (spec.energyKwh != null) score += 1; if (spec.childLockEntityId !== null) score += 1; return score; }
      case "vacuum": { let score = 0;
        if (spec.actionsWritable !== false) score += 2; if (spec.modeEntityId !== null) score += 1;
        if (spec.availableModes.length > 0) score += 1; if (spec.battery !== null) score += 1; return score; }
      case "speaker": { let score = 0;
        if (spec.mediaEntityId !== "") score += 1; if (spec.ttsActionId) score += 2;
        if (spec.directiveActionId) score += 2; if (spec.playMusicButtonId) score += 1;
        if (spec.stopAlarmButtonId) score += 1; if (spec.muteSwitchEntityId !== null) score += 1;
        if (spec.sleepModeEntityId !== null) score += 1; return score; }
      case "tv": { let score = 0;
        if (spec.turnOnButtonId !== null || Boolean(spec.powerOnActionId)) score += 1;
        if (spec.availableSources.length > 0) score += 1; return score; }
      case "humidifier": { let score = 0;
        if (spec.powerWritable) score += 1;
        if (spec.humidityWritable && spec.targetHumidity !== null) score += 1;
        if (spec.availableModes.length > 0) score += 1;
        if (spec.currentHumidity !== null) score += 1; return score; }
      case "camera": { let score = 0;
        if (spec.powerWritable !== false) score += 1; if (spec.availableNightShots.length > 0) score += 1;
        if (spec.motionDetectionEntityId !== null) score += 1; if (spec.streamEntityId !== null) score += 1;
        if (spec.snapshotPath != null && spec.snapshotPath !== "") score += 1; return score; }
      case "fridge": { let score = 0;
        if (spec.modeEntityId !== null) score += 1; if (spec.fridgeTargetEntityId !== null) score += 1;
        if (spec.freezerTargetEntityId !== null) score += 1;
        if (spec.fridgeCurrentTemp !== null || spec.freezerCurrentTemp !== null) score += 1; return score; }
      case "sensor":
        return 0; case "appliance": { let score = 0; if (spec.powerWritable) score += 1;
        if (spec.temperatureWritable) score += 1; if (spec.availableModes.length > 0) score += 1;
        if (spec.currentTemperature !== null) score += 1; if (spec.statusText !== null) score += 1;
        if (spec.startAction !== null || spec.pauseAction !== null || spec.stopAction !== null) { score += 1; }
        if (spec.fanLevel !== null) score += 1; if (spec.light !== null) score += 1; return score; }
      case "generic": { let score = spec.isReadOnly ? 0 : 1;
        score += spec.readouts.length;
        if (spec.powerControl !== null) score += 2; return score; } case "cover": { let score = 0;
        if (spec.openDescription !== null && spec.closeDescription !== null) score += 2;
        if (spec.positionWritable) score += 1; if (spec.batteryPercent !== null) score += 1; return score; } } }, 
  hasLiveView(device: SmartDevice, backend: HomeBackend): boolean {
    if (backend === "xiaomiCloud" || device.kind.kind !== "camera") return false;
    return cameraSupportsLiveView(device.kind);
  }, 
  merge(options: { readonly homeAssistant?: DualSourceInputSnapshot | null;
    readonly xiaomiCloud?: DualSourceInputSnapshot | null;
    readonly miConnected?: boolean;
    readonly canonical?: CanonicalDeviceRegistry;
    readonly registryNowMs?: number;
    readonly rooms?: RoomIdentityRegistry;
    readonly knownPreferenceIds?: ReadonlySet<string>;
    readonly pinnedBackends?: Readonly<Record<string, HomeBackend>>;
    readonly languagePreference?: LanguagePreference;
  }): DeviceMergeResult { const haInput = options.homeAssistant ?? null;
    const miInput = options.xiaomiCloud ?? null; const miConnected = options.miConnected ?? true;
    const knownPrefIds = options.knownPreferenceIds ?? new Set<string>();
    const pinnedBackends = options.pinnedBackends ?? {}; const toCandidates = (input: DualSourceInputSnapshot | null,
      backend: HomeBackend): Candidate[] => { if (!input) return [];
      const statuses = backend === "xiaomiCloud" && input.accountStatuses ? Object.values(input.accountStatuses) : [];
      const allAccountsDisconnected = statuses.length > 0 && statuses.every((s) => s.kind === "disconnected");
      const fallbackIdentities = input.identities ??
        (backend === "homeAssistant"
          ? extractHADeviceIdentities(null, input.home)
          : extractMiDeviceIdentities([], input.home));
      return input.home.devices.map((dev) => {
        const accountStatus = backend === "xiaomiCloud" && dev.accountId && input.accountStatuses
          ? input.accountStatuses[dev.accountId]
          : undefined;
        const sourceDisconnected = (backend === "xiaomiCloud" && !miConnected) || allAccountsDisconnected || (accountStatus !== undefined && accountStatus.kind !== "connected");
        const effectiveDev = sourceDisconnected || dev.telemetryStale === true ? { ...dev, isOnline: false, telemetryStale: true } : dev;
        return {
          backend,
          device: effectiveDev,
          decisionOnline: sourceDisconnected ? false : dev.isOnline,
          identity: fallbackIdentities[dev.id] ??
            makeDeviceSourceIdentity({
              dids: backend === "xiaomiCloud" ? [stripTrackSuffix(dev.id)] : DeviceIdentityNormalizer.didCandidates([dev.id]),
              model: dev.model,
              name: dev.name,
              roomName: dev.roomName,
              kindTag: dev.kind.kind,
            }),
        };
      });
    };

    const haCandidates = toCandidates(haInput, "homeAssistant");
    const miCandidates = toCandidates(miInput, "xiaomiCloud");
    const miWitnesses = (miInput?.outOfScopeIdentities ?? []).map((w) => makeDeviceSourceIdentity(w));
    const haFallbackCounts = fallbackKeyCounts(haCandidates);
    const miFallbackCounts = fallbackKeyCounts(miCandidates);
    const miWitnessCounts = witnessKeyCounts(miWitnesses);
    const pairing = new PairingState(); 
    const pairByHardwarePass = (predicate: (a: DeviceSourceIdentity, b: DeviceSourceIdentity) => boolean,
    ) => { for (let haIdx = 0; haIdx < haCandidates.length; haIdx += 1) { if (pairing.pairedHA.has(haIdx)) continue;
        const haIdentity = haCandidates[haIdx]!.identity; if (!haIdentity) continue; const matches: number[] = [];
        for (let miIdx = 0; miIdx < miCandidates.length; miIdx += 1) { if (pairing.pairedMi.has(miIdx)) continue;
          const miIdentity = miCandidates[miIdx]!.identity;
          if (miIdentity && predicate(haIdentity, miIdentity)) { matches.push(miIdx); } }
        if (matches.length === 1) { pairing.pair(haIdx, matches[0]!); } } }; pairByHardwarePass(sharesDID);
    pairByHardwarePass(sharesMAC);

    const blockedHA = new Set<number>();
    const accountedWitnesses = new Set<number>();
    if (miWitnesses.length > 0) {
      for (let haIdx = 0; haIdx < haCandidates.length; haIdx += 1) {
        if (pairing.pairedHA.has(haIdx)) continue;
        const haIdentity = haCandidates[haIdx]!.identity;
        if (!haIdentity) continue;
        const didMatches: number[] = [];
        for (let wIdx = 0; wIdx < miWitnesses.length; wIdx += 1) {
          if (sharesDID(haIdentity, miWitnesses[wIdx]!)) didMatches.push(wIdx);
        }
        if (didMatches.length > 0) {
          blockedHA.add(haIdx);
          for (const wIdx of didMatches) accountedWitnesses.add(wIdx);
          continue;
        }
        const macMatches: number[] = [];
        for (let wIdx = 0; wIdx < miWitnesses.length; wIdx += 1) {
          if (sharesMAC(haIdentity, miWitnesses[wIdx]!)) macMatches.push(wIdx);
        }
        if (macMatches.length > 0) {
          blockedHA.add(haIdx);
          if (macMatches.length === 1) accountedWitnesses.add(macMatches[0]!);
        }
      }
    }
    const remainingWitnesses = miWitnesses.filter((_, idx) => !accountedWitnesses.has(idx));

    const pairByFallbackGroups = (
      keyFn: (identity: DeviceSourceIdentity) => string | null,
      witnessKeyFn: (identity: DeviceSourceIdentity) => string | null,
    ) => {
      const blockedWitnessKeys = new Set<string>();
      for (const witness of remainingWitnesses) {
        const wk = witnessKeyFn(witness);
        if (wk) blockedWitnessKeys.add(wk);
      }
      const groups = new Map<string, { ha: number[]; mi: number[] }>();
      for (let haIdx = 0; haIdx < haCandidates.length; haIdx += 1) {
        if (pairing.pairedHA.has(haIdx) || blockedHA.has(haIdx)) continue;
        const identity = haCandidates[haIdx]!.identity; const key = identity ? keyFn(identity) : null;
        if (!key) continue; const g = groups.get(key) ?? { ha: [], mi: [] }; g.ha.push(haIdx); groups.set(key, g);
      }
      for (let miIdx = 0; miIdx < miCandidates.length; miIdx += 1) { if (pairing.pairedMi.has(miIdx)) continue;
        const identity = miCandidates[miIdx]!.identity; const key = identity ? keyFn(identity) : null;
        if (!key) continue; const g = groups.get(key) ?? { ha: [], mi: [] }; g.mi.push(miIdx); groups.set(key, g); }
      for (const groupKey of [...groups.keys()].sort()) { const g = groups.get(groupKey)!;
        if (g.ha.length !== 1 || g.mi.length !== 1) continue; const haIdx = g.ha[0]!; const miIdx = g.mi[0]!;
        if (pairing.pairedHA.has(haIdx) || pairing.pairedMi.has(miIdx)) continue;
        const miIdentity = miCandidates[miIdx]!.identity;
        const wk = miIdentity ? witnessKeyFn(miIdentity) : null;
        if (wk && blockedWitnessKeys.has(wk)) continue;
        pairing.pair(haIdx, miIdx);
      }
    };
    pairByFallbackGroups(modelFallbackKey, modelWitnessKey);
    pairByFallbackGroups(nameFallbackKey, nameWitnessKey);

    const miGroupOwnersRecord = normalizeOwnersRecord(miInput?.lightGroupOwners);
    reconcilePairedHALightGroups(haCandidates, miCandidates, pairing, miGroupOwnersRecord);

    const isFreshOnline = (c: Candidate): boolean => c.decisionOnline && !c.device.telemetryStale;
    const preferredCandidate = (ha: Candidate, mi: Candidate): Candidate => { const haDev = ha.device;
      const miDev = mi.device; const haFresh = isFreshOnline(ha); const miFresh = isFreshOnline(mi);
      if (haFresh !== miFresh) { return haFresh ? ha : mi; }
      if (ha.decisionOnline !== mi.decisionOnline) { return ha.decisionOnline ? ha : mi; }
      if (miDev.kind.kind === "appliance" && haDev.kind.kind === "climate") return mi;
      if (haDev.kind.kind === "appliance" && miDev.kind.kind === "climate") return ha;
      const haLive = this.hasLiveView(haDev, "homeAssistant"); const miLive = this.hasLiveView(miDev, "xiaomiCloud");
      if (haLive !== miLive) { return haLive ? ha : mi; } const haScore = this.capabilityScore(haDev);
      const miScore = this.capabilityScore(miDev); if (haScore !== miScore) { return haScore > miScore ? ha : mi; }
      return ha; }; 
    const isAlreadyShownByMiTracks = (haIdentity: DeviceSourceIdentity, requireFreshOnline: boolean): boolean => {
      const eligible = requireFreshOnline ? miCandidates.filter((mi) => mi.device.isOnline && !mi.device.telemetryStale) : miCandidates;
      if (eligible.filter((mi) => mi.identity !== null && sharesDID(haIdentity, mi.identity)).length >= 2) {
        return true;
      }
      const curtainTracks = eligible.filter((mi) => mi.identity !== null &&
          sharesMAC(haIdentity, mi.identity) &&
          mi.device.kind.kind === "cover" &&
          mi.device.kind.subtype === "curtain");
      if (curtainTracks.length < 2) return false; let sharedDids = new Set(curtainTracks[0]!.identity?.dids ?? []);
      for (let i = 1; i < curtainTracks.length; i += 1) {
        const nextDids = new Set(curtainTracks[i]!.identity?.dids ?? []);
        sharedDids = new Set([...sharedDids].filter((d) => nextDids.has(d)));
      }
      return sharedDids.size > 0; }; const pairStrongKeys = (ha: Candidate, mi: Candidate): string[] => { const keys = [
        `pair:${ha.device.id}|${mi.device.id}`,
        `ha:${ha.device.id}`,
        `mi:${mi.device.id}`,
      ];
      if (ha.identity && mi.identity) { const miDids = new Set(mi.identity.dids);
        for (const did of ha.identity.dids.filter((d) => miDids.has(d)).sort()) { keys.push(`did:${did}`);
        }
        const miMacs = new Set(mi.identity.macAddresses);
        for (const mac of ha.identity.macAddresses.filter((m) => miMacs.has(m)).sort()) { keys.push(`mac:${mac}`);
        }
      }
      return keys; }; const singleStrongKeys = (c: Candidate): string[] => { const keys = [
        c.backend === "homeAssistant" ? `ha:${c.device.id}` : `mi:${c.device.id}`,
      ];
      if (c.identity) { for (const did of c.identity.dids) keys.push(`did:${did}`);
        for (const mac of c.identity.macAddresses) keys.push(`mac:${mac}`);
      }
      return keys; }; const draftCards: DraftCard[] = [];
    for (let haIdx = 0; haIdx < haCandidates.length; haIdx += 1) { const ha = haCandidates[haIdx]!;
      const miIdx = pairing.miIndexForHA.get(haIdx); if (miIdx !== undefined) { const mi = miCandidates[miIdx]!;
        const winner = preferredCandidate(ha, mi); const other = winner.backend === "homeAssistant" ? mi : ha;
        const fallbackKeys = deduplicatedPreservingOrder([
          ...uniqueFallbackKeys(ha.identity, haFallbackCounts, miFallbackCounts, miWitnessCounts),
          ...uniqueFallbackKeys(mi.identity, haFallbackCounts, miFallbackCounts, miWitnessCounts),
        ]);
        const defaultPairedCanonical = knownPrefIds.has(mi.device.id) && !knownPrefIds.has(ha.device.id)
            ? mi.device.id
            : ha.device.id;
        draftCards.push({
          winner,
          other,
          strongKeys: pairStrongKeys(ha, mi),
          fallbackKeys,
          defaultPairedCanonical,
        });
      } else { if (ha.identity && isAlreadyShownByMiTracks(ha.identity, ha.device.isOnline && !ha.device.telemetryStale)) { continue;
        }
        draftCards.push({
          winner: ha,
          other: null,
          strongKeys: singleStrongKeys(ha),
          fallbackKeys: uniqueFallbackKeys(ha.identity, haFallbackCounts, miFallbackCounts, miWitnessCounts),
          defaultPairedCanonical: null,
        });
      }
    }
    for (let miIdx = 0; miIdx < miCandidates.length; miIdx += 1) { if (pairing.pairedMi.has(miIdx)) continue;
      const mi = miCandidates[miIdx]!; draftCards.push({
        winner: mi,
        other: null,
        strongKeys: singleStrongKeys(mi),
        fallbackKeys: uniqueFallbackKeys(mi.identity, haFallbackCounts, miFallbackCounts, miWitnessCounts),
        defaultPairedCanonical: null,
      });
    }

    const registryNow = options.registryNowMs ?? Date.now();
    const updatedCanonical = (options.canonical ?? new CanonicalDeviceRegistry()).clone();
    updatedCanonical.purge(registryNow);
    const haScope = haInput?.haScope;
    const haIdentityKeys = draftCards.map((card) => {
      const ha = card.winner.backend === "homeAssistant" ? card.winner : card.other;
      if (!haScope || ha?.backend !== "homeAssistant" || !ha.identity) return [];
      return ha.identity.uniqueIds.map((id) => "ha-unique:" + JSON.stringify([haScope, ha.device.kind.kind, id]));
    });
    const haIdentityCounts = new Map<string, number>();
    for (const keys of haIdentityKeys) {
      for (const key of keys) haIdentityCounts.set(key, (haIdentityCounts.get(key) ?? 0) + 1);
    }
    const haKeysFor = (index: number) => haIdentityKeys[index]!.filter((key) => haIdentityCounts.get(key) === 1);
    const existingMatches = draftCards.map((draft) => updatedCanonical.canonicalId(draft.strongKeys));
    const strongMatchFor = (draft: DraftCard, index: number): string | null => {
      const existing = existingMatches[index] ?? null;
      if (existing !== null) return existing;
      const aliases = new Set(haKeysFor(index).map((key) => updatedCanonical.canonicalId([key])));
      aliases.delete(null);
      if (aliases.size !== 1) return null;
      const id = aliases.values().next().value ?? null;
      return id === draft.winner.device.id || id === draft.other?.device.id ? null : id;
    };
    const updatedRooms = (options.rooms ?? new RoomIdentityRegistry()).clone(); 
    const cardFallbackCounts: Record<string, number> = {}; const strongClaimedCanonicals = new Set<string>();
    for (const [index, draft] of draftCards.entries()) { for (const k of draft.fallbackKeys) {
        cardFallbackCounts[k] = (cardFallbackCounts[k] ?? 0) + 1;
      }
      const strongMatch = strongMatchFor(draft, index);
      if (strongMatch) strongClaimedCanonicals.add(strongMatch); } 
    const memberCardIndicesById = new Map<string, Set<number>>();
    draftCards.forEach((draft, idx) => { const addIdx = (id: string) => {
        const s = memberCardIndicesById.get(id) ?? new Set<number>(); s.add(idx); memberCardIndicesById.set(id, s); };
      addIdx(draft.winner.device.id);
      if (draft.other) addIdx(draft.other.device.id); }); 
    const resolvedCards: ResolvedCard[] = draftCards.map((draft, idx) => {
      const validFallbackKeys = draft.fallbackKeys.filter((k) => cardFallbackCounts[k] === 1);
      const isFreeOfForeignMember = (candidateId: string): boolean => {
        const indices = memberCardIndicesById.get(candidateId); if (!indices) return true;
        for (const otherIdx of indices) { if (otherIdx !== idx) return false;
        }
        return true; }; const rawStrong = strongMatchFor(draft, idx);
      const strongMatch = rawStrong && isFreeOfForeignMember(rawStrong) ? rawStrong : null;
      const rawFallback = rawStrong === null ? updatedCanonical.canonicalId(validFallbackKeys, false) : null;
      const fallbackMatch = rawFallback &&
        !strongClaimedCanonicals.has(rawFallback) &&
        isFreeOfForeignMember(rawFallback)
          ? rawFallback
          : null;
      const hadStaleCanonicalConflict = (rawStrong !== null && strongMatch === null) ||
        (rawFallback !== null && fallbackMatch === null);
      const defaultPaired = draft.defaultPairedCanonical && isFreeOfForeignMember(draft.defaultPairedCanonical)
          ? draft.defaultPairedCanonical
          : null;
      // A single-source HA alias must stay scoped to its instance until a pair is observed.
      const recoveredFromScopedKey = !draft.other && existingMatches[idx] === null && rawStrong !== null;
      return {
        winner: draft.winner,
        other: draft.other,
        canonicalKeys: recoveredFromScopedKey ? [] : [...draft.strongKeys, ...validFallbackKeys],
        haIdentityKeys: haKeysFor(idx),
        chosenCanonical: strongMatch ?? fallbackMatch ?? defaultPaired,
        hadStaleCanonicalConflict,
      };
    });

    const pairedClaims: Record<string, number> = {}; const unpairedClaims: Record<string, number> = {};
    for (const card of resolvedCards) { if (!card.chosenCanonical) continue;
      if (card.other !== null) { pairedClaims[card.chosenCanonical] = (pairedClaims[card.chosenCanonical] ?? 0) + 1;
      } else { unpairedClaims[card.chosenCanonical] = (unpairedClaims[card.chosenCanonical] ?? 0) + 1;
      }
    }

    const ambiguousRoomNames = new Set<string>();
    if (miInput) {
      const roomIdsByScope = new Map<string, Set<string>>();
      const recordMiRoom = (name: string, id: string) => {
        if (!id || isRoomUnassigned(name)) return;
        const key = DeviceIdentityNormalizer.normalizedRoomName(name);
        if (!key) return;
        const owner = MiAccountScope.owner(id);
        const scopeKey = `${owner === null ? "single" : `acct:${owner}`}\0${key}`;
        let ids = roomIdsByScope.get(scopeKey);
        if (!ids) { ids = new Set<string>(); roomIdsByScope.set(scopeKey, ids); }
        ids.add(id);
        if (ids.size >= 2) ambiguousRoomNames.add(key);
      };
      for (const room of miInput.home.rooms) recordMiRoom(room.name, room.id);
      for (const dev of miInput.home.devices) recordMiRoom(dev.roomName, dev.roomId);
    }

    const collectRoomIdentities = (home?: SynthesizedHome) => { if (!home) return;
      const recordRoom = (name: string, id: string) => { const key = DeviceIdentityNormalizer.normalizedRoomName(name);
        if (!key || ambiguousRoomNames.has(key)) return; if (!updatedRooms.idsByName[key]) updatedRooms.idsByName[key] = id;
        if (isRoomUnassigned(name) || !updatedRooms.displayNames[key]) {
          updatedRooms.displayNames[key] = normalizeDisplayRoomName(name, options.languagePreference);
        } };
      for (const room of home.rooms) recordRoom(room.name, room.id);
      for (const dev of home.devices) recordRoom(dev.roomName, dev.roomId);
    };
    collectRoomIdentities(haInput?.home);
    collectRoomIdentities(miInput?.home);

    const mergedDevices: MergedSmartDevice[] = []; const routes: Record<string, DeviceMergeRoute> = {};
    const deviceIdentities: Record<string, DeviceSourceIdentity> = {};
    const deviceBackends: Record<string, HomeBackend> = {}; const pairedDeviceIds = new Set<string>();
    const miCanonicalIds: Record<string, string> = {}; const haCanonicalIds: Record<string, string> = {};
    const preferenceAdoptions: Record<string, string> = {};
    const usedCanonicalIds = new Set<string>(); 
    for (const card of resolvedCards) { const canUseCanonical = card.chosenCanonical
        ? card.other !== null
          ? pairedClaims[card.chosenCanonical] === 1 &&
            !usedCanonicalIds.has(card.chosenCanonical)
          : unpairedClaims[card.chosenCanonical] === 1 &&
            pairedClaims[card.chosenCanonical] === undefined &&
            !usedCanonicalIds.has(card.chosenCanonical)
        : false;

      let canonicalId: string;
      if (card.chosenCanonical && canUseCanonical) { updatedCanonical.assign(card.chosenCanonical, card.canonicalKeys);
        canonicalId = card.chosenCanonical;
      } else if (!usedCanonicalIds.has(card.winner.device.id)) { if ((card.other !== null ||
            card.chosenCanonical !== null ||
            card.hadStaleCanonicalConflict) &&
          card.canonicalKeys.length > 0
        ) { updatedCanonical.assign(card.winner.device.id, card.canonicalKeys);
        }
        canonicalId = card.winner.device.id;
      } else if (card.other && !usedCanonicalIds.has(card.other.device.id)) { canonicalId = card.other.device.id;
      } else { canonicalId = `${card.winner.backend}:${card.winner.device.id}`;
      }
      updatedCanonical.assign(canonicalId, card.haIdentityKeys);
      usedCanonicalIds.add(canonicalId);

      // Both sides of a pair can carry history (an HA-only period and a Mi-only period). Whichever
      // native id lost the canonical choice keeps its stored preferences orphaned; report it so the
      // host merges those onto the card (#24). A canonical id that is neither native id is
      // ambiguous, so nothing is reported.
      if (card.other !== null) {
        const winnerId = card.winner.device.id;
        const otherId = card.other.device.id;
        if (canonicalId === winnerId && knownPrefIds.has(otherId)) {
          preferenceAdoptions[canonicalId] = otherId;
        } else if (canonicalId === otherId && knownPrefIds.has(winnerId)) {
          preferenceAdoptions[canonicalId] = winnerId;
        }
      }

      const wasPaired = card.other !== null; const pinned = pinnedBackends[canonicalId] ?? null;
      if (pinned && card.other) { const pairList = [card.winner, card.other]; const winnerFresh = isFreshOnline(card.winner);
        const pinnedCandidate = pairList.find((c) => c.backend === pinned &&
            (isFreshOnline(c) || (!winnerFresh && (c.decisionOnline || !card.winner.decisionOnline))));
        if (pinnedCandidate && pinnedCandidate.backend !== card.winner.backend) { card.other = card.winner;
          card.winner = pinnedCandidate;
        }
      }

      if (wasPaired) pairedDeviceIds.add(canonicalId); for (const c of [card.winner, card.other]) { if (!c) continue;
        if (c.backend === "xiaomiCloud") miCanonicalIds[c.device.id] = canonicalId;
        if (c.backend === "homeAssistant") haCanonicalIds[c.device.id] = canonicalId; } 
      const winnerDev = card.winner.device; const otherDev = card.other?.device ?? null; let roomId = winnerDev.roomId;
      let roomName = winnerDev.roomName; if (otherDev &&
        isRoomUnassigned(roomName) &&
        !isRoomUnassigned(otherDev.roomName)
      ) { roomId = otherDev.roomId;
        roomName = otherDev.roomName;
      }
      const name = winnerDev.name.trim() === "" && otherDev ? otherDev.name : winnerDev.name;
      const model = winnerDev.model.trim() === "" && otherDev ? otherDev.model : winnerDev.model;
      const accountId = winnerDev.accountId ?? otherDev?.accountId;
      const accountLabel = winnerDev.accountLabel ?? otherDev?.accountLabel; 
      let roomKey = DeviceIdentityNormalizer.normalizedRoomName(roomName);
      if (roomKey && ambiguousRoomNames.has(roomKey)) {
        const miDev = card.winner.backend === "xiaomiCloud" ? winnerDev : otherDev;
        if (miDev && !isRoomUnassigned(miDev.roomName)) {
          roomId = miDev.roomId;
          roomName = miDev.roomName;
          roomKey = DeviceIdentityNormalizer.normalizedRoomName(roomName);
        }
      }
      if (roomKey && ambiguousRoomNames.has(roomKey)) {
        roomName = normalizeDisplayRoomName(roomName, options.languagePreference);
      } else if (roomKey) { if (!updatedRooms.idsByName[roomKey]) updatedRooms.idsByName[roomKey] = roomId;
        if (isRoomUnassigned(roomName) || !updatedRooms.displayNames[roomKey]) {
          updatedRooms.displayNames[roomKey] = normalizeDisplayRoomName(roomName, options.languagePreference);
        }
        const regRoomId = updatedRooms.idsByName[roomKey];
        if (regRoomId && !hasDistinctAccountScope(regRoomId, roomId)) { roomId = regRoomId; }
        const regDisplay = updatedRooms.displayNames[roomKey]; if (regDisplay) roomName = regDisplay; } 
      const pinnedSourceOffline = otherDev !== null
          ? !otherDev.isOnline
          : (pinned === "homeAssistant" && !haInput) || (pinned === "xiaomiCloud" && (!miInput || !miConnected));
      const fallbackActive = Boolean(
        pinned && pinned !== card.winner.backend && winnerDev.isOnline && pinnedSourceOffline);
      const fallbackLabel = fallbackActive
        ? offlineFallbackBadgeText(options.languagePreference)
        : null;

      const mergedCard: MergedSmartDevice = {
        id: canonicalId,
        name,
        roomId,
        roomName,
        model,
        isOnline: winnerDev.isOnline,
        kind: winnerDev.kind,
        sourceBackend: card.winner.backend,
        pinnedBackend: pinned,
        fallbackActive,
        ...(fallbackLabel !== null ? { fallbackLabel } : {}),
        ...(winnerDev.isSharedHome !== undefined
          ? { isSharedHome: winnerDev.isSharedHome }
          : {}),
        ...(accountId !== undefined ? { accountId } : {}),
        ...(accountLabel !== undefined ? { accountLabel } : {}),
        ...(winnerDev.telemetryStale ? { telemetryStale: true } : {}),
      };
      mergedDevices.push(mergedCard);

      routes[canonicalId] = {
        backend: card.winner.backend,
        sourceDeviceId: winnerDev.id,
        sourceDevice: winnerDev,
        alternateBackend: card.other?.backend ?? null,
        alternateDevice: otherDev,
        pinnedBackend: pinned,
        fallbackActive,
        fallbackLabel,
        menuTitle: currentSourceMenuTitle(card.winner.backend, pinned, fallbackActive, options.languagePreference),
      };
      const sourceIdentities = [card.winner.identity, card.other?.identity].filter(
        (ident): ident is DeviceSourceIdentity => ident != null,
      );
      if (sourceIdentities.length > 0) {
        deviceIdentities[canonicalId] = makeDeviceSourceIdentity({
          dids: sourceIdentities.flatMap((ident) => ident.dids),
          macAddresses: sourceIdentities.flatMap((ident) => ident.macAddresses),
          uniqueIds: sourceIdentities.flatMap((ident) => ident.uniqueIds),
          model: model || card.winner.identity?.model || card.other?.identity?.model || "",
          name: name || card.winner.identity?.name || card.other?.identity?.name || "",
          roomName: roomName || card.winner.identity?.roomName || card.other?.identity?.roomName || "",
          kindTag: mergedCard.kind.kind,
        });
      }
      deviceBackends[canonicalId] = card.winner.backend;
    }

    const mergedIdsSet = new Set(mergedDevices.map((d) => d.id));
    const translatedGroupOwners = new Map<string, string>();
    for (const [memberRaw, groupRaw] of Object.entries(miGroupOwnersRecord)) {
      const memberCanonical = miCanonicalIds[memberRaw]; const groupCanonical = miCanonicalIds[groupRaw];
      if (memberCanonical &&
        groupCanonical &&
        mergedIdsSet.has(memberCanonical) &&
        mergedIdsSet.has(groupCanonical)
      ) { translatedGroupOwners.set(memberCanonical, groupCanonical);
      }
    }

    if (translatedGroupOwners.size > 0) { const membersByGroup = new Map<string, AccountScopedSmartDevice[]>();
      const byId = new Map(mergedDevices.map((d) => [d.id, d]));
      for (const [memberId, groupId] of translatedGroupOwners) { const m = byId.get(memberId);
        if (!m) continue; const arr = membersByGroup.get(groupId) ?? []; arr.push(m); membersByGroup.set(groupId, arr);
      }
      for (let i = 0; i < mergedDevices.length; i += 1) { const dev = mergedDevices[i]!;
        const members = membersByGroup.get(dev.id); if (!members || dev.telemetryStale || dev.kind.kind !== "light") continue;
        const states = members
          .filter((m) => !m.telemetryStale && m.kind.kind === "light")
          .map((m) => ({
            isOnline: m.isOnline,
            isOn: m.kind.kind === "light" ? m.kind.isOn : false,
          }));
        if (states.length > 0) { mergedDevices[i] = clampLightGroupDevice(dev, states); } } } 
    const roomOrder = new Map<string, number>();
    const registerOrder = (rawName: string) => { const disp = normalizeDisplayRoomName(rawName, options.languagePreference);
      if (!roomOrder.has(disp)) roomOrder.set(disp, roomOrder.size); };
    for (const r of haInput?.home.rooms ?? []) registerOrder(r.name);
    for (const r of miInput?.home.rooms ?? []) registerOrder(r.name);
    for (const d of mergedDevices) registerOrder(d.roomName);

    const roomsById = new Map<string, { name: string; count: number }>();
    for (const dev of mergedDevices) { const cur = roomsById.get(dev.roomId);
      if (cur) { cur.count += 1; } else { roomsById.set(dev.roomId, { name: dev.roomName, count: 1 }); } }
    const mergedRooms: RoomCategory[] = [...roomsById.entries()]
      .map(([id, info]) => ({ id, name: info.name, deviceCount: info.count }))
      .sort((a, b) => (roomOrder.get(a.name) ?? 9999) - (roomOrder.get(b.name) ?? 9999));

    const haFacetsByCanonical: Record<string, readonly FacetControl[]> = {};
    for (const [srcId, controls] of Object.entries(haInput?.home.deviceFacets ?? {})) {
      const cid = haCanonicalIds[srcId] ?? srcId; if (mergedIdsSet.has(cid)) haFacetsByCanonical[cid] = controls; }
    const miFacetsByCanonical: Record<string, readonly FacetControl[]> = {};
    for (const [srcId, controls] of Object.entries(miInput?.home.deviceFacets ?? {})) {
      const cid = miCanonicalIds[srcId] ?? srcId; if (mergedIdsSet.has(cid)) miFacetsByCanonical[cid] = controls; }
    const mergedFacets: Record<string, readonly FacetControl[]> = {};
    for (const cid of mergedIdsSet) { const preferred = routes[cid]?.backend === "homeAssistant"
          ? (haFacetsByCanonical[cid] ?? miFacetsByCanonical[cid])
          : (miFacetsByCanonical[cid] ?? haFacetsByCanonical[cid]);
      if (preferred && preferred.length > 0) { mergedFacets[cid] = preferred; } } 
    const mergedReadings: EnvironmentReading[] = [...mergedDevices]
      .sort((a, b) => environmentReadingPriority(a.kind) - environmentReadingPriority(b.kind))
      .flatMap((dev) => { const r = deviceEnvironmentReading(dev);
        return r ? [r] : []; }); const scenes: HomeScene[] = [...(haInput?.home.scenes ?? []), ...(miInput?.home.scenes ?? [])];
    const sourceSnapshots = [
      ["homeAssistant", haInput],
      ["xiaomiCloud", miConnected ? miInput : null],
    ] as const;
    const activeBackends = new Set<HomeBackend>(
      sourceSnapshots.flatMap(([backend, snapshot]) => snapshot ? [backend] : []),
    );
    updatedCanonical.reconcile(usedCanonicalIds, registryNow);
    return {
      home: {
        devices: mergedDevices,
        rooms: mergedRooms,
        environmentReadings: mergedReadings,
        scenes,
        ...(Object.keys(mergedFacets).length > 0 ? { deviceFacets: mergedFacets } : {}),
      },
      routes,
      deviceIdentities,
      pollCapturedEpochs: Object.fromEntries(Object.entries(routes).flatMap(([id, route]) => {
        const captured = (route.backend === "homeAssistant" ? haInput : miInput)?.pollCapturedEpoch;
        return captured === undefined ? [] : [[id, captured]];
      })),
      deviceBackends,
      pairedDeviceIds,
      activeBackends,
      canonical: updatedCanonical,
      rooms: updatedRooms,
      haCanonicalIds,
      miCanonicalIds,
      preferenceAdoptions,
      lightGroupOwners: translatedGroupOwners,
      homes: miInput?.homes ?? [],
      accountStatuses: miInput?.accountStatuses ?? {},
    };
  },
} as const;

export function commandTargetBackend(command: DeviceCommand): HomeBackend { const entityId = command.entityId;
  if ((command.kind === "activateScene" && miSceneAccount(entityId) !== null) ||
    command.kind === "setMiotProperty" ||
    parseMiotAddress(entityId) !== null ||
    parseMiotActionAddress(entityId) !== null
  ) { return "xiaomiCloud";
  }
  return "homeAssistant";
}

export async function fetchHASnapshotWithIdentities(baseURL: string, token: string,
  invoke: HAInvoke = async (command, args) => {
    if (typeof window === "undefined" || !window.__TAURI_INTERNALS__?.invoke) {
      throw new Error("Home Assistant requires the Windows app");
    }
    return window.__TAURI_INTERNALS__.invoke(command, args); },
  userInitiated = false,
): Promise<{ readonly rawSnapshot: unknown;
  readonly home: SynthesizedHome;
  readonly identities: Record<string, DeviceSourceIdentity>;
}> {
  const lease = acquireHaTransportLease(baseURL, { token: token });
  if (!lease) {
    throw new HaBlockedRequestError(haConnectionScope(baseURL) ?? "ha:");
  }
  try {
    const rawSnapshot = await invokeHaWithLease<unknown>(lease, invoke, "ha_snapshot", {
      baseUrl: baseURL,
      token,
      ...(userInitiated ? { userInitiated } : {}),
    });
    if (!lease.isCurrent()) {
      throw new HaBlockedRequestError(lease.scope ?? "ha:");
    }
    const home = HomeAssistantSynthesizer.synthesize(rawSnapshot);
    const identities = extractHADeviceIdentities(rawSnapshot, home);
    return {
      rawSnapshot,
      home,
      identities,
    };
  } finally {
    lease.release();
  }
}
export interface DualSourceRefreshOutcome { readonly merged: DeviceMergeResult;
  readonly sourceStatuses: Readonly<Record<HomeBackend, ConnectionStatus>>;
  readonly haError: string | null;
  readonly miError: string | null;
  readonly aborted?: boolean;
}

export class DualSourceCoordinator { public canonical: CanonicalDeviceRegistry;
  public rooms: RoomIdentityRegistry;
  public readonly pinStorage: DeviceSourcePinStorage;
  private lastHA: DualSourceInputSnapshot | null = null;
  private lastMi: DualSourceInputSnapshot | null = null;
  private miGraceExpired = false;
  private lastKnownPrefIds: ReadonlySet<string> = new Set();
  private lastMerged: DeviceMergeResult | null = null;
  private mutationEpoch = 0;
  private readonly dropDeadlines: Partial<Record<HomeBackend, number>> = {};
  private fallbackTimer: ReturnType<typeof setTimeout> | undefined;
  private fallbackGeneration = 0;
  private registryLoad: Promise<void> | null = null;
  private registryRevision: number | null = null;
  private lastSavedRegistry: string | null = null;
  private registryWrites = Promise.resolve();
  private sourceStatuses: Record<HomeBackend, ConnectionStatus> = {
    homeAssistant: { kind: "connecting" },
    xiaomiCloud: { kind: "connecting" },
  };

  constructor(private readonly storage: Storage | null = defaultStorage(),
    private readonly options: {
      readonly onRecompute?: (merged: DeviceMergeResult) => void;
      readonly nativeRegistry?: NativeCanonicalRegistry;
      readonly awakeTimeMs?: () => number | null | Promise<number | null>;
    } = {}) { this.canonical = CanonicalDeviceRegistry.load(storage);
    this.rooms = RoomIdentityRegistry.load(storage);
    this.pinStorage = new DeviceSourcePinStorage(storage, {
      onRecompute: () => { const recomputed = this.recompute();
        if (recomputed) options.onRecompute?.(recomputed); },
    });
  }

  getLastMerged(): DeviceMergeResult | null { return this.lastMerged;
  }

  getLastHASnapshot(): DualSourceInputSnapshot | null { return this.lastHA;
  }

  /** Last Xiaomi input committed by `refreshParallel`. Dual-source merge only forwards Home
   * scenes to `merged.home.scenes`; account-specific callers can read them here. */
  getLastMiSnapshot(): DualSourceInputSnapshot | null { return this.lastMi;
  }

  reset(markMissing = true): void {
    this.mutationEpoch += 1;
    if (markMissing) this.markRegistryOrphaned();
    this.lastHA = null;
    this.lastMi = null;
    this.miGraceExpired = false;
    delete this.dropDeadlines.homeAssistant;
    delete this.dropDeadlines.xiaomiCloud;
    this.scheduleFallbackRecheck(null);
    this.lastMerged = null;
    this.sourceStatuses = {
      homeAssistant: { kind: "connecting" },
      xiaomiCloud: { kind: "connecting" },
    };
  }

  getSourceStatuses(): Readonly<Record<HomeBackend, ConnectionStatus>> { return { ...this.sourceStatuses };
  }

  async refreshParallel(options: { readonly fetchHA: () => Promise<DualSourceInputSnapshot | null>;
    readonly fetchMi: () => Promise<DualSourceInputSnapshot | null>;
    readonly knownPreferenceIds?: ReadonlySet<string>;
    readonly enabledMiAccountIds?: ReadonlySet<string>;
    readonly languagePreference?: LanguagePreference;
    readonly shouldCommit?: () => boolean;
  }): Promise<DualSourceRefreshOutcome> {
    const epochAtStart = this.mutationEpoch;
    const [[haSettled, miSettled]] = await Promise.all([
      Promise.allSettled([options.fetchHA(), options.fetchMi()]),
      this.loadRegistry(),
    ]);

    const now = (haSettled.status === "rejected" || miSettled.status === "rejected" ||
      (miSettled.status === "fulfilled" && Object.values(miSettled.value?.accountStatuses ?? {}).some(s => s.kind === "disconnected")))
      ? await this.readAwakeTime() : null;

    if (this.mutationEpoch !== epochAtStart || (options.shouldCommit && !options.shouldCommit())) {
      return {
        merged: this.lastMerged ?? DeviceDeduplicator.merge({}),
        sourceStatuses: { ...this.sourceStatuses },
        haError: null,
        miError: null,
        aborted: true,
      };
    }

    if (options.knownPreferenceIds) {
      this.lastKnownPrefIds = options.knownPreferenceIds;
    }

    let haError: string | null = null; let miError: string | null = null;
    const haDisabledReason = tr3("Home Assistant 已停用", "Home Assistant 已停用", "Home Assistant is turned off", undefined, options.languagePreference);
    const haWasTurnedOff =
      (haSettled.status === "fulfilled" && haSettled.value === null) ||
      (haSettled.status === "rejected" && isHaBlockedRequestError(haSettled.reason));
    if (haWasTurnedOff) {
      delete this.dropDeadlines.homeAssistant;
      this.lastHA = null;
      this.sourceStatuses.homeAssistant = {
        kind: "disconnected",
        reason: haDisabledReason,
      };
    } else if (haSettled.status === "fulfilled") {
      delete this.dropDeadlines.homeAssistant;
      this.lastHA = haSettled.value;
      this.sourceStatuses.homeAssistant = { kind: "connected" };
    } else {
      haError =
        haSettled.reason instanceof Error
          ? haSettled.reason.message
          : String(haSettled.reason);
      this.lastHA = this.keepWithinGrace("homeAssistant", this.lastHA, now, isAuthenticationFailure(haSettled.reason));
      this.sourceStatuses.homeAssistant = {
        kind: "disconnected",
        reason: haError,
      };
    }

    const miWasTurnedOff = miSettled.status === "fulfilled" && miSettled.value === null;
    if (miSettled.status === "fulfilled") {
      if (miSettled.value === null) {
        delete this.dropDeadlines.xiaomiCloud;
        this.lastMi = null;
        this.miGraceExpired = false;
        this.sourceStatuses.xiaomiCloud = {
          kind: "disconnected",
          reason: tr3("米家已停用", "米家已停用", "Xiaomi Home is turned off", undefined, options.languagePreference),
        };
      } else {
        const statuses = Object.values(miSettled.value.accountStatuses ?? {});
        const allDisconnected = statuses.length > 0 && statuses.every((s) => s.kind === "disconnected");
        if (allDisconnected) {
          const firstDisc = statuses.find(
            (s): s is Extract<ConnectionStatus, { readonly kind: "disconnected" }> => s.kind === "disconnected",
          );
          miError = firstDisc?.reason ?? "Xiaomi Cloud disconnected";
          const authFailed = statuses.some((s) => s.kind === "disconnected" && isAuthenticationFailure(s.reason));
          if (!authFailed) this.pruneDisallowedXiaomiAccounts(options.enabledMiAccountIds ?? new Set(Object.keys(miSettled.value.accountStatuses ?? {})));
          this.lastMi = this.keepWithinGrace("xiaomiCloud", this.lastMi, now, authFailed);
          this.sourceStatuses.xiaomiCloud = {
            kind: "disconnected",
            reason: miError,
          };
        } else {
          delete this.dropDeadlines.xiaomiCloud;
          this.miGraceExpired = false;
          this.lastMi = miSettled.value;
          this.sourceStatuses.xiaomiCloud = { kind: "connected" };
        }
      }
    } else { miError =
        miSettled.reason instanceof Error
          ? miSettled.reason.message
          : String(miSettled.reason);
      const authFailed = isAuthenticationFailure(miSettled.reason);
      if (!authFailed && options.enabledMiAccountIds) this.pruneDisallowedXiaomiAccounts(options.enabledMiAccountIds);
      this.lastMi = this.keepWithinGrace("xiaomiCloud", this.lastMi, now, authFailed);
      this.sourceStatuses.xiaomiCloud = {
        kind: "disconnected",
        reason: miError,
      };
    }

    if (now !== null || Object.keys(this.dropDeadlines).length === 0) this.scheduleFallbackRecheck(now, options.languagePreference);

    if (!this.lastHA && (!this.lastMi || this.miGraceExpired)) {
      if (haWasTurnedOff && miWasTurnedOff) {
        const emptyMerged = this.mergeCurrent(options.languagePreference);
        return {
          merged: emptyMerged,
          sourceStatuses: { ...this.sourceStatuses },
          haError: null,
          miError: null,
        };
      }
      if (this.lastMi) this.mergeCurrent(options.languagePreference);
      else { this.markRegistryOrphaned(); this.lastMerged = null; }
      throw new Error(haError ?? miError ?? "Both Home Assistant and Xiaomi Cloud failed");
    }

    const merged = this.mergeCurrent(options.languagePreference); return {
      merged,
      sourceStatuses: { ...this.sourceStatuses },
      haError,
      miError,
    };
  }

  private readAwakeTime(): number | null | Promise<number | null> {
    return (this.options.awakeTimeMs ?? awakeTimeMs)();
  }

  private keepWithinGrace(
    backend: HomeBackend,
    snapshot: DualSourceInputSnapshot | null,
    now: number | null,
    immediate: boolean,
  ): DualSourceInputSnapshot | null {
    const alreadyExpired = backend === "xiaomiCloud" && this.miGraceExpired;
    if (snapshot && !immediate && !alreadyExpired && now !== null) {
      const deadline = this.dropDeadlines[backend] ?? now + SOURCE_FALLBACK_GRACE_MS;
      if (now < deadline) {
        this.dropDeadlines[backend] = deadline;
        return snapshot;
      }
    }
    delete this.dropDeadlines[backend];
    if (backend === "xiaomiCloud") {
      if (snapshot && !immediate) { this.miGraceExpired = true; return snapshot; }
      this.miGraceExpired = false;
    }
    return null;
  }

  private scheduleFallbackRecheck(now: number | null, languagePreference?: LanguagePreference): void {
    const generation = ++this.fallbackGeneration;
    if (this.fallbackTimer !== undefined) clearTimeout(this.fallbackTimer);
    this.fallbackTimer = undefined;
    const deadline = Math.min(...Object.values(this.dropDeadlines));
    if (now === null || !Number.isFinite(deadline) || !this.options.onRecompute) return;

    this.fallbackTimer = setTimeout(async () => {
      const awake = await this.readAwakeTime();
      if (generation !== this.fallbackGeneration) return;
      let changed = false;
      for (const backend of ["homeAssistant", "xiaomiCloud"] as const) {
        const expires = this.dropDeadlines[backend];
        if (expires === undefined || (awake !== null && awake < expires)) continue;
        delete this.dropDeadlines[backend];
        if (backend === "homeAssistant") this.lastHA = null;
        else if (this.lastMi) this.miGraceExpired = true;
        changed = true;
      }
      this.scheduleFallbackRecheck(awake, languagePreference);
      if (changed) this.options.onRecompute?.(this.mergeCurrent(languagePreference));
    }, Math.max(1, deadline - now));
  }

  recompute(languagePreference?: LanguagePreference): DeviceMergeResult | null {
    if (!this.lastHA && !this.lastMi) return null;
    return this.mergeCurrent(languagePreference);
  }

  removeHomeAssistant(
    languagePreference?: LanguagePreference,
    options: { readonly reason?: "disabled" | "disconnected" } = {},
  ): DeviceMergeResult | null {
    this.mutationEpoch += 1;
    delete this.dropDeadlines.homeAssistant;
    this.lastHA = null;
    this.sourceStatuses.homeAssistant = {
      kind: "disconnected",
      reason:
        options.reason === "disconnected"
          ? tr3("Home Assistant 连接已断开", "Home Assistant 連線已中斷", "Home Assistant is disconnected", undefined, languagePreference)
          : tr3("Home Assistant 已停用", "Home Assistant 已停用", "Home Assistant is turned off", undefined, languagePreference),
    };
    if (!this.lastMi) {
      this.markRegistryOrphaned();
      this.lastMerged = null;
      return null;
    }
    return this.mergeCurrent(languagePreference);
  }

  private clearMiCache(): void {
    this.lastMi = null; this.miGraceExpired = false; delete this.dropDeadlines.xiaomiCloud;
    if (Object.keys(this.dropDeadlines).length === 0) this.scheduleFallbackRecheck(null);
  }

  removeXiaomiSource(): void {
    this.mutationEpoch += 1;
    this.clearMiCache();
    if (this.lastHA) {
      this.mergeCurrent();
    } else {
      this.markRegistryOrphaned();
      this.lastMerged = null;
    }
  }

  /**
   * Invalidates the cached Xiaomi snapshot when the user switches Mi homes so a failing or
   * delayed refresh cannot resurrect the previous home's devices via fallback grace, while
   * keeping Home Assistant devices and canonical pairings intact until the new home lands.
   */
  invalidateXiaomiForHomeSwitch(): void {
    this.mutationEpoch += 1;
    this.clearMiCache();
    this.sourceStatuses.xiaomiCloud = { kind: "connecting" };
  }

  /**
   * Non-mutating Stage-1 preview merge for a newly discovered Mi home device list before slow
   * property reads finish. Preserves `DeviceDeduplicator.merge` semantics without persisting
   * canonical or room registry mutations prematurely.
   */
  previewXiaomiSnapshot(
    mi: DualSourceInputSnapshot,
    languagePreference?: LanguagePreference,
  ): DeviceMergeResult {
    const state = this.canonical.state();
    return DeviceDeduplicator.merge({
      homeAssistant: this.lastHA,
      xiaomiCloud: mi,
      canonical: new CanonicalDeviceRegistry(state.assignments, state.orphanedAt, state.explicitlyDeleted),
      rooms: this.rooms.clone(),
      knownPreferenceIds: this.lastKnownPrefIds,
      pinnedBackends: this.pinStorage.getAll(),
      languagePreference,
    });
  }

  removeXiaomiAccount(
    accountId: string,
    languagePreference?: LanguagePreference,
    options: {
      readonly remainingEnabledCount?: number;
      readonly reason?: "disabled" | "signedOut";
      readonly survivingDevices?: ReadonlyMap<string, AccountScopedSmartDevice>;
      readonly survivingDeviceFacets?: Readonly<Record<string, readonly FacetControl[]>>;
      readonly survivingReadings?: readonly EnvironmentReading[];
      readonly survivingOutOfScopeIdentities?: readonly DeviceSourceIdentity[];
    } = {},
  ): DeviceMergeResult | null {
    if (!accountId) return null;
    this.mutationEpoch += 1;
    const defaultEmptyMiReason =
      options.reason === "signedOut"
        ? tr3("米家连接已断开", "米家連線已中斷", "Xiaomi Home is disconnected", undefined, languagePreference)
        : tr3("米家已停用", "米家已停用", "Xiaomi Home is turned off", undefined, languagePreference);
    if (!this.lastMi) {
      if (options.remainingEnabledCount === 0) this.clearMiCache();
      if (this.sourceStatuses.xiaomiCloud.kind === "connecting" || options.remainingEnabledCount === 0) {
        this.sourceStatuses.xiaomiCloud = { kind: "disconnected", reason: defaultEmptyMiReason };
      }
      return null;
    }

    const hadAccountStatuses = this.lastMi.accountStatuses !== undefined;
    const stripped = this.stripAccountFromMiSnapshot(this.lastMi, accountId, options);
    const remainingStatuses = Object.values(stripped.accountStatuses ?? {});
    const noRemainingAccounts =
      options.remainingEnabledCount !== undefined
        ? options.remainingEnabledCount <= 0
        : (!hadAccountStatuses || remainingStatuses.length === 0) &&
          stripped.home.devices.length === 0 &&
          (stripped.homes?.length ?? 0) === 0;

    if (noRemainingAccounts) {
      this.clearMiCache();
      this.sourceStatuses.xiaomiCloud = { kind: "disconnected", reason: defaultEmptyMiReason };
    } else {
      this.lastMi = stripped;
      if (remainingStatuses.length > 0 && !this.miGraceExpired && this.dropDeadlines.xiaomiCloud === undefined) {
        if (remainingStatuses.some((s) => s.kind === "connected")) {
          this.sourceStatuses.xiaomiCloud = { kind: "connected" };
        } else if (remainingStatuses.some((s) => s.kind === "connecting")) {
          this.sourceStatuses.xiaomiCloud = { kind: "connecting" };
        } else {
          const firstDisc = remainingStatuses.find(
            (s): s is Extract<ConnectionStatus, { readonly kind: "disconnected" }> => s.kind === "disconnected",
          );
          this.sourceStatuses.xiaomiCloud = {
            kind: "disconnected",
            reason:
              firstDisc?.reason ||
              tr3("米家连接已断开", "米家連線已中斷", "Xiaomi Home is disconnected", undefined, languagePreference),
          };
        }
      }
    }

    if (!this.lastHA && !this.lastMi) {
      this.markRegistryOrphaned();
      this.lastMerged = null;
      return null;
    }
    return this.mergeCurrent(languagePreference);
  }

  private stripAccountFromMiSnapshot(
    snapshot: DualSourceInputSnapshot, accountId: string,
    options: { readonly survivingDevices?: ReadonlyMap<string, AccountScopedSmartDevice>; readonly survivingDeviceFacets?: Readonly<Record<string, readonly FacetControl[]>>; readonly survivingReadings?: readonly EnvironmentReading[]; readonly survivingOutOfScopeIdentities?: readonly DeviceSourceIdentity[] } = {},
  ): DualSourceInputSnapshot {
    const isSurviving = (id: string): boolean => Boolean(options.survivingDevices?.has(id));
    const removedDeviceIds = new Set<string>();
    const isRemovedMiDevice = (id: string, devAccountId?: string): boolean => {
      if (isSurviving(id)) return false;
      return devAccountId === accountId || removedDeviceIds.has(id) || MiAccountScope.isOwned(id, accountId);
    };

    for (const dev of snapshot.home.devices) {
      const scoped = dev as AccountScopedSmartDevice;
      if (!isSurviving(scoped.id) && (scoped.accountId === accountId || MiAccountScope.isOwned(scoped.id, accountId))) {
        removedDeviceIds.add(scoped.id);
      }
    }
    for (const route of Object.values(this.lastMerged?.routes ?? {})) {
      if (
        route.backend === "xiaomiCloud" &&
        (route.sourceDevice.accountId === accountId || MiAccountScope.isOwned(route.sourceDeviceId, accountId))
      ) {
        if (!isSurviving(route.sourceDeviceId)) removedDeviceIds.add(route.sourceDeviceId);
        if (!isSurviving(route.sourceDevice.id)) removedDeviceIds.add(route.sourceDevice.id);
      }
      if (
        route.alternateBackend === "xiaomiCloud" &&
        route.alternateDevice &&
        !isSurviving(route.alternateDevice.id) &&
        (route.alternateDevice.accountId === accountId ||
          MiAccountScope.isOwned(route.alternateDevice.id, accountId))
      ) {
        removedDeviceIds.add(route.alternateDevice.id);
      }
    }

    const nextDevices = snapshot.home.devices
      .filter((dev) => {
        const scoped = dev as AccountScopedSmartDevice;
        return !isRemovedMiDevice(scoped.id, scoped.accountId);
      })
      .map((dev) => options.survivingDevices?.get(dev.id) ?? dev);
    const nextRooms = snapshot.home.rooms.filter((room) => !MiAccountScope.isOwned(room.id, accountId));
    const survivingReadingById = options.survivingReadings
      ? new Map(options.survivingReadings.map((r) => [r.id, r] as const))
      : null;
    const nextReadings = snapshot.home.environmentReadings
      .filter((reading) => !isRemovedMiDevice(reading.id))
      .map((reading) => survivingReadingById?.get(reading.id) ?? reading);
    const nextScenes = snapshot.home.scenes.filter(
      (scene) =>
        scene.accountId !== accountId &&
        !MiAccountScope.isOwned(scene.id, accountId) &&
        !MiAccountScope.isOwned(scene.entityId, accountId),
    );
    let nextDeviceFacets: Record<string, readonly FacetControl[]> | undefined;
    if (snapshot.home.deviceFacets || options.survivingDeviceFacets) {
      nextDeviceFacets = {};
      for (const [id, controls] of Object.entries(snapshot.home.deviceFacets ?? {})) {
        if (isRemovedMiDevice(id)) continue;
        if (isSurviving(id) && options.survivingDeviceFacets) {
          const updated = options.survivingDeviceFacets[id];
          if (updated && updated.length > 0) nextDeviceFacets[id] = updated;
        } else {
          nextDeviceFacets[id] = controls;
        }
      }
    }
    let nextIdentities: Record<string, DeviceSourceIdentity> | undefined;
    if (snapshot.identities) {
      nextIdentities = {};
      for (const [id, identity] of Object.entries(snapshot.identities)) {
        if (!isRemovedMiDevice(id)) nextIdentities[id] = identity;
      }
    }
    let nextLightGroupOwners: Map<string, string> | undefined;
    if (snapshot.lightGroupOwners) {
      nextLightGroupOwners = new Map<string, string>();
      const entries =
        snapshot.lightGroupOwners instanceof Map
          ? snapshot.lightGroupOwners.entries()
          : Object.entries(snapshot.lightGroupOwners);
      for (const [member, group] of entries) {
        if (!isRemovedMiDevice(member) && !isRemovedMiDevice(group)) {
          nextLightGroupOwners.set(member, group);
        }
      }
    }
    const nextHomes = snapshot.homes?.filter(
      (home) => home.accountId !== accountId && !MiAccountScope.isOwned(home.id, accountId),
    );
    let nextAccountStatuses: Record<string, ConnectionStatus> | undefined;
    if (snapshot.accountStatuses) {
      nextAccountStatuses = {};
      for (const [id, status] of Object.entries(snapshot.accountStatuses)) {
        if (id !== accountId) nextAccountStatuses[id] = status;
      }
    }
    const nextOutOfScopeIdentities =
      options.survivingOutOfScopeIdentities !== undefined
        ? [...options.survivingOutOfScopeIdentities]
        : snapshot.outOfScopeIdentities;
    return {
      ...snapshot,
      home: {
        rooms: nextRooms,
        devices: nextDevices,
        environmentReadings: nextReadings,
        scenes: nextScenes,
        ...(nextDeviceFacets !== undefined ? { deviceFacets: nextDeviceFacets } : {}),
      },
      ...(nextIdentities !== undefined ? { identities: nextIdentities } : {}),
      ...(nextOutOfScopeIdentities !== undefined ? { outOfScopeIdentities: nextOutOfScopeIdentities } : {}),
      ...(nextLightGroupOwners !== undefined ? { lightGroupOwners: nextLightGroupOwners } : {}),
      ...(nextHomes !== undefined ? { homes: nextHomes } : {}),
      ...(nextAccountStatuses !== undefined ? { accountStatuses: nextAccountStatuses } : {}),
    };
  }

  private pruneDisallowedXiaomiAccounts(allowed: ReadonlySet<string>): void {
    if (!this.lastMi) return;
    const present = new Set<string>(Object.keys(this.lastMi.accountStatuses ?? {}));
    for (const d of this.lastMi.home.devices) { const id = (d as AccountScopedSmartDevice).accountId ?? MiAccountScope.owner(d.id); if (id) present.add(id); }
    for (const s of this.lastMi.home.scenes) { const id = s.accountId ?? MiAccountScope.owner(s.id) ?? MiAccountScope.owner(s.entityId); if (id) present.add(id); }
    for (const h of this.lastMi.homes ?? []) { const id = h.accountId ?? MiAccountScope.owner(h.id); if (id) present.add(id); }
    for (const r of this.lastMi.home.rooms) { const id = MiAccountScope.owner(r.id); if (id) present.add(id); }
    if (allowed.size === 0 || (present.size > 0 && ![...present].some((id) => allowed.has(id)))) { this.clearMiCache(); return; }
    for (const id of present) if (!allowed.has(id) && this.lastMi) this.lastMi = this.stripAccountFromMiSnapshot(this.lastMi, id);
  }

  private loadRegistry(): Promise<void> {
    const native = this.options.nativeRegistry;
    if (!native) return Promise.resolve();
    this.registryLoad ??= native.load().then(({ registry, revision }) => {
      this.registryRevision = revision;
      if (registry !== null) {
        this.canonical = new CanonicalDeviceRegistry(registry.assignments, registry.orphanedAt, registry.explicitlyDeleted);
        this.lastSavedRegistry = JSON.stringify(this.canonical.state());
      }
    }).catch(() => {
      this.registryLoad = null;
    });
    return this.registryLoad;
  }

  private markRegistryOrphaned(): void {
    if (this.options.nativeRegistry && this.registryRevision === null) return;
    this.canonical.reconcile(new Set(), Date.now());
    this.saveRegistry();
  }

  private saveRegistry(): void {
    const native = this.options.nativeRegistry;
    if (!native) {
      this.canonical.save(this.storage);
      return;
    }
    const revision = this.registryRevision;
    if (revision === null) return;
    const state = this.canonical.state();
    const serialized = JSON.stringify(state);
    if (serialized === this.lastSavedRegistry) return;
    this.lastSavedRegistry = serialized;
    this.registryWrites = this.registryWrites.then(async () => {
      if (this.registryRevision !== revision || await native.save(state, revision)) return;
      this.canonical = new CanonicalDeviceRegistry();
      this.registryRevision = null;
      this.registryLoad = null;
      this.lastSavedRegistry = null;
      this.reset(false);
    }).catch(() => {
      if (this.lastSavedRegistry === serialized) this.lastSavedRegistry = null;
    });
  }

  async execute(command: DeviceCommand, executors: { readonly executeHA: (command: DeviceCommand) => Promise<void>;
    readonly executeMi: (command: DeviceCommand) => Promise<void>;
  }): Promise<HomeBackend> { const backend = commandTargetBackend(command);
    if (backend === "xiaomiCloud") {
      if (command.kind === "activateScene" && this.miGraceExpired) throw new Error("Xiaomi scene unavailable");
      await executors.executeMi(command);
    } else { await executors.executeHA(command); }
    return backend; } private mergeCurrent(languagePreference?: LanguagePreference): DeviceMergeResult {
    const merged = DeviceDeduplicator.merge({
      homeAssistant: this.lastHA,
      xiaomiCloud: this.lastMi,
      miConnected: !this.miGraceExpired,
      canonical: this.canonical,
      rooms: this.rooms,
      knownPreferenceIds: this.lastKnownPrefIds,
      pinnedBackends: this.pinStorage.getAll(),
      languagePreference,
    });
    this.canonical = merged.canonical;
    this.rooms = merged.rooms;
    this.saveRegistry();
    this.rooms.save(this.storage);
    this.lastMerged = merged;
    return merged; } } 
export class DualSourceHomeProvider implements HomeCommandProvider {
  constructor(
    private readonly dependencies: {
      readonly haProvider: HomeCommandProvider;
      readonly miProvider: HomeCommandProvider;
      readonly routes?: Readonly<Record<string, DeviceMergeRoute>>;
      readonly deviceIdForEntity?: (entityId: string) => string | null;
    },
  ) {}

  targetBackendFor(command: DeviceCommand): HomeBackend {
    const { routes, deviceIdForEntity } = this.dependencies;
    if (routes && deviceIdForEntity) {
      const deviceId = deviceIdForEntity(command.entityId);
      const routed = deviceId ? routes[deviceId]?.backend : undefined;
      if (routed && commandTargetBackend(command) === routed) return routed;
    }
    return commandTargetBackend(command);
  }

  async execute(command: DeviceCommand, options: ExecuteOptions = {}): Promise<boolean | null> {
    const backend = this.targetBackendFor(command);
    if (backend === "xiaomiCloud") {
      return this.dependencies.miProvider.execute(command, options);
    }
    return this.dependencies.haProvider.execute(command, options);
  }
}
