import { LocalIntentParser, normalizeSceneName } from "./assistant.js";
import type { DeviceMergeRoute } from "./dualSourceProvider.js";
import { pendingConnectionRemovalScopes } from "./connectionRemoval.js";
import {
  CAPABILITY_SELECTION_STORAGE_KEY,
  DISABLED_CONNECTIONS_STORAGE_KEY,
  haConnectionScope,
  readDisabledConnectionsStorage,
} from "./haTransportGate.js";
import { tr3, type LanguagePreference } from "./i18n.js";
import { MiAccountScope, makeMiAccount, miAccountId, type MiAccount } from "./miAccountsStore.js";
import type { MiSession } from "./miCloudClient.js";
import { allOffTargets, type DeviceIntent, type DeviceKind, type FacetControl, type HomeScene, type SmartDevice } from "./models.js";
import { planQuickAction, type QuickActionId } from "./quickActions.js";

export { CAPABILITY_SELECTION_STORAGE_KEY, DISABLED_CONNECTIONS_STORAGE_KEY, haConnectionScope };
export const MI_ACCOUNT_CAPABILITY_STORAGE_KEY = DISABLED_CONNECTIONS_STORAGE_KEY;

export type ConnectionCapabilityID = "xiaomi-cloud" | "home-assistant";
export type LaunchIdentityMode = "explicit" | "legacyPreserved" | "freshInstall" | "uncertainFallback";
export type ControlTargetKind = "device" | "scene";
export type ControlTargetRejectionReason =
  | { readonly code: "deviceNotFound" }
  | { readonly code: "sceneNotFound" }
  | { readonly code: "connectionDisabled"; readonly connection: ConnectionCapabilityID | null; readonly scope?: string | null }
  | { readonly code: "connectionScopeDisabled"; readonly connection: ConnectionCapabilityID | null; readonly scope: string }
  | { readonly code: "connectionUnavailable"; readonly connection: ConnectionCapabilityID | null; readonly scope: string };

export function controlTargetRejectionMessage(
  reason: ControlTargetRejectionReason,
  preference?: LanguagePreference,
): string {
  switch (reason.code) {
    case "deviceNotFound":
      return tr3("设备不存在", "裝置不存在", "Device not found", undefined, preference);
    case "sceneNotFound":
      return tr3("场景不存在", "場景不存在", "Scene not found", undefined, preference);
    case "connectionDisabled":
      if (reason.connection === "xiaomi-cloud") {
        return tr3("米家已停用", "米家已停用", "Xiaomi Home is turned off", undefined, preference);
      }
      if (reason.connection === "home-assistant") {
        return tr3("Home Assistant 已停用", "Home Assistant 已停用", "Home Assistant is turned off", undefined, preference);
      }
      return tr3("该连接已停用", "該連線已停用", "This connection is turned off", undefined, preference);
    case "connectionScopeDisabled":
      if (reason.connection === "xiaomi-cloud") {
        return tr3("该米家账号已停用", "該米家帳號已停用", "This Xiaomi account is turned off", undefined, preference);
      }
      if (reason.connection === "home-assistant") {
        return tr3("该 Home Assistant 连接已停用", "該 Home Assistant 連線已停用", "This Home Assistant connection is turned off", undefined, preference);
      }
      return tr3("该连接来源已停用", "該連線來源已停用", "This connection source is turned off", undefined, preference);
    case "connectionUnavailable":
      if (reason.connection === "xiaomi-cloud") {
        return tr3("米家暂不可用，部分设备暂无数据", "米家暫不可用，部分裝置暫無資料", "Xiaomi Home is temporarily unavailable", undefined, preference);
      }
      if (reason.connection === "home-assistant") {
        return tr3("Home Assistant 暂不可用，部分设备暂无数据", "Home Assistant 暫不可用，部分裝置暫無資料", "Home Assistant is temporarily unavailable", undefined, preference);
      }
      return tr3("该连接暂不可用", "該連線暫不可用", "This connection is temporarily unavailable", undefined, preference);
  }
}

export class CapabilityGateError extends Error {
  public readonly code = "CAPABILITY_GATE_REJECTED" as const;
  public readonly reason: ControlTargetRejectionReason;

  constructor(reason: ControlTargetRejectionReason, preference?: LanguagePreference) {
    super(controlTargetRejectionMessage(reason, preference && preference !== "system" ? preference : undefined));
    this.name = "CapabilityGateError";
    this.reason = reason;
  }
}

export function isCapabilityGateError(error: unknown): error is CapabilityGateError {
  return (
    error instanceof CapabilityGateError ||
    (typeof error === "object" &&
      error !== null &&
      (error as { code?: unknown }).code === "CAPABILITY_GATE_REJECTED" &&
      typeof (error as { reason?: unknown }).reason === "object" &&
      (error as { reason?: unknown }).reason !== null)
  );
}

const ENTITY_FIELDS = [
  "entityId", "switchEntityId", "childLockEntityId", "motionDetectionEntityId", "modeEntityId", "fridgeTargetEntityId",
  "freezerTargetEntityId", "mediaEntityId", "muteSwitchEntityId", "sleepModeEntityId", "ttsActionId", "directiveActionId",
  "playMusicButtonId", "stopAlarmButtonId",
  "turnOnButtonId", "powerOnActionId", "powerOffActionId", "powerEntityId", "temperatureEntityId",
] as const;

export interface StorageLike { getItem(k: string): string | null; setItem(k: string, v: string): void; removeItem?(k: string): void; }
export interface DisabledMiDeviceSnapshot { readonly id: string; readonly rawDid: string; readonly name: string; readonly deviceKind?: string; readonly accountId: string; readonly entityIds: readonly string[]; }
export interface DisabledMiSceneSnapshot { readonly id: string; readonly entityId?: string; readonly name: string; readonly accountId: string; }
export interface DisabledHaDeviceSnapshot { readonly id: string; readonly rawHaId: string; readonly name: string; readonly deviceKind?: string; readonly scope: string; readonly entityIds: readonly string[]; readonly aliasName?: string; }
export interface DisabledHaSceneSnapshot { readonly id: string; readonly entityId?: string; readonly name: string; readonly scope: string; }
export interface ParsedCapabilityStorageRecord {
  readonly migrationComplete: boolean;
  readonly disabledAccountIds: readonly string[];
  readonly disabledHaScopes: readonly string[];
  readonly knownDisabledDevices: readonly DisabledMiDeviceSnapshot[];
  readonly knownDisabledScenes: readonly DisabledMiSceneSnapshot[];
  readonly knownDisabledHaDevices: readonly DisabledHaDeviceSnapshot[];
  readonly knownDisabledHaScenes: readonly DisabledHaSceneSnapshot[];
}
export interface ResolveMiAccountSelectionOptions { readonly storage?: StorageLike | null; readonly accounts: readonly MiAccount[]; readonly haBaseURL?: string | null; readonly haToken?: string | null; readonly connectionMode?: string; readonly dualSourceEnabled?: boolean; readonly hasExistingPreferences?: boolean; readonly hasPersistedLocalData?: boolean; readonly identityReadFailure?: string | null; }
export interface MiAccountSelectionState {
  readonly mode: LaunchIdentityMode;
  readonly connectionStorageBlocked: boolean;
  readonly disabledAccountIds: ReadonlySet<string>;
  readonly disabledHaScopes: ReadonlySet<string>;
  readonly knownDisabledDevices: readonly DisabledMiDeviceSnapshot[];
  readonly knownDisabledScenes: readonly DisabledMiSceneSnapshot[];
  readonly knownDisabledHaDevices: readonly DisabledHaDeviceSnapshot[];
  readonly knownDisabledHaScenes: readonly DisabledHaSceneSnapshot[];
  persistIfMigrationReady(): boolean;
}
export interface HostCapabilityContextInput {
  readonly state: MiAccountSelectionState;
  readonly accounts: readonly MiAccount[];
  readonly devices: readonly SmartDevice[];
  readonly scenes: readonly HomeScene[];
  readonly haBaseURL?: string | null;
  readonly haToken?: string | null;
  readonly connectionMode: string;
  readonly dualSourceEnabled: boolean;
  readonly dualRoutes?: Readonly<Record<string, DeviceMergeRoute>>;
  readonly deviceOwners?: Readonly<Record<string, readonly string[]>>;
  readonly deviceAliases?: Readonly<Record<string, string>>;
}
export interface IndexedControlTarget {
  readonly id: string;
  readonly name: string;
  readonly connection: ConnectionCapabilityID | null;
  readonly sourceScope: string;
  readonly isSourceAvailable: boolean;
}

const isRecord = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);
const defaultStorage = (): StorageLike | null => { try { return typeof localStorage !== "undefined" ? localStorage : null; } catch { return null; } };
const effectivePref = (pref?: LanguagePreference): LanguagePreference | undefined => (pref && pref !== "system" ? pref : undefined);
export const miAccountScope = (accountId: string): string => (accountId.startsWith("mi:") ? accountId : `mi:${accountId}`);
const normalizeHaScopeString = (raw: string): string => haConnectionScope(raw) ?? (raw.startsWith("ha:") ? raw : `ha:${raw}`);
const stripHaCardPrefix = (id: string): string => (id.startsWith("ha:") ? id.slice(3) : id);

function parseDisabledDevice(raw: unknown): DisabledMiDeviceSnapshot | null {
  if (!isRecord(raw) || typeof raw["id"] !== "string" || !raw["id"] || typeof raw["rawDid"] !== "string" || !raw["rawDid"] ||
      typeof raw["name"] !== "string" || !raw["name"] || typeof raw["accountId"] !== "string" || !raw["accountId"] ||
      !Array.isArray(raw["entityIds"])) return null;
  const deviceKind =
    typeof raw["deviceKind"] === "string" && raw["deviceKind"]
      ? raw["deviceKind"]
      : typeof raw["category"] === "string" && raw["category"]
        ? raw["category"]
        : undefined;
  return {
    id: raw["id"],
    rawDid: raw["rawDid"],
    name: raw["name"],
    ...(deviceKind !== undefined ? { deviceKind } : {}),
    accountId: raw["accountId"],
    entityIds: raw["entityIds"].filter((x): x is string => typeof x === "string" && x.length > 0),
  };
}

function parseDisabledScene(raw: unknown): DisabledMiSceneSnapshot | null {
  if (!isRecord(raw) || typeof raw["id"] !== "string" || !raw["id"] || typeof raw["name"] !== "string" || !raw["name"] ||
      typeof raw["accountId"] !== "string" || !raw["accountId"]) return null;
  const entityId = typeof raw["entityId"] === "string" && raw["entityId"].length > 0 ? raw["entityId"] : undefined;
  return { id: raw["id"], ...(entityId !== undefined ? { entityId } : {}), name: raw["name"], accountId: raw["accountId"] };
}

function parseDisabledHaDevice(raw: unknown): DisabledHaDeviceSnapshot | null {
  if (!isRecord(raw) || typeof raw["id"] !== "string" || !raw["id"] || typeof raw["name"] !== "string" || !raw["name"] ||
      typeof raw["scope"] !== "string" || !raw["scope"] || !Array.isArray(raw["entityIds"])) return null;
  const rawHaId = typeof raw["rawHaId"] === "string" && raw["rawHaId"].length > 0 ? raw["rawHaId"] : stripHaCardPrefix(raw["id"]);
  const aliasName = typeof raw["aliasName"] === "string" && raw["aliasName"].trim().length > 0 ? raw["aliasName"].trim() : undefined;
  const deviceKind =
    typeof raw["deviceKind"] === "string" && raw["deviceKind"]
      ? raw["deviceKind"]
      : typeof raw["category"] === "string" && raw["category"]
        ? raw["category"]
        : undefined;
  return {
    id: raw["id"],
    rawHaId,
    name: raw["name"],
    ...(deviceKind !== undefined ? { deviceKind } : {}),
    scope: normalizeHaScopeString(raw["scope"]),
    entityIds: raw["entityIds"].filter((x): x is string => typeof x === "string" && x.length > 0),
    ...(aliasName !== undefined ? { aliasName } : {}),
  };
}

function parseDisabledHaScene(raw: unknown): DisabledHaSceneSnapshot | null {
  if (!isRecord(raw) || typeof raw["id"] !== "string" || !raw["id"] || typeof raw["name"] !== "string" || !raw["name"] ||
      typeof raw["scope"] !== "string" || !raw["scope"]) return null;
  const entityId = typeof raw["entityId"] === "string" && raw["entityId"].length > 0 ? raw["entityId"] : undefined;
  return {
    id: raw["id"],
    ...(entityId !== undefined ? { entityId } : {}),
    name: raw["name"],
    scope: normalizeHaScopeString(raw["scope"]),
  };
}

function readCapabilityStorage(storage: StorageLike | null) {
  const base = readDisabledConnectionsStorage(storage);
  if (!base.parsed) return { ...base, parsed: null as ParsedCapabilityStorageRecord | null };
  const val = base.parsed.rawRecord;
  return {
    ...base,
    parsed: {
      migrationComplete: base.parsed.migrationComplete,
      disabledAccountIds: base.parsed.disabledAccountIds,
      disabledHaScopes: base.parsed.disabledHaScopes,
      knownDisabledDevices: Array.isArray(val["knownDisabledDevices"]) ? val["knownDisabledDevices"].map(parseDisabledDevice).filter((x): x is DisabledMiDeviceSnapshot => x !== null) : [],
      knownDisabledScenes: Array.isArray(val["knownDisabledScenes"]) ? val["knownDisabledScenes"].map(parseDisabledScene).filter((x): x is DisabledMiSceneSnapshot => x !== null) : [],
      knownDisabledHaDevices: Array.isArray(val["knownDisabledHaDevices"]) ? val["knownDisabledHaDevices"].map(parseDisabledHaDevice).filter((x): x is DisabledHaDeviceSnapshot => x !== null) : [],
      knownDisabledHaScenes: Array.isArray(val["knownDisabledHaScenes"]) ? val["knownDisabledHaScenes"].map(parseDisabledHaScene).filter((x): x is DisabledHaSceneSnapshot => x !== null) : [],
    },
  };
}

let capabilitySelectionGeneration = 1;

export function getCapabilityGeneration(): number {
  return capabilitySelectionGeneration;
}

function writeCapabilityStorageRecord(storage: StorageLike | null, record: ParsedCapabilityStorageRecord, quarantineRaw: string | null): boolean {
  if (!storage) return false;
  try {
    if (quarantineRaw !== null) {
      const base = `${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable`;
      let key = base, suffix = 0;
      while (storage.getItem(key) !== null) key = `${base}.${++suffix}`;
      storage.setItem(key, quarantineRaw);
    }
    storage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, JSON.stringify({
      schemaVersion: 1,
      migrationComplete: record.migrationComplete,
      disabledMiAccountIds: [...new Set(record.disabledAccountIds)],
      ...(record.disabledHaScopes.length > 0 ? { disabledHaScopes: [...new Set(record.disabledHaScopes.map(normalizeHaScopeString))] } : {}),
      ...(record.knownDisabledDevices.length > 0 ? { knownDisabledDevices: record.knownDisabledDevices } : {}),
      ...(record.knownDisabledScenes.length > 0 ? { knownDisabledScenes: record.knownDisabledScenes } : {}),
      ...(record.knownDisabledHaDevices.length > 0 ? { knownDisabledHaDevices: record.knownDisabledHaDevices } : {}),
      ...(record.knownDisabledHaScenes.length > 0 ? { knownDisabledHaScenes: record.knownDisabledHaScenes } : {}),
    }));
    capabilitySelectionGeneration += 1;
    return true;
  } catch { return false; }
}

export function resolveMiAccountSelectionState(options: ResolveMiAccountSelectionOptions): MiAccountSelectionState {
  const storage = options.storage === undefined ? defaultStorage() : options.storage;
  const stored = readCapabilityStorage(storage);
  const miScopes = options.accounts.map((acc) => miAccountScope(acc.id));
  const haScope = haConnectionScope(options.haBaseURL, options.haToken);
  const includeHA = Boolean(haScope && (options.dualSourceEnabled || options.connectionMode === "homeAssistant" || options.connectionMode === undefined));
  const configuredScopes = [...miScopes, ...(includeHA && haScope ? [haScope] : [])];
  const disabledSet = new Set<string>(stored.parsed?.migrationComplete ? stored.parsed.disabledAccountIds.map(miAccountScope) : []);
  const disabledHaSet = new Set<string>(stored.parsed?.migrationComplete ? stored.parsed.disabledHaScopes.map(normalizeHaScopeString) : []);
  // An unfinished connection removal keeps its scope out of the enabled set until the cleanup
  // completes, so a restart cannot reconnect the connection that is still being removed (P2c-W).
  for (const scope of pendingConnectionRemovalScopes("mi", storage)) disabledSet.add(miAccountScope(scope));
  for (const scope of pendingConnectionRemovalScopes("ha", storage)) disabledHaSet.add(normalizeHaScopeString(scope));
  const connectionStorageBlocked = stored.readError || stored.corruptRaw !== null;
  const failure = options.identityReadFailure?.trim() || (stored.readError ? "capability_selection_read_error" : stored.corruptRaw !== null ? "corrupt_capability_selection_storage" : "");
  const mode: LaunchIdentityMode =
    failure.length > 0
      ? "uncertainFallback"
      : stored.parsed?.migrationComplete
        ? "explicit"
        : Boolean(options.hasExistingPreferences) || configuredScopes.length > 0 || Boolean(options.hasPersistedLocalData)
          ? "legacyPreserved"
          : "freshInstall";
  if (connectionStorageBlocked) {
    for (const scope of miScopes) disabledSet.add(scope);
    if (haScope) disabledHaSet.add(haScope);
  }
  return {
    mode,
    connectionStorageBlocked,
    disabledAccountIds: disabledSet,
    disabledHaScopes: disabledHaSet,
    knownDisabledDevices: stored.parsed?.knownDisabledDevices ?? [],
    knownDisabledScenes: stored.parsed?.knownDisabledScenes ?? [],
    knownDisabledHaDevices: stored.parsed?.knownDisabledHaDevices ?? [],
    knownDisabledHaScenes: stored.parsed?.knownDisabledHaScenes ?? [],
    persistIfMigrationReady(): boolean {
      if (mode === "uncertainFallback" || connectionStorageBlocked) return false;
      if (stored.parsed?.migrationComplete && !stored.fromLegacy) return true;
      return writeCapabilityStorageRecord(storage, {
        migrationComplete: true,
        disabledAccountIds: stored.parsed?.disabledAccountIds ?? [],
        disabledHaScopes: stored.parsed?.disabledHaScopes ?? [],
        knownDisabledDevices: stored.parsed?.knownDisabledDevices ?? [],
        knownDisabledScenes: stored.parsed?.knownDisabledScenes ?? [],
        knownDisabledHaDevices: stored.parsed?.knownDisabledHaDevices ?? [],
        knownDisabledHaScenes: stored.parsed?.knownDisabledHaScenes ?? [],
      }, null);
    },
  };
}

export const filterEnabledMiAccounts = (
  accounts: readonly MiAccount[],
  state: Pick<MiAccountSelectionState, "disabledAccountIds"> & { readonly connectionStorageBlocked?: boolean },
): MiAccount[] =>
  state.connectionStorageBlocked
    ? []
    : accounts.filter((acc) => !state.disabledAccountIds.has(miAccountScope(acc.id)));
export const isMiSessionEnabledInState = (
  session: MiSession,
  state: Pick<MiAccountSelectionState, "disabledAccountIds"> & { readonly connectionStorageBlocked?: boolean },
): boolean =>
  !state.connectionStorageBlocked && !state.disabledAccountIds.has(miAccountScope(miAccountId(session)));
export const isHaScopeEnabledInState = (
  scope: string | null | undefined,
  state: Pick<MiAccountSelectionState, "disabledHaScopes"> & { readonly connectionStorageBlocked?: boolean },
): boolean =>
  Boolean(scope && !state.connectionStorageBlocked && !state.disabledHaScopes.has(normalizeHaScopeString(scope)));

export interface CorruptSelectionRecoveryScope {
  readonly allConfiguredAccountIds: readonly string[];
  readonly allConfiguredHaScopes: readonly string[];
}

export function writeMiAccountSelectionMutation(options: {
  readonly storage?: StorageLike | null;
  readonly mutate: (prev: ParsedCapabilityStorageRecord) => ParsedCapabilityStorageRecord;
  readonly recoverFromCorrupt?: CorruptSelectionRecoveryScope;
}): boolean {
  const storage = options.storage === undefined ? defaultStorage() : options.storage;
  const current = readCapabilityStorage(storage);
  if (current.readError) return false;
  if (current.corruptRaw !== null) {
    if (!options.recoverFromCorrupt) return false;
    const disabledAccountIds = [
      ...new Set(options.recoverFromCorrupt.allConfiguredAccountIds.filter((x) => x.trim().length > 0).map(miAccountScope)),
    ];
    const disabledHaScopes = [
      ...new Set(options.recoverFromCorrupt.allConfiguredHaScopes.filter((x) => x.trim().length > 0).map(normalizeHaScopeString)),
    ];
    if (disabledAccountIds.length === 0 && disabledHaScopes.length === 0) return false;
    const recoveredBase: ParsedCapabilityStorageRecord = {
      migrationComplete: true,
      disabledAccountIds,
      disabledHaScopes,
      knownDisabledDevices: [],
      knownDisabledScenes: [],
      knownDisabledHaDevices: [],
      knownDisabledHaScenes: [],
    };
    return writeCapabilityStorageRecord(storage, { ...options.mutate(recoveredBase), migrationComplete: true }, current.corruptRaw);
  }
  const base: ParsedCapabilityStorageRecord = current.parsed ?? {
    migrationComplete: true,
    disabledAccountIds: [],
    disabledHaScopes: [],
    knownDisabledDevices: [],
    knownDisabledScenes: [],
    knownDisabledHaDevices: [],
    knownDisabledHaScenes: [],
  };
  return writeCapabilityStorageRecord(storage, options.mutate({ ...base, migrationComplete: true }), null);
}

export function removeSignedOutMiAccountFromSelection(accountId: string | null, storage?: StorageLike | null): void {
  const target = accountId ? miAccountScope(accountId) : null;
  writeMiAccountSelectionMutation({ storage, mutate: (prev) => ({
    ...prev,
    disabledAccountIds: target === null ? [] : prev.disabledAccountIds.filter((id) => miAccountScope(id) !== target),
    knownDisabledDevices: target === null ? [] : prev.knownDisabledDevices.filter((d) => miAccountScope(d.accountId) !== target),
    knownDisabledScenes: target === null ? [] : prev.knownDisabledScenes.filter((s) => miAccountScope(s.accountId) !== target),
  }) });
}

export function removeDisconnectedHaFromSelection(haScope?: string | null, storage?: StorageLike | null): void {
  const target = haScope ? normalizeHaScopeString(haScope) : null;
  writeMiAccountSelectionMutation({
    storage,
    mutate: (prev) => ({
      ...prev,
      disabledHaScopes: target === null ? [] : prev.disabledHaScopes.filter((s) => normalizeHaScopeString(s) !== target),
      knownDisabledHaDevices: target === null ? [] : prev.knownDisabledHaDevices.filter((d) => normalizeHaScopeString(d.scope) !== target),
      knownDisabledHaScenes: target === null ? [] : prev.knownDisabledHaScenes.filter((s) => normalizeHaScopeString(s.scope) !== target),
    }),
  });
}

export function queueMiAccountReenableFromLogin(
  accountId: string,
  options: { readonly storage?: StorageLike | null } = {},
): void {
  const targetScope = miAccountScope(accountId);
  writeMiAccountSelectionMutation({
    storage: options.storage,
    mutate: (prev) => ({
      ...prev,
      disabledAccountIds: prev.disabledAccountIds.filter((id) => miAccountScope(id) !== targetScope),
      knownDisabledDevices: prev.knownDisabledDevices.filter((d) => miAccountScope(d.accountId) !== targetScope),
      knownDisabledScenes: prev.knownDisabledScenes.filter((s) => miAccountScope(s.accountId) !== targetScope),
    }),
  });
}

export function clearDisabledConnectionSnapshots(options: {
  readonly completedMiScopes?: ReadonlySet<string>;
  readonly completedHaScopes?: ReadonlySet<string>;
  readonly storage?: StorageLike | null;
}): boolean {
  const miScopes = new Set([...(options.completedMiScopes ?? [])].map(miAccountScope));
  const haScopes = new Set([...(options.completedHaScopes ?? [])].map(normalizeHaScopeString));
  if (miScopes.size === 0 && haScopes.size === 0) return true;
  return writeMiAccountSelectionMutation({
    storage: options.storage,
    mutate: (prev) => ({
      ...prev,
      knownDisabledDevices:
        miScopes.size > 0
          ? prev.knownDisabledDevices.filter((d) => !miScopes.has(miAccountScope(d.accountId)))
          : prev.knownDisabledDevices,
      knownDisabledScenes:
        miScopes.size > 0
          ? prev.knownDisabledScenes.filter((s) => !miScopes.has(miAccountScope(s.accountId)))
          : prev.knownDisabledScenes,
      knownDisabledHaDevices:
        haScopes.size > 0
          ? prev.knownDisabledHaDevices.filter((d) => !haScopes.has(normalizeHaScopeString(d.scope)))
          : prev.knownDisabledHaDevices,
      knownDisabledHaScenes:
        haScopes.size > 0
          ? prev.knownDisabledHaScenes.filter((s) => !haScopes.has(normalizeHaScopeString(s.scope)))
          : prev.knownDisabledHaScenes,
    }),
  });
}

export function collectEntityIdsForDevice(device: SmartDevice, facets: readonly FacetControl[] = []): string[] {
  const rawHaId = stripHaCardPrefix(device.id);
  const ids = new Set<string>([device.id, MiAccountScope.localId(device.id), rawHaId]);
  const k = device.kind as unknown as Record<string, unknown>;
  for (const f of ENTITY_FIELDS) if (typeof k[f] === "string" && k[f]) ids.add(k[f] as string);
  for (const facet of facets) if (facet.target?.entityId) ids.add(facet.target.entityId);
  return [...ids];
}

export const snapshotDisabledMiDevice = (device: SmartDevice, accountId: string, facets: readonly FacetControl[] = []): DisabledMiDeviceSnapshot => ({
  id: device.id,
  rawDid: MiAccountScope.localId(device.id),
  name: device.name,
  deviceKind: device.kind.kind,
  accountId: miAccountScope(accountId),
  entityIds: collectEntityIdsForDevice(device, facets),
});

export const snapshotDisabledMiScene = (scene: HomeScene, accountId: string): DisabledMiSceneSnapshot => ({
  id: scene.id,
  ...(scene.entityId ? { entityId: scene.entityId } : {}),
  name: scene.name,
  accountId: miAccountScope(accountId),
});

export const snapshotDisabledHaDevice = (
  device: SmartDevice,
  haScope: string,
  facets: readonly FacetControl[] = [],
  aliasName?: string | null,
): DisabledHaDeviceSnapshot => {
  const trimmedAlias = typeof aliasName === "string" && aliasName.trim().length > 0 ? aliasName.trim() : undefined;
  return {
    id: device.id,
    rawHaId: stripHaCardPrefix(device.id),
    name: device.name,
    deviceKind: device.kind.kind,
    scope: normalizeHaScopeString(haScope),
    entityIds: collectEntityIdsForDevice(device, facets),
    ...(trimmedAlias !== undefined ? { aliasName: trimmedAlias } : {}),
  };
};

export const snapshotDisabledHaScene = (scene: HomeScene, haScope: string): DisabledHaSceneSnapshot => ({
  id: scene.id,
  ...(scene.entityId ? { entityId: scene.entityId } : {}),
  name: scene.name,
  scope: normalizeHaScopeString(haScope),
});

export function resolveDeviceMiAccountOwner(options: {
  readonly device: SmartDevice;
  readonly accounts: readonly MiAccount[];
  readonly deviceOwners?: Readonly<Record<string, readonly string[]>>;
  readonly dualRoute?: DeviceMergeRoute;
  readonly connectionMode?: string;
  readonly dualSourceEnabled?: boolean;
  readonly disabledAccountIds?: ReadonlySet<string>;
  readonly disablingAccountId?: string | null;
}): string | null {
  const { device, accounts, deviceOwners, dualRoute, connectionMode, dualSourceEnabled, disabledAccountIds, disablingAccountId } = options;
  if (!dualSourceEnabled && connectionMode !== undefined && connectionMode !== "xiaomiCloud") {
    return null;
  }
  if ((device.sourceBackend === "homeAssistant" || device.id.startsWith("ha:")) && !dualRoute) {
    return null;
  }
  const scoped = MiAccountScope.owner(device.id);
  if (scoped) return scoped;

  const candidates: string[] = [];
  const addCandidate = (id: string | null | undefined): void => {
    if (id && !candidates.includes(id)) candidates.push(id);
  };
  const addOwnersForId = (id: string | null | undefined): void => {
    if (!id || !deviceOwners) return;
    for (const owner of deviceOwners[id] ?? []) addCandidate(owner);
    const local = MiAccountScope.localId(id);
    if (local !== id) {
      for (const owner of deviceOwners[local] ?? []) addCandidate(owner);
    }
  };

  if (device.accountId) addCandidate(device.accountId);
  addOwnersForId(device.id);
  if (dualRoute) {
    if (dualRoute.backend === "xiaomiCloud") {
      addCandidate(dualRoute.sourceDevice.accountId ?? MiAccountScope.owner(dualRoute.sourceDeviceId));
      addOwnersForId(dualRoute.sourceDevice.id);
      addOwnersForId(dualRoute.sourceDeviceId);
    }
    if (dualRoute.alternateBackend === "xiaomiCloud" && dualRoute.alternateDevice) {
      addCandidate(dualRoute.alternateDevice.accountId ?? MiAccountScope.owner(dualRoute.alternateDevice.id));
      addOwnersForId(dualRoute.alternateDevice.id);
    }
    if (candidates.length === 0) {
      if (dualRoute.backend === "xiaomiCloud" || (dualRoute.alternateBackend === "xiaomiCloud" && dualRoute.alternateDevice)) {
        return accounts[0]?.id ?? null;
      }
      return null;
    }
  }

  if (candidates.length > 0) {
    const disabledScopes = new Set([...(disabledAccountIds ?? [])].map(miAccountScope));
    const disablingScope = disablingAccountId ? miAccountScope(disablingAccountId) : null;
    const knownScopes = new Set(accounts.map((acc) => miAccountScope(acc.id)));
    const isKnown = (id: string): boolean => knownScopes.size === 0 || knownScopes.has(miAccountScope(id));
    const survivingEnabled = candidates.find(
      (id) => isKnown(id) && !disabledScopes.has(miAccountScope(id)) && miAccountScope(id) !== disablingScope,
    );
    if (survivingEnabled) return survivingEnabled;
    const enabledBefore = candidates.find((id) => isKnown(id) && !disabledScopes.has(miAccountScope(id)));
    if (enabledBefore) return enabledBefore;
    return candidates[0]!;
  }

  if (dualSourceEnabled && connectionMode === "homeAssistant" && device.sourceBackend !== "xiaomiCloud") {
    return null;
  }
  return device.sourceBackend === "homeAssistant" ? null : (accounts[0]?.id ?? null);
}

export function resolveSceneMiAccountOwner(options: {
  readonly scene: HomeScene;
  readonly accounts: readonly MiAccount[];
  readonly connectionMode: string;
  readonly dualSourceEnabled: boolean;
  readonly haBaseURL?: string | null;
  readonly haToken?: string | null;
}): string | null {
  if (options.connectionMode === "demo" && !options.dualSourceEnabled) return null;
  const haScope = haConnectionScope(options.haBaseURL, options.haToken);
  const explicitMiOwner =
    options.scene.accountId ??
    MiAccountScope.owner(options.scene.id) ??
    MiAccountScope.owner(options.scene.entityId) ??
    (options.scene.sourceBackend === "xiaomiCloud" ||
    (!options.scene.sourceBackend &&
      !options.scene.id.startsWith("scene.") &&
      !options.scene.entityId.startsWith("scene.") &&
      (/^\d+\.\d+\./.test(options.scene.entityId) || options.scene.entityId.startsWith("miot:")))
      ? (options.accounts[0]?.id ?? null)
      : null);
  const useSceneHa =
    options.connectionMode === "homeAssistant" && !options.dualSourceEnabled
      ? true
      : Boolean(
          options.dualSourceEnabled &&
            haScope &&
            options.scene.sourceBackend !== "xiaomiCloud" &&
            (!explicitMiOwner || options.scene.sourceBackend === "homeAssistant"),
        );
  if (useSceneHa) return null;
  return explicitMiOwner ?? options.accounts[0]?.id ?? null;
}

export function buildIndexedCapabilityDevices(input: HostCapabilityContextInput): {
  readonly indexedDevices: IndexedControlTarget[];
  readonly sceneRefs: IndexedControlTarget[];
} {
  const haScope = haConnectionScope(input.haBaseURL, input.haToken);
  const isCurrentHaDisabled = Boolean(haScope && input.state.disabledHaScopes.has(haScope));
  const indexedDevices: IndexedControlTarget[] = [];
  const seenIds = new Set<string>();
  for (const dev of input.devices) {
    if (seenIds.has(dev.id)) continue;
    if (dev.id.startsWith("adapter:")) {
      seenIds.add(dev.id);
      indexedDevices.push({ id: dev.id, name: dev.name, connection: null, sourceScope: "local", isSourceAvailable: true });
      continue;
    }
    const route = input.dualRoutes?.[dev.id];
    const miOwner = resolveDeviceMiAccountOwner({
      device: dev,
      accounts: input.accounts,
      connectionMode: input.connectionMode,
      dualSourceEnabled: input.dualSourceEnabled,
      disabledAccountIds: input.state.disabledAccountIds,
      ...(input.deviceOwners ? { deviceOwners: input.deviceOwners } : {}),
      ...(route ? { dualRoute: route } : {}),
    });
    const isPureHaDevice =
      !miOwner &&
      Boolean(
        haScope &&
          (route?.backend === "homeAssistant" ||
            (!route && (dev.sourceBackend === "homeAssistant" || dev.id.startsWith("ha:")))),
      );
    const hasEnabledHaFallback = Boolean(
      input.dualSourceEnabled &&
        haScope &&
        !isCurrentHaDisabled &&
        (route?.backend === "homeAssistant" ||
          (route?.alternateBackend === "homeAssistant" && route.alternateDevice !== null) ||
          (!route && dev.sourceBackend === "homeAssistant")),
    );
    const useHa = input.connectionMode === "homeAssistant" && !input.dualSourceEnabled
      ? true
      : isPureHaDevice ||
        (hasEnabledHaFallback &&
          (!miOwner || input.state.disabledAccountIds.has(miAccountScope(miOwner))));
    const ownerId = miOwner ?? input.accounts[0]?.id ?? null;
    const connection = input.connectionMode === "demo" && !input.dualSourceEnabled ? null : useHa ? (haScope ? ("home-assistant" as const) : null) : (ownerId ? ("xiaomi-cloud" as const) : null);
    const sourceScope = connection === null ? "demo" : connection === "home-assistant" ? haScope! : miAccountScope(ownerId!);
    const isSourceAvailable =
      connection === "xiaomi-cloud" && ownerId
        ? !input.state.disabledAccountIds.has(miAccountScope(ownerId))
        : connection === "home-assistant" && haScope
          ? !input.state.disabledHaScopes.has(haScope)
          : true;
    seenIds.add(dev.id);
    indexedDevices.push({ id: dev.id, name: dev.name, connection, sourceScope, isSourceAvailable });
  }
  for (const snap of input.state.knownDisabledDevices) {
    const scope = miAccountScope(snap.accountId);
    if (!input.state.disabledAccountIds.has(scope) || seenIds.has(snap.id)) continue;
    seenIds.add(snap.id);
    indexedDevices.push({ id: snap.id, name: snap.name, connection: "xiaomi-cloud", sourceScope: scope, isSourceAvailable: false });
  }
  for (const snap of input.state.knownDisabledHaDevices) {
    const scope = normalizeHaScopeString(snap.scope);
    if (!input.state.disabledHaScopes.has(scope) || seenIds.has(snap.id)) continue;
    seenIds.add(snap.id);
    indexedDevices.push({ id: snap.id, name: snap.name, connection: "home-assistant", sourceScope: scope, isSourceAvailable: false });
  }
  const seenSceneIds = new Set<string>();
  const sceneRefs: IndexedControlTarget[] = [];
  for (const sc of input.scenes) {
    if (seenSceneIds.has(sc.id)) continue;
    seenSceneIds.add(sc.id);
    if (input.connectionMode === "demo" && !input.dualSourceEnabled) {
      sceneRefs.push({ id: sc.id, name: sc.name, connection: null, sourceScope: "demo", isSourceAvailable: true });
      continue;
    }
    const miOwner = resolveSceneMiAccountOwner({
      scene: sc,
      accounts: input.accounts,
      connectionMode: input.connectionMode,
      dualSourceEnabled: input.dualSourceEnabled,
      haBaseURL: input.haBaseURL ?? null,
      haToken: input.haToken ?? null,
    });
    const connection = miOwner !== null
      ? ("xiaomi-cloud" as const)
      : (haScope ? ("home-assistant" as const) : null);
    const sourceScope =
      connection === null ? "demo" : connection === "home-assistant" ? haScope! : miAccountScope(miOwner!);
    const isSourceAvailable =
      connection === "xiaomi-cloud" && miOwner
        ? !input.state.disabledAccountIds.has(miAccountScope(miOwner))
        : connection === "home-assistant" && haScope
          ? !input.state.disabledHaScopes.has(haScope)
          : true;
    sceneRefs.push({ id: sc.id, name: sc.name, connection, sourceScope, isSourceAvailable });
  }
  for (const snap of input.state.knownDisabledScenes) {
    const scope = miAccountScope(snap.accountId);
    if (!input.state.disabledAccountIds.has(scope) || seenSceneIds.has(snap.id)) continue;
    seenSceneIds.add(snap.id);
    sceneRefs.push({ id: snap.id, name: snap.name, connection: "xiaomi-cloud", sourceScope: scope, isSourceAvailable: false });
  }
  for (const snap of input.state.knownDisabledHaScenes) {
    const scope = normalizeHaScopeString(snap.scope);
    if (!input.state.disabledHaScopes.has(scope) || seenSceneIds.has(snap.id)) continue;
    seenSceneIds.add(snap.id);
    sceneRefs.push({ id: snap.id, name: snap.name, connection: "home-assistant", sourceScope: scope, isSourceAvailable: false });
  }
  return { indexedDevices, sceneRefs };
}

function evaluateTargetConnectionGate(
  kind: ControlTargetKind,
  targetId: string,
  state: MiAccountSelectionState,
  targets: readonly IndexedControlTarget[],
): ControlTargetRejectionReason | null {
  const target = targets.find((t) => t.id === targetId);
  if (!target) return kind === "scene" ? { code: "sceneNotFound" } : { code: "deviceNotFound" };
  if (state.connectionStorageBlocked && target.sourceScope !== "demo") {
    return { code: "connectionUnavailable", connection: target.connection, scope: target.sourceScope };
  }
  if (target.connection === "home-assistant" && state.disabledHaScopes.has(target.sourceScope)) {
    return { code: "connectionDisabled", connection: "home-assistant", scope: target.sourceScope };
  }
  if (target.connection === "xiaomi-cloud" && state.disabledAccountIds.has(target.sourceScope)) {
    return { code: "connectionScopeDisabled", connection: "xiaomi-cloud", scope: target.sourceScope };
  }
  if (!target.isSourceAvailable) {
    return { code: "connectionUnavailable", connection: target.connection, scope: target.sourceScope };
  }
  return null;
}

/**
 * One identifier space for a disabled Xiaomi device snapshot: the card id, the raw did, every entity/action id
 * collected at snapshot time, and the `miot:<did>:` property forms. Direct writes (`evaluateDeviceEntityWriteGate`)
 * and URL commands must agree on it, or a link reports "missing device" for a device the panel can name.
 */
function disabledDeviceIdentifierMatches(rec: DisabledMiDeviceSnapshot, targetIdOrEntityId: string): boolean {
  const base = targetIdOrEntityId.split("#")[0] ?? targetIdOrEntityId;
  return (
    rec.id === targetIdOrEntityId || rec.id === base || rec.rawDid === targetIdOrEntityId || rec.rawDid === base ||
    rec.entityIds.includes(targetIdOrEntityId) || rec.entityIds.includes(base) ||
    base.startsWith(`${rec.id}.`) || base.startsWith(`${rec.rawDid}.`) || base.startsWith(`miot:${rec.id}:`) || base.startsWith(`miot:${rec.rawDid}:`)
  );
}

/** `menumijia://toggle?device=` also accepts the display name; compare it like `resolveTarget` does elsewhere. */
function disabledDeviceNameMatches(rec: { readonly name: string; readonly aliasName?: string }, targetName: string): boolean {
  const wanted = normalizeSceneName(targetName).toLocaleLowerCase();
  if (wanted.length === 0) return false;
  if (normalizeSceneName(rec.name).toLocaleLowerCase() === wanted) return true;
  if (rec.aliasName && normalizeSceneName(rec.aliasName).toLocaleLowerCase() === wanted) return true;
  return false;
}

function disabledHaDeviceIdentifierMatches(rec: DisabledHaDeviceSnapshot, targetIdOrEntityId: string): boolean {
  const trimmed = targetIdOrEntityId.trim();
  if (!trimmed) return false;
  const base = trimmed.split("#")[0] ?? trimmed;
  const stripped = stripHaCardPrefix(base);
  const lowerTrimmed = trimmed.toLowerCase();
  const lowerBase = base.toLowerCase();
  const lowerStripped = stripped.toLowerCase();
  if (
    rec.id === trimmed || rec.id === base || rec.rawHaId === trimmed || rec.rawHaId === base || rec.rawHaId === stripped ||
    rec.id.toLowerCase() === lowerTrimmed || rec.id.toLowerCase() === lowerBase ||
    rec.rawHaId.toLowerCase() === lowerBase || rec.rawHaId.toLowerCase() === lowerStripped
  ) {
    return true;
  }
  return rec.entityIds.some((eid) => {
    const lowerEid = eid.toLowerCase();
    return eid === trimmed || eid === base || eid === stripped || lowerEid === lowerTrimmed || lowerEid === lowerBase || lowerEid === lowerStripped;
  });
}

export function resolveDisabledDeviceByEntity(entityId: string, knownDisabledDevices: readonly DisabledMiDeviceSnapshot[]): DisabledMiDeviceSnapshot | null {
  return knownDisabledDevices.find((rec) => disabledDeviceIdentifierMatches(rec, entityId)) ?? null;
}

export function resolveDisabledHaDeviceByEntity(
  entityId: string,
  knownDisabledHaDevices: readonly DisabledHaDeviceSnapshot[],
  disabledHaScopes?: ReadonlySet<string>,
): DisabledHaDeviceSnapshot | null {
  return (
    knownDisabledHaDevices.find(
      (rec) =>
        (!disabledHaScopes || disabledHaScopes.has(normalizeHaScopeString(rec.scope))) &&
        disabledHaDeviceIdentifierMatches(rec, entityId),
    ) ?? null
  );
}

export function resolveDisabledSceneByTarget(
  targetIdOrEntityId: string,
  knownDisabledScenes: readonly DisabledMiSceneSnapshot[],
  disabledAccountIds?: ReadonlySet<string>,
): DisabledMiSceneSnapshot | null {
  return (
    knownDisabledScenes.find((rec) => {
      if (disabledAccountIds && !disabledAccountIds.has(miAccountScope(rec.accountId))) return false;
      if (rec.id === targetIdOrEntityId || MiAccountScope.localId(rec.id) === targetIdOrEntityId) return true;
      if (rec.entityId !== undefined && (rec.entityId === targetIdOrEntityId || MiAccountScope.localId(rec.entityId) === targetIdOrEntityId)) return true;
      return false;
    }) ?? null
  );
}

export function resolveDisabledHaSceneByTarget(
  targetIdOrEntityId: string,
  knownDisabledHaScenes: readonly DisabledHaSceneSnapshot[],
  disabledHaScopes?: ReadonlySet<string>,
): DisabledHaSceneSnapshot | null {
  const trimmed = targetIdOrEntityId.trim();
  if (!trimmed) return null;
  const stripped = stripHaCardPrefix(trimmed);
  const lowerTrimmed = trimmed.toLowerCase();
  const lowerStripped = stripped.toLowerCase();
  return (
    knownDisabledHaScenes.find((rec) => {
      if (disabledHaScopes && !disabledHaScopes.has(normalizeHaScopeString(rec.scope))) return false;
      if (
        rec.id === trimmed ||
        rec.id === stripped ||
        rec.id.toLowerCase() === lowerTrimmed ||
        rec.id.toLowerCase() === lowerStripped
      ) {
        return true;
      }
      if (rec.entityId !== undefined) {
        const lowerEntity = rec.entityId.toLowerCase();
        if (rec.entityId === trimmed || rec.entityId === stripped || lowerEntity === lowerTrimmed || lowerEntity === lowerStripped) {
          return true;
        }
      }
      return false;
    }) ?? null
  );
}

export interface WriteGateRejectionVerdict {
  readonly reason: ControlTargetRejectionReason;
  readonly message: string;
}

function looksLikeUnattributedHaTarget(targetIdOrEntityId: string): boolean {
  const trimmed = targetIdOrEntityId.trim();
  if (!trimmed) return false;
  if (
    MiAccountScope.owner(trimmed) !== null ||
    trimmed.startsWith("miot:") ||
    trimmed.startsWith("lg:") ||
    trimmed.startsWith("lgtv:") ||
    /^\d+(?:\.\d+)*(?:#.*)?$/.test(trimmed)
  ) {
    return false;
  }
  if (trimmed.startsWith("ha:")) return true;
  const base = trimmed.split("#", 1)[0] ?? trimmed;
  return /^[a-z_][a-z0-9_]*\.[a-z0-9_]+$/i.test(base);
}

function toWriteGateVerdict(
  reason: ControlTargetRejectionReason | null,
  pref?: LanguagePreference,
): WriteGateRejectionVerdict | null {
  if (!reason) return null;
  return {
    reason,
    message: controlTargetRejectionMessage(reason, pref),
  };
}

export function evaluateDeviceEntityWriteGateVerdict(options: {
  readonly targetKind: ControlTargetKind;
  readonly targetIdOrEntityId: string;
  readonly resolvedActiveDeviceId: string | null;
  readonly context: HostCapabilityContextInput;
  readonly languagePreference?: LanguagePreference;
  readonly rejectUnknown?: boolean;
}): WriteGateRejectionVerdict | null {
  const pref = effectivePref(options.languagePreference);
  if (
    options.context.state.connectionStorageBlocked &&
    !(options.context.connectionMode === "demo" && !options.context.dualSourceEnabled)
  ) {
    return toWriteGateVerdict({ code: "connectionUnavailable", connection: null, scope: "uncertain" }, pref);
  }
  const { indexedDevices, sceneRefs } = buildIndexedCapabilityDevices(options.context);
  const currentHaScope = haConnectionScope(options.context.haBaseURL, options.context.haToken);
  const isCurrentHaDisabled = Boolean(currentHaScope && options.context.state.disabledHaScopes.has(currentHaScope));
  const hasNoHaSnapshotsForScope =
    currentHaScope !== null &&
    !options.context.state.knownDisabledHaDevices.some((d) => normalizeHaScopeString(d.scope) === currentHaScope) &&
    !options.context.state.knownDisabledHaScenes.some((s) => normalizeHaScopeString(s.scope) === currentHaScope);
  if (options.targetKind === "scene") {
    const lowerTarget = options.targetIdOrEntityId.toLowerCase();
    const matched = options.context.scenes.find(
      (s) =>
        s.id === options.targetIdOrEntityId ||
        s.entityId === options.targetIdOrEntityId ||
        s.id.toLowerCase() === lowerTarget ||
        s.entityId.toLowerCase() === lowerTarget,
    );
    const disabledScene = matched
      ? null
      : resolveDisabledSceneByTarget(options.targetIdOrEntityId, options.context.state.knownDisabledScenes, options.context.state.disabledAccountIds);
    const disabledHaScene =
      matched || disabledScene
        ? null
        : resolveDisabledHaSceneByTarget(
            options.targetIdOrEntityId,
            options.context.state.knownDisabledHaScenes,
            options.context.state.disabledHaScopes,
          );
    const targetSceneId = matched?.id ?? disabledScene?.id ?? disabledHaScene?.id ?? null;
    if (targetSceneId === null) {
      const scopedOwner = MiAccountScope.owner(options.targetIdOrEntityId);
      if (scopedOwner && options.context.state.disabledAccountIds.has(miAccountScope(scopedOwner))) {
        return toWriteGateVerdict(
          { code: "connectionScopeDisabled", connection: "xiaomi-cloud", scope: miAccountScope(scopedOwner) },
          pref,
        );
      }
      if (isCurrentHaDisabled && hasNoHaSnapshotsForScope && looksLikeUnattributedHaTarget(options.targetIdOrEntityId)) {
        return toWriteGateVerdict(
          { code: "connectionScopeDisabled", connection: "home-assistant", scope: currentHaScope! },
          pref,
        );
      }
      return options.rejectUnknown ? toWriteGateVerdict({ code: "sceneNotFound" }, pref) : null;
    }
    return toWriteGateVerdict(
      evaluateTargetConnectionGate("scene", targetSceneId, options.context.state, sceneRefs),
      pref,
    );
  }
  const disabledMatch =
    options.resolvedActiveDeviceId === null
      ? resolveDisabledDeviceByEntity(options.targetIdOrEntityId, options.context.state.knownDisabledDevices)
      : null;
  const disabledHaMatch =
    options.resolvedActiveDeviceId === null && disabledMatch === null
      ? resolveDisabledHaDeviceByEntity(
          options.targetIdOrEntityId,
          options.context.state.knownDisabledHaDevices,
          options.context.state.disabledHaScopes,
        )
      : null;
  const targetId =
    options.resolvedActiveDeviceId ?? disabledMatch?.id ?? disabledHaMatch?.id ?? null;
  if (targetId === null) {
    const scopedOwner = MiAccountScope.owner(options.targetIdOrEntityId);
    if (scopedOwner && options.context.state.disabledAccountIds.has(miAccountScope(scopedOwner))) {
      return toWriteGateVerdict(
        { code: "connectionScopeDisabled", connection: "xiaomi-cloud", scope: miAccountScope(scopedOwner) },
        pref,
      );
    }
    if (isCurrentHaDisabled && hasNoHaSnapshotsForScope && looksLikeUnattributedHaTarget(options.targetIdOrEntityId)) {
      return toWriteGateVerdict(
        { code: "connectionDisabled", connection: "home-assistant", scope: currentHaScope! },
        pref,
      );
    }
    return options.rejectUnknown ? toWriteGateVerdict({ code: "deviceNotFound" }, pref) : null;
  }
  return toWriteGateVerdict(
    evaluateTargetConnectionGate("device", targetId, options.context.state, indexedDevices),
    pref,
  );
}

export function evaluateDeviceEntityWriteGate(options: {
  readonly targetKind: ControlTargetKind;
  readonly targetIdOrEntityId: string;
  readonly resolvedActiveDeviceId: string | null;
  readonly context: HostCapabilityContextInput;
  readonly languagePreference?: LanguagePreference;
  readonly rejectUnknown?: boolean;
}): string | null {
  return evaluateDeviceEntityWriteGateVerdict(options)?.message ?? null;
}

export function planWritableAllOff(
  devices: readonly SmartDevice[],
  overrides: Readonly<Record<string, boolean>>,
  context: HostCapabilityContextInput | null,
): { targets: SmartDevice[]; skipped: number } {
  const candidates = allOffTargets(devices, overrides);
  if (!context || candidates.length === 0) return { targets: candidates, skipped: 0 };
  if (context.state.connectionStorageBlocked && !(context.connectionMode === "demo" && !context.dualSourceEnabled)) {
    return { targets: [], skipped: candidates.length };
  }
  const { indexedDevices } = buildIndexedCapabilityDevices(context);
  const byId = new Map(indexedDevices.map((device) => [device.id, device]));
  const activeIds = new Set(context.devices.map((device) => device.id));
  const targets = candidates.filter(({ id }) => {
    const device = byId.get(id);
    return activeIds.has(id) && device !== undefined &&
      evaluateTargetConnectionGate("device", id, context.state, [device]) === null;
  });
  return { targets, skipped: candidates.length - targets.length };
}

export function evaluateIntentsWriteGateVerdict(options: {
  readonly intents: readonly DeviceIntent[];
  readonly context: HostCapabilityContextInput;
  readonly languagePreference?: LanguagePreference;
}): WriteGateRejectionVerdict | null {
  if (options.intents.length === 0) return null;
  const pref = effectivePref(options.languagePreference);
  if (
    options.context.state.connectionStorageBlocked &&
    !(options.context.connectionMode === "demo" && !options.context.dualSourceEnabled)
  ) {
    return toWriteGateVerdict({ code: "connectionUnavailable", connection: null, scope: "uncertain" }, pref);
  }
  const { indexedDevices, sceneRefs } = buildIndexedCapabilityDevices(options.context);
  const currentHaScope = haConnectionScope(options.context.haBaseURL, options.context.haToken);
  const isCurrentHaDisabled = Boolean(currentHaScope && options.context.state.disabledHaScopes.has(currentHaScope));
  const hasNoHaSnapshotsForScope =
    currentHaScope !== null &&
    !options.context.state.knownDisabledHaDevices.some((d) => normalizeHaScopeString(d.scope) === currentHaScope) &&
    !options.context.state.knownDisabledHaScenes.some((s) => normalizeHaScopeString(s.scope) === currentHaScope);
  const targets: Array<{ readonly kind: ControlTargetKind; readonly id: string }> = [];
  for (const i of options.intents) {
    if (i.operation.kind === "activateScene") {
      const lowerTarget = i.targetId.toLowerCase();
      const activeMatch = options.context.scenes.find(
        (s) => s.id === i.targetId || s.entityId === i.targetId || s.id.toLowerCase() === lowerTarget || s.entityId.toLowerCase() === lowerTarget,
      );
      const disabledMatch = activeMatch
        ? null
        : resolveDisabledSceneByTarget(i.targetId, options.context.state.knownDisabledScenes, options.context.state.disabledAccountIds);
      const disabledHaMatch =
        activeMatch || disabledMatch
          ? null
          : resolveDisabledHaSceneByTarget(i.targetId, options.context.state.knownDisabledHaScenes, options.context.state.disabledHaScopes);
      const resolvedId = activeMatch?.id ?? disabledMatch?.id ?? disabledHaMatch?.id ?? null;
      if (resolvedId === null) {
        const scopedOwner = MiAccountScope.owner(i.targetId);
        if (scopedOwner && options.context.state.disabledAccountIds.has(miAccountScope(scopedOwner))) {
          return toWriteGateVerdict(
            { code: "connectionScopeDisabled", connection: "xiaomi-cloud", scope: miAccountScope(scopedOwner) },
            pref,
          );
        }
        if (isCurrentHaDisabled && hasNoHaSnapshotsForScope && looksLikeUnattributedHaTarget(i.targetId)) {
          return toWriteGateVerdict(
            { code: "connectionDisabled", connection: "home-assistant", scope: currentHaScope! },
            pref,
          );
        }
      }
      targets.push({ kind: "scene", id: resolvedId ?? i.targetId });
      continue;
    }
    const activeDev = options.context.devices.find((d) => d.id === i.targetId);
    const disabledDev = activeDev ? null : resolveDisabledDeviceByEntity(i.targetId, options.context.state.knownDisabledDevices);
    const disabledHaDev =
      activeDev || disabledDev
        ? null
        : resolveDisabledHaDeviceByEntity(i.targetId, options.context.state.knownDisabledHaDevices, options.context.state.disabledHaScopes);
    const resolvedId = activeDev?.id ?? disabledDev?.id ?? disabledHaDev?.id ?? null;
    if (resolvedId === null) {
      const scopedOwner = MiAccountScope.owner(i.targetId);
      if (scopedOwner && options.context.state.disabledAccountIds.has(miAccountScope(scopedOwner))) {
        return toWriteGateVerdict(
          { code: "connectionScopeDisabled", connection: "xiaomi-cloud", scope: miAccountScope(scopedOwner) },
          pref,
        );
      }
      if (isCurrentHaDisabled && hasNoHaSnapshotsForScope && looksLikeUnattributedHaTarget(i.targetId)) {
        return toWriteGateVerdict(
          { code: "connectionDisabled", connection: "home-assistant", scope: currentHaScope! },
          pref,
        );
      }
    }
    targets.push({ kind: "device", id: resolvedId ?? i.targetId });
  }
  for (const t of targets) {
    const reason = evaluateTargetConnectionGate(
      t.kind,
      t.id,
      options.context.state,
      t.kind === "scene" ? sceneRefs : indexedDevices,
    );
    if (reason) return toWriteGateVerdict(reason, pref);
  }
  return null;
}

export function evaluateIntentsWriteGate(options: { readonly intents: readonly DeviceIntent[]; readonly context: HostCapabilityContextInput; readonly languagePreference?: LanguagePreference }): string | null {
  return evaluateIntentsWriteGateVerdict(options)?.message ?? null;
}

function stubKindForDisabledDeviceKind(kind: string | undefined, entityId: string): DeviceKind {
  switch (kind) {
    case "light":
      return {
        kind: "light",
        entityId,
        isOn: false,
        brightnessPercent: 50,
        colorTempKelvin: 4000,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      };
    case "climate":
      return {
        kind: "climate",
        entityId,
        isOn: false,
        hvacMode: "cool",
        availableModes: ["cool", "heat", "auto", "dry", "fan_only"],
        targetTemperature: 24,
        currentTemperature: 24,
        minTemp: 16,
        maxTemp: 30,
        step: 1,
        fanMode: "auto",
        availableFanModes: ["auto", "low", "medium", "high"],
      };
    case "fan":
      return {
        kind: "fan",
        entityId,
        isOn: false,
        percentage: 50,
        presetMode: null,
        availablePresetModes: [],
        isOscillating: false,
      };
    case "cover":
      return {
        kind: "cover",
        entityId,
        subtype: "curtain",
        positionPercent: 50,
        positionWritable: true,
        openDescription: "open",
        closeDescription: "close",
        pauseDescription: "stop",
        batteryPercent: null,
        faultText: null,
        motion: "stopped",
      };
    case "vacuum":
      return {
        kind: "vacuum",
        entityId,
        status: "docked",
        battery: 100,
        modeEntityId: null,
        currentMode: null,
        availableModes: [],
        actionsWritable: true,
      };
    case "camera":
      return {
        kind: "camera",
        entityId,
        isOn: true,
        nightShot: null,
        availableNightShots: [],
        motionDetectionEntityId: null,
        isMotionDetectionOn: null,
        streamEntityId: null,
      };
    default:
      return {
        kind: "plug",
        switchEntityId: entityId,
        isOn: false,
        powerWatts: null,
        childLockEntityId: null,
        isChildLocked: false,
      };
  }
}

export function evaluateDisabledUtteranceGate(options: {
  readonly utterance: string;
  readonly context: HostCapabilityContextInput;
  readonly aliases?: Readonly<Record<string, string>>;
  readonly languagePreference?: LanguagePreference;
}): string | null {
  const trimmed = options.utterance.trim();
  if (!trimmed) return null;
  if (options.context.connectionMode === "demo" && !options.context.dualSourceEnabled) return null;
  const { state } = options.context;
  const aliases = options.aliases ?? {};
  const buildStubDevices = (useAliases: boolean): SmartDevice[] => {
    const out: SmartDevice[] = [...options.context.devices];
    const seen = new Set(out.map((d) => d.id));
    for (const snap of state.knownDisabledDevices) {
      if (!state.disabledAccountIds.has(miAccountScope(snap.accountId)) || seen.has(snap.id)) continue;
      seen.add(snap.id);
      const displayName = useAliases ? (aliases[snap.id]?.trim() || snap.name) : snap.name;
      out.push({
        id: snap.id,
        name: displayName,
        roomId: "disabled",
        roomName: "",
        model: "disabled.mi",
        isOnline: true,
        kind: stubKindForDisabledDeviceKind(snap.deviceKind, snap.entityIds[0] ?? snap.id),
      });
    }
    for (const snap of state.knownDisabledHaDevices) {
      const scope = normalizeHaScopeString(snap.scope);
      if (!state.disabledHaScopes.has(scope) || seen.has(snap.id)) continue;
      seen.add(snap.id);
      const displayName = useAliases
        ? ((aliases[snap.id] ?? aliases[snap.rawHaId] ?? snap.aliasName)?.trim() || snap.name)
        : snap.name;
      out.push({
        id: snap.id,
        name: displayName,
        roomId: "disabled",
        roomName: "",
        model: "disabled.ha",
        isOnline: true,
        kind: stubKindForDisabledDeviceKind(snap.deviceKind, snap.entityIds[0] ?? snap.id),
      });
    }
    return out;
  };
  const stubDevices = buildStubDevices(true);
  const stubScenes: HomeScene[] = [...options.context.scenes];
  const seenSceneIds = new Set(stubScenes.map((s) => s.id));
  for (const snap of state.knownDisabledScenes) {
    if (!state.disabledAccountIds.has(miAccountScope(snap.accountId)) || seenSceneIds.has(snap.id)) continue;
    seenSceneIds.add(snap.id);
    stubScenes.push({ id: snap.id, name: snap.name, entityId: snap.entityId ?? snap.id });
  }
  for (const snap of state.knownDisabledHaScenes) {
    const scope = normalizeHaScopeString(snap.scope);
    if (!state.disabledHaScopes.has(scope) || seenSceneIds.has(snap.id)) continue;
    seenSceneIds.add(snap.id);
    stubScenes.push({ id: snap.id, name: snap.name, entityId: snap.entityId ?? snap.id });
  }
  if (stubDevices.length === options.context.devices.length && stubScenes.length === options.context.scenes.length) {
    return null;
  }
  const parsed =
    LocalIntentParser.parse(trimmed, stubDevices, stubScenes) ??
    LocalIntentParser.parse(trimmed, buildStubDevices(false), stubScenes);
  if (!parsed) return null;
  const candidateIntents =
    parsed.intents.length > 0
      ? parsed.intents
      : parsed.suggestions.flatMap((s) => s.intents);
  if (candidateIntents.length === 0) return null;
  return evaluateIntentsWriteGate({
    intents: candidateIntents,
    context: options.context,
    languagePreference: options.languagePreference,
  });
}

export function evaluateQuickActionSourceWriteGate(options: {
  readonly actionId: QuickActionId;
  readonly scopeDevices: readonly SmartDevice[];
  readonly lastManuallyUsedLightId?: string | null;
  readonly context: HostCapabilityContextInput;
  readonly languagePreference?: LanguagePreference;
}): string | null {
  if (options.context.connectionMode === "demo" && !options.context.dualSourceEnabled) return null;
  const pref = effectivePref(options.languagePreference);
  const { state } = options.context;
  if (state.connectionStorageBlocked) {
    return controlTargetRejectionMessage({ code: "connectionUnavailable", connection: null, scope: "uncertain" }, pref);
  }
  const currentHaScope = haConnectionScope(options.context.haBaseURL ?? null, options.context.haToken ?? null);
  const haDisabled = currentHaScope !== null && state.disabledHaScopes.has(currentHaScope);
  const enabledMiCount = options.context.accounts.filter((a) => !state.disabledAccountIds.has(miAccountScope(a.id))).length;
  if (!options.context.dualSourceEnabled) {
    if (options.context.connectionMode === "homeAssistant" && haDisabled) {
      return controlTargetRejectionMessage({ code: "connectionDisabled", connection: "home-assistant", scope: currentHaScope! }, pref);
    }
    if (options.context.connectionMode !== "homeAssistant" && options.context.accounts.length > 0 && enabledMiCount === 0) {
      const firstDisabled = options.context.accounts.find((a) => state.disabledAccountIds.has(miAccountScope(a.id)));
      return controlTargetRejectionMessage(
        { code: "connectionScopeDisabled", connection: "xiaomi-cloud", scope: miAccountScope(firstDisabled?.id ?? options.context.accounts[0]!.id) },
        pref,
      );
    }
  } else if (haDisabled && (options.context.accounts.length === 0 || enabledMiCount === 0)) {
    return controlTargetRejectionMessage({ code: "connectionDisabled", connection: "home-assistant", scope: currentHaScope! }, pref);
  }
  const planned = planQuickAction(options.actionId, options.scopeDevices, options.lastManuallyUsedLightId ?? null);
  if (planned.targets.length === 0) return null;
  return evaluateIntentsWriteGate({
    intents: planned.targets.map((t) => ({ targetId: t.deviceId, operation: { kind: "power" as const, isOn: false } })),
    context: options.context,
    languagePreference: options.languagePreference,
  });
}

export function evaluateDisabledDeviceUrlGate(
  deviceIdOrName: string,
  settings: {
    readonly connectionMode?: string;
    readonly miSession?: MiSession | null;
    readonly haBaseURL?: string;
    readonly haToken?: string;
    readonly dualSourceEnabled?: boolean;
    readonly interfaceLanguage?: LanguagePreference;
    readonly deviceAliases?: Readonly<Record<string, string>>;
  },
  storage?: StorageLike | null,
): string | null {
  if (settings.connectionMode === "demo" && !settings.dualSourceEnabled) return null;
  const accounts = settings.miSession ? [makeMiAccount(settings.miSession)] : [];
  const mode = settings.connectionMode ?? "xiaomiCloud";
  const state = resolveMiAccountSelectionState({ storage, accounts, haBaseURL: settings.haBaseURL ?? null, haToken: settings.haToken ?? null, connectionMode: mode, dualSourceEnabled: Boolean(settings.dualSourceEnabled), hasExistingPreferences: true });
  if (state.connectionStorageBlocked) {
    return controlTargetRejectionMessage({ code: "connectionUnavailable", connection: null, scope: "uncertain" }, effectivePref(settings.interfaceLanguage));
  }
  const aliases = settings.deviceAliases ?? {};
  // The account check belongs inside the predicate: a same-named device on an enabled account must not shadow the
  // disabled one and turn this into a "device missing" answer.
  const miHit = state.knownDisabledDevices.find(
    (d) =>
      state.disabledAccountIds.has(miAccountScope(d.accountId)) &&
      (disabledDeviceIdentifierMatches(d, deviceIdOrName) ||
        disabledDeviceNameMatches(
          { name: d.name, ...(aliases[d.id] ? { aliasName: aliases[d.id] } : {}) },
          deviceIdOrName,
        )),
  );
  const haHit = miHit
    ? null
    : state.knownDisabledHaDevices.find(
        (d) =>
          state.disabledHaScopes.has(normalizeHaScopeString(d.scope)) &&
          (disabledHaDeviceIdentifierMatches(d, deviceIdOrName) ||
            disabledDeviceNameMatches(
              {
                name: d.name,
                ...(d.aliasName ?? aliases[d.id] ?? aliases[d.rawHaId]
                  ? { aliasName: d.aliasName ?? aliases[d.id] ?? aliases[d.rawHaId] }
                  : {}),
              },
              deviceIdOrName,
            )),
      );
  const pref = effectivePref(settings.interfaceLanguage);
  const hitId = miHit?.id ?? haHit?.id ?? null;
  if (!hitId) return null;
  const { indexedDevices } = buildIndexedCapabilityDevices({
    state, accounts, devices: [], scenes: [],
    haBaseURL: settings.haBaseURL ?? null, haToken: settings.haToken ?? null,
    connectionMode: mode, dualSourceEnabled: Boolean(settings.dualSourceEnabled),
  });
  const reason = evaluateTargetConnectionGate("device", hitId, state, indexedDevices);
  return reason ? controlTargetRejectionMessage(reason, pref) : null;
}

export function evaluateDisabledSceneUrlGate(
  sceneNameOrId: string,
  settings: { readonly connectionMode?: string; readonly miSession?: MiSession | null; readonly haBaseURL?: string; readonly haToken?: string; readonly dualSourceEnabled?: boolean; readonly interfaceLanguage?: LanguagePreference },
  storage?: StorageLike | null,
): string | null {
  if (settings.connectionMode === "demo" && !settings.dualSourceEnabled) return null;
  const accounts = settings.miSession ? [makeMiAccount(settings.miSession)] : [];
  const mode = settings.connectionMode ?? "xiaomiCloud";
  const state = resolveMiAccountSelectionState({
    storage,
    accounts,
    haBaseURL: settings.haBaseURL ?? null,
    haToken: settings.haToken ?? null,
    connectionMode: mode,
    dualSourceEnabled: Boolean(settings.dualSourceEnabled),
    hasExistingPreferences: true,
  });
  if (state.connectionStorageBlocked) {
    return controlTargetRejectionMessage({ code: "connectionUnavailable", connection: null, scope: "uncertain" }, effectivePref(settings.interfaceLanguage));
  }
  const normalizedName = normalizeSceneName(sceneNameOrId).toLocaleLowerCase();
  const miHit = state.knownDisabledScenes.find(
    (s) =>
      state.disabledAccountIds.has(miAccountScope(s.accountId)) &&
      (s.id === sceneNameOrId ||
        MiAccountScope.localId(s.id) === sceneNameOrId ||
        (s.entityId !== undefined && (s.entityId === sceneNameOrId || MiAccountScope.localId(s.entityId) === sceneNameOrId)) ||
        (normalizedName.length > 0 && normalizeSceneName(s.name).toLocaleLowerCase() === normalizedName)),
  );
  const haHit = miHit
    ? null
    : state.knownDisabledHaScenes.find(
        (s) =>
          state.disabledHaScopes.has(normalizeHaScopeString(s.scope)) &&
          (resolveDisabledHaSceneByTarget(sceneNameOrId, [s], state.disabledHaScopes) !== null ||
            (normalizedName.length > 0 && normalizeSceneName(s.name).toLocaleLowerCase() === normalizedName)),
      );
  const hitId = miHit?.id ?? haHit?.id ?? null;
  if (!hitId) return null;
  const { sceneRefs } = buildIndexedCapabilityDevices({
    state,
    accounts,
    devices: [],
    scenes: [],
    haBaseURL: settings.haBaseURL ?? null,
    haToken: settings.haToken ?? null,
    connectionMode: mode,
    dualSourceEnabled: Boolean(settings.dualSourceEnabled),
  });
  const reason = evaluateTargetConnectionGate("scene", hitId, state, sceneRefs);
  return reason ? controlTargetRejectionMessage(reason, effectivePref(settings.interfaceLanguage)) : null;
}

