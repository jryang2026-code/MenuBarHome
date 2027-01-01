import { defaultStorage } from "./pollingPolicy.js";

export type HaConnectionLifecyclePhase = "enabled" | "stopping" | "stop_timeout" | "disabled";
export type HaEndpointKind = "primary" | "remote";

export interface HaActiveEndpointState {
  readonly url: string;
  readonly kind: HaEndpointKind;
  readonly switchedAtMs: number;
  readonly lastPrimaryProbeAtMs: number;
}

export const HA_PRIMARY_REPROBE_INTERVAL_MS = 5 * 60 * 1000;

export interface HaGateStorageLike {
  getItem(key: string): string | null;
}

export interface HaTransportLease {
  readonly scope: string | null;
  readonly endpointURL: string;
  readonly generation: number;
  readonly signal: AbortSignal;
  readonly nativeReady?: Promise<void>;
  isCurrent(storage?: HaGateStorageLike | null): boolean;
  release(): void;
}

export class HaBlockedRequestError extends Error {
  public readonly code = "HA_CONNECTION_DISABLED" as const;
  public readonly scope: string;

  constructor(scope: string, message = "Home Assistant is turned off") {
    super(message);
    this.name = "HaBlockedRequestError";
    this.scope = scope;
  }
}

export function isHaBlockedRequestError(error: unknown): error is HaBlockedRequestError {
  return (
    error instanceof HaBlockedRequestError ||
    (typeof error === "object" &&
      error !== null &&
      (error as { code?: unknown }).code === "HA_CONNECTION_DISABLED")
  );
}

export const DISABLED_CONNECTIONS_STORAGE_KEY = "menumijia.windows.disabledConnections.v1";
export const CAPABILITY_SELECTION_STORAGE_KEY = "menumijia.windows.capabilitySelection.v1";

const HA_NATIVE_CANCEL_READY = true;

const DEFAULT_HA_STOP_DRAIN_TIMEOUT_MS = 8_000;

export function normalizeHomeAssistantScopeUrl(baseURL?: string | null): string | null {
  try {
    const trimmed = (baseURL ?? "").trim();
    if (!trimmed || trimmed.includes("\\")) return null;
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
    let normalizedSegments = segments;
    if (
      normalizedSegments.length >= 2 &&
      normalizedSegments[normalizedSegments.length - 2] === "api" &&
      normalizedSegments[normalizedSegments.length - 1] === "websocket"
    ) {
      normalizedSegments = normalizedSegments.slice(0, -2);
    } else if (
      normalizedSegments.length > 0 &&
      normalizedSegments[normalizedSegments.length - 1] === "api"
    ) {
      normalizedSegments = normalizedSegments.slice(0, -1);
    }
    const basePath = normalizedSegments.length > 0 ? `/${normalizedSegments.join("/")}` : "";
    return `${url.origin}${basePath}`;
  } catch {
    return null;
  }
}

export function haConnectionScope(haBaseURL?: string | null, _haToken?: string | null): string | null {
  if (typeof haBaseURL === "string" && haBaseURL.startsWith("ha:")) {
    const normalized = normalizeHomeAssistantScopeUrl(haBaseURL.slice(3));
    return normalized ? `ha:${normalized}` : null;
  }
  const normalized = normalizeHomeAssistantScopeUrl(haBaseURL);
  return normalized ? `ha:${normalized}` : null;
}

/**
 * True when a non-empty Home Assistant address cannot be normalized into a valid scope.
 * Empty / whitespace-only addresses return `false` so unconfigured hosts keep existing behavior.
 */
export function isUnrecognizedHaBaseUrl(baseURL?: string | null): boolean {
  const trimmed = (baseURL ?? "").trim();
  return trimmed !== "" && haConnectionScope(baseURL) === null;
}

/**
 * Normalizes an optional remote/fallback Home Assistant URL and deduplicates it against the primary URL.
 * Returns `null` when empty, invalid, or pointing to the same normalized scope as `primaryBaseURL`.
 */
export function effectiveHaRemoteURL(
  primaryBaseURL?: string | null,
  remoteBaseURL?: string | null,
): string | null {
  const normalizedRemote = normalizeHomeAssistantScopeUrl(remoteBaseURL);
  if (!normalizedRemote) return null;
  const normalizedPrimary = normalizeHomeAssistantScopeUrl(primaryBaseURL);
  if (normalizedPrimary && normalizedPrimary === normalizedRemote) return null;
  return normalizedRemote;
}

export interface DisabledConnectionsStorageEnvelope {
  readonly migrationComplete: boolean;
  readonly disabledAccountIds: readonly string[];
  readonly disabledHaScopes: readonly string[];
  readonly rawRecord: Readonly<Record<string, unknown>>;
}

export interface DisabledConnectionsStorageReadResult {
  readonly parsed: DisabledConnectionsStorageEnvelope | null;
  readonly corruptRaw: string | null;
  readonly readError: boolean;
  readonly fromLegacy: boolean;
}

const normalizeHaScopeRaw = (raw: string): string => haConnectionScope(raw) ?? (raw.startsWith("ha:") ? raw : `ha:${raw}`);

function parseDisabledConnectionsEnvelope(raw: string): DisabledConnectionsStorageEnvelope | null {
  try {
    const val: unknown = JSON.parse(raw);
    if (typeof val !== "object" || val === null || Array.isArray(val)) return null;
    const rec = val as Record<string, unknown>;
    if (
      rec["schemaVersion"] !== 1 ||
      rec["migrationComplete"] !== true ||
      !Array.isArray(rec["disabledMiAccountIds"]) ||
      !rec["disabledMiAccountIds"].every((x) => typeof x === "string") ||
      (rec["disabledHaScopes"] !== undefined && (!Array.isArray(rec["disabledHaScopes"]) || !rec["disabledHaScopes"].every((x) => typeof x === "string")))
    ) {
      return null;
    }
    return {
      migrationComplete: true,
      disabledAccountIds: rec["disabledMiAccountIds"] as string[],
      disabledHaScopes: Array.isArray(rec["disabledHaScopes"])
        ? rec["disabledHaScopes"].filter((x): x is string => typeof x === "string" && x.length > 0).map(normalizeHaScopeRaw)
        : [],
      rawRecord: rec,
    };
  } catch {
    return null;
  }
}

export function readDisabledConnectionsStorage(storage?: HaGateStorageLike | null): DisabledConnectionsStorageReadResult {
  const empty: DisabledConnectionsStorageReadResult = { parsed: null, corruptRaw: null, readError: false, fromLegacy: false };
  const backing = storage === undefined ? defaultStorage() : storage;
  if (!backing) return empty;
  let currentRaw: string | null = null;
  let legacyRaw: string | null = null;
  try {
    currentRaw = backing.getItem(DISABLED_CONNECTIONS_STORAGE_KEY);
    if (currentRaw === null) {
      legacyRaw = backing.getItem(CAPABILITY_SELECTION_STORAGE_KEY);
    }
  } catch {
    return { ...empty, readError: true };
  }
  if (currentRaw !== null) {
    const parsed = parseDisabledConnectionsEnvelope(currentRaw);
    return parsed !== null ? { ...empty, parsed } : { ...empty, corruptRaw: currentRaw };
  }
  if (legacyRaw !== null) {
    const parsed = parseDisabledConnectionsEnvelope(legacyRaw);
    return parsed !== null ? { ...empty, parsed, fromLegacy: true } : { ...empty, corruptRaw: legacyRaw, fromLegacy: true };
  }
  return empty;
}

export function getDisabledConnectionsStorageFailure(storage?: HaGateStorageLike | null): string | null {
  const result = readDisabledConnectionsStorage(storage);
  return result.readError ? "capability_selection_read_error" : result.corruptRaw !== null ? "corrupt_capability_selection_storage" : null;
}

export function isHaScopeDisabledInStorage(
  scope: string | null | undefined,
  storage?: HaGateStorageLike | null,
): boolean {
  if (!scope) return false;
  const normalizedScope = scope.startsWith("ha:") ? haConnectionScope(scope.slice(3)) ?? scope : haConnectionScope(scope) ?? scope;
  const result = readDisabledConnectionsStorage(storage);
  if (result.readError || result.corruptRaw !== null) return true;
  return result.parsed?.disabledHaScopes.some((item) => (haConnectionScope(item) ?? item) === normalizedScope) ?? false;
}

export interface HaDrainReadyMeta {
  readonly timedOut?: boolean;
}

interface ScopeLifecycleEntry {
  generation: number;
  abandonedBeforeGen: number;
  stopTimedOut: boolean;
  nativeDrainTimedOut: boolean;
  nativeDrain: Promise<void> | null;
  drainTimer: ReturnType<typeof setTimeout> | null;
  lastPhase: HaConnectionLifecyclePhase | null;
  controller: AbortController;
  readonly inFlightByGen: Map<number, number>;
  pendingEnableCallbacks: Array<(ready: boolean, meta?: HaDrainReadyMeta) => void>;
}

type PhaseListener = (scope: string, phase: HaConnectionLifecyclePhase) => void;

const fallbackEnvKey: object = {};
const scopeEntriesByEnv = new WeakMap<object, Map<string, ScopeLifecycleEntry>>();
const phaseListenersByEnv = new WeakMap<object, Set<PhaseListener>>();
const nativeCancelReadyOverrideByEnv = new WeakMap<object, boolean>();
const stopDrainTimeoutMsOverrideByEnv = new WeakMap<object, number>();

function currentEnvKey(): object {
  try {
    if (typeof window !== "undefined" && window !== null && typeof window === "object") {
      return window as object;
    }
  } catch {
    // Ignore restricted global window access.
  }
  return fallbackEnvKey;
}

interface NativeRegistration {
  /** Primary HA scope (`ha:<primary>`), anchoring disable/removal gating across failover. */
  readonly scope: string | null;
  /** Active transport endpoint URL registered with Rust `ha_set_connection` (primary or remote). */
  readonly endpointUrl: string | null;
  /** Normalized scope of `endpointUrl` (`ha:<active>`), matching Rust `HaConnection.scope`. */
  readonly endpointScope: string | null;
  readonly token: string;
  generation: number | null;
  ready: Promise<void>;
  status: "pending" | "ready" | "failed";
}

const nativeRegistrations = new WeakMap<object, NativeRegistration>();
const activeEndpointsByEnv = new WeakMap<object, Map<string, HaActiveEndpointState>>();

function getActiveEndpointMap(): Map<string, HaActiveEndpointState> {
  const key = currentEnvKey();
  let map = activeEndpointsByEnv.get(key);
  if (!map) {
    map = new Map<string, HaActiveEndpointState>();
    activeEndpointsByEnv.set(key, map);
  }
  return map;
}

export function getActiveHaEndpoint(primaryBaseURL?: string | null): HaActiveEndpointState | null {
  const scope = haConnectionScope(primaryBaseURL);
  if (!scope) return null;
  return getActiveEndpointMap().get(scope) ?? null;
}

export function getActiveHaEndpointUrl(primaryBaseURL?: string | null): string | null {
  const scope = haConnectionScope(primaryBaseURL);
  if (!scope) return null;
  const sticky = getActiveEndpointMap().get(scope);
  if (sticky) return sticky.url;
  const reg = nativeRegistrations.get(currentEnvKey());
  if (reg && reg.scope === scope && reg.status !== "failed" && reg.endpointUrl) {
    return reg.endpointUrl;
  }
  return null;
}

export function getActiveHaEndpointKind(primaryBaseURL?: string | null): HaEndpointKind {
  return getActiveHaEndpoint(primaryBaseURL)?.kind ?? "primary";
}

export function setActiveHaEndpoint(
  primaryBaseURL: string,
  activeURL: string,
  kind: HaEndpointKind,
  nowMs: number = Date.now(),
): void {
  const scope = haConnectionScope(primaryBaseURL);
  const normalizedActive = normalizeHomeAssistantScopeUrl(activeURL);
  if (!scope || !normalizedActive) return;
  const map = getActiveEndpointMap();
  const prev = map.get(scope);
  map.set(scope, {
    url: normalizedActive,
    kind,
    switchedAtMs: prev && prev.url === normalizedActive ? prev.switchedAtMs : nowMs,
    lastPrimaryProbeAtMs: kind === "primary" ? nowMs : (prev?.lastPrimaryProbeAtMs ?? nowMs),
  });
}

export function markHaPrimaryProbed(primaryBaseURL: string, nowMs: number = Date.now()): void {
  const scope = haConnectionScope(primaryBaseURL);
  if (!scope) return;
  const map = getActiveEndpointMap();
  const prev = map.get(scope);
  if (prev) {
    map.set(scope, { ...prev, lastPrimaryProbeAtMs: nowMs });
  }
}

/**
 * Schedules an immediate out-of-band primary reachability re-probe on the next refresh
 * (e.g. after `menumijia:network-changed` or system wake) while keeping the active
 * remote endpoint intact so live WebSockets and cameras are not torn down unless primary responds.
 */
export function requestHaPrimaryReprobe(primaryBaseURL?: string | null): void {
  const scope = haConnectionScope(primaryBaseURL);
  if (!scope) return;
  const map = getActiveEndpointMap();
  const prev = map.get(scope);
  if (prev && prev.kind === "remote") {
    map.set(scope, { ...prev, lastPrimaryProbeAtMs: 0 });
  }
}

export function shouldReprobeHaPrimary(
  primaryBaseURL: string,
  userInitiated: boolean,
  nowMs: number = Date.now(),
  reprobeIntervalMs: number = HA_PRIMARY_REPROBE_INTERVAL_MS,
): boolean {
  const active = getActiveHaEndpoint(primaryBaseURL);
  if (!active || active.kind !== "remote") return true;
  if (userInitiated) return true;
  return nowMs - active.lastPrimaryProbeAtMs >= reprobeIntervalMs;
}

export function clearActiveHaEndpoint(primaryBaseURL?: string | null): void {
  const map = getActiveEndpointMap();
  if (!primaryBaseURL) {
    map.clear();
    return;
  }
  const scope = haConnectionScope(primaryBaseURL);
  if (scope) map.delete(scope);
}

export function syncHaNativeConnection(
  baseURL: string,
  token: string,
  activeEndpointURL?: string | null,
): Promise<void> | undefined {
  const env = currentEnvKey();
  const invoke = typeof window !== "undefined" ? window.__TAURI_INTERNALS__?.invoke : undefined;
  if (!invoke) return undefined;
  const trimmedToken = token.trim();
  const scope = trimmedToken ? haConnectionScope(baseURL) : null;
  const normalizedActive =
    scope && activeEndpointURL && haConnectionScope(activeEndpointURL)
      ? activeEndpointURL.trim()
      : scope
        ? baseURL.trim()
        : null;
  const endpointScope = normalizedActive ? haConnectionScope(normalizedActive) : null;
  const previous = nativeRegistrations.get(env);
  const activeToken = scope ? trimmedToken : "";
  if (!scope && !previous) return undefined;
  if (
    previous &&
    previous.scope === scope &&
    previous.endpointScope === endpointScope &&
    previous.token === activeToken &&
    previous.status !== "failed"
  ) {
    return previous.status === "pending" ? previous.ready : undefined;
  }

  const registration: NativeRegistration = {
    scope,
    endpointUrl: normalizedActive,
    endpointScope,
    token: activeToken,
    generation: null,
    ready: Promise.resolve(),
    status: "pending",
  };
  const ready = invoke<number | void>("ha_set_connection", { baseUrl: normalizedActive }).then(
    (assigned) => {
      if (typeof assigned === "number") {
        if (!Number.isSafeInteger(assigned) || assigned <= 0) {
          registration.status = "failed";
          throw new Error("Invalid Home Assistant native generation");
        }
        registration.generation = assigned;
      } else if (assigned !== undefined && assigned !== null) {
        registration.status = "failed";
        throw new Error("Invalid Home Assistant native generation");
      }
      registration.status = "ready";
    },
    (error: unknown) => {
      registration.status = "failed";
      throw error;
    },
  );
  registration.ready = ready;
  nativeRegistrations.set(env, registration);
  void ready.catch(() => undefined);
  return ready;
}

function retireNativeHaScope(scope: string | null): Promise<void> | undefined {
  const current = nativeRegistrations.get(currentEnvKey());
  if (!current || (scope !== null && current.scope !== scope && current.scope !== null)) return undefined;
  return syncHaNativeConnection("", "");
}

const NATIVE_HA_STALE_MESSAGE = "Home Assistant connection is disabled or has changed";
const NATIVE_HA_STILL_DRAINING_MESSAGE = "Home Assistant connection still draining";

export function isNativeHaDrainTimeoutError(error: unknown): boolean {
  return nativeErrorMessage(error).includes(NATIVE_HA_STILL_DRAINING_MESSAGE);
}

function nativeErrorMessage(error: unknown): string {
  if (typeof error === "string") return error;
  if (error instanceof Error) return error.message;
  if (typeof error === "object" && error !== null) {
    const message = (error as { message?: unknown }).message;
    if (typeof message === "string") return message;
  }
  return "";
}

/**
 * A stale native registration is the same condition as a locally blocked scope, so it must reach
 * callers as `HaBlockedRequestError` instead of surfacing the native English message in the UI.
 */
export function mapNativeHaTransportError(error: unknown, scope?: string | null): unknown {
  if (!nativeErrorMessage(error).includes(NATIVE_HA_STALE_MESSAGE)) return error;
  return new HaBlockedRequestError(scope ?? "ha:");
}

export function invokeHaWithLease<T>(
  lease: HaTransportLease,
  invoke: (command: string, args: Record<string, unknown>) => Promise<T>,
  command: string,
  args: Record<string, unknown>,
): Promise<T> {
  const send = () => {
    if (!lease.isCurrent()) return Promise.reject(new HaBlockedRequestError(lease.scope ?? "ha:"));
    return invoke(command, { ...args, generation: lease.generation });
  };
  const pending = lease.nativeReady ? lease.nativeReady.then(send) : send();
  return pending.catch((error: unknown) => {
    throw mapNativeHaTransportError(error, lease.scope);
  });
}

export function isHaNativeCancelReady(): boolean {
  const override = nativeCancelReadyOverrideByEnv.get(currentEnvKey());
  return override !== undefined ? override : HA_NATIVE_CANCEL_READY;
}

export function setHaNativeCancelReadyForTests(ready: boolean | null): void {
  const key = currentEnvKey();
  if (ready === null) {
    nativeCancelReadyOverrideByEnv.delete(key);
  } else {
    nativeCancelReadyOverrideByEnv.set(key, ready);
  }
}

function getHaStopDrainTimeoutMs(): number {
  const override = stopDrainTimeoutMsOverrideByEnv.get(currentEnvKey());
  return override !== undefined ? override : DEFAULT_HA_STOP_DRAIN_TIMEOUT_MS;
}

export function setHaStopDrainTimeoutMsForTests(ms: number | null): void {
  const key = currentEnvKey();
  if (ms === null) {
    stopDrainTimeoutMsOverrideByEnv.delete(key);
  } else {
    stopDrainTimeoutMsOverrideByEnv.set(key, Math.max(1, Math.trunc(ms)));
  }
}

function getScopeEntries(): Map<string, ScopeLifecycleEntry> {
  const key = currentEnvKey();
  let map = scopeEntriesByEnv.get(key);
  if (!map) {
    map = new Map<string, ScopeLifecycleEntry>();
    scopeEntriesByEnv.set(key, map);
  }
  return map;
}

function getPhaseListeners(): Set<PhaseListener> {
  const key = currentEnvKey();
  let set = phaseListenersByEnv.get(key);
  if (!set) {
    set = new Set<PhaseListener>();
    phaseListenersByEnv.set(key, set);
  }
  return set;
}

function clearDrainTimer(entry: ScopeLifecycleEntry): void {
  if (entry.drainTimer !== null) {
    clearTimeout(entry.drainTimer);
    entry.drainTimer = null;
  }
}

function cancelPendingEnableCallbacks(entry: ScopeLifecycleEntry, meta?: HaDrainReadyMeta): void {
  if (entry.pendingEnableCallbacks.length === 0) return;
  const callbacks = entry.pendingEnableCallbacks.splice(0);
  for (const cb of callbacks) {
    try {
      cb(false, meta);
    } catch {
      // Ignore callback errors during cancellation.
    }
  }
}

function ensureEntry(scope: string): ScopeLifecycleEntry {
  const entries = getScopeEntries();
  let entry = entries.get(scope);
  if (!entry) {
    entry = {
      generation: 1,
      abandonedBeforeGen: 0,
      stopTimedOut: false,
      nativeDrainTimedOut: false,
      nativeDrain: null,
      drainTimer: null,
      lastPhase: null,
      controller: new AbortController(),
      inFlightByGen: new Map(),
      pendingEnableCallbacks: [],
    };
    entries.set(scope, entry);
  }
  return entry;
}

function activeInFlight(entry: ScopeLifecycleEntry): number {
  let sum = Number(entry.nativeDrain !== null);
  for (const [gen, count] of entry.inFlightByGen.entries()) {
    if (gen >= entry.abandonedBeforeGen) sum += count;
  }
  return sum;
}

function activeOlderInFlight(entry: ScopeLifecycleEntry): number {
  let sum = Number(entry.nativeDrain !== null);
  for (const [gen, count] of entry.inFlightByGen.entries()) {
    if (gen >= entry.abandonedBeforeGen && gen < entry.generation) sum += count;
  }
  return sum;
}

function notifyPhaseListeners(scope: string, phase: HaConnectionLifecyclePhase): void {
  const entry = getScopeEntries().get(scope);
  if (entry) {
    if (entry.lastPhase === phase) return;
    entry.lastPhase = phase;
  }
  for (const listener of [...getPhaseListeners()]) {
    try {
      listener(scope, phase);
    } catch {
      // Listener errors must never disrupt transport draining.
    }
  }
}

function armDrainTimer(scope: string, entry: ScopeLifecycleEntry): void {
  clearDrainTimer(entry);
  if (activeInFlight(entry) <= 0) return;
  const timer = setTimeout(() => {
    entry.drainTimer = null;
    if (activeInFlight(entry) <= 0) return;
    entry.stopTimedOut = true;
    cancelPendingEnableCallbacks(entry, { timedOut: true });
    notifyPhaseListeners(scope, "stop_timeout");
  }, getHaStopDrainTimeoutMs());
  // An awaited enable-after-drain settles only when this timer fires, so it must keep the runtime
  // alive; only an unawaited disable drain may unref and let a Node process exit first.
  if (entry.pendingEnableCallbacks.length === 0) {
    (timer as unknown as { unref?: () => void }).unref?.();
  }
  entry.drainTimer = timer;
}

/**
 * Test hook: whether the armed drain timer still holds the runtime open. A drain that settles an
 * awaited enable must report `true`, otherwise that await can never resolve.
 */
export function isHaDrainTimerRefedForTests(scope: string | null | undefined): boolean | null {
  const normalized = haConnectionScope(scope);
  const timer = normalized ? getScopeEntries().get(normalized)?.drainTimer : null;
  if (!timer) return null;
  const handle = timer as unknown as { hasRef?: () => boolean };
  return typeof handle.hasRef === "function" ? handle.hasRef() : true;
}

export function getHaScopeInFlightCount(scope: string | null | undefined): number {
  const normalized = haConnectionScope(scope);
  if (!normalized) return 0;
  const entry = getScopeEntries().get(normalized);
  return entry ? activeInFlight(entry) : 0;
}

export function isHaScopeStopTimedOut(scope: string | null | undefined): boolean {
  const normalized = haConnectionScope(scope);
  if (!normalized) return false;
  const entry = getScopeEntries().get(normalized);
  return Boolean(entry && (entry.nativeDrainTimedOut || (entry.stopTimedOut && activeInFlight(entry) > 0)));
}

export function getHaScopeLifecyclePhase(
  scope: string | null | undefined,
  storage?: HaGateStorageLike | null,
): HaConnectionLifecyclePhase {
  const normalized = haConnectionScope(scope);
  if (!normalized) return "enabled";
  const entry = getScopeEntries().get(normalized);
  const disabled = isHaScopeDisabledInStorage(normalized, storage);
  if (entry) {
    if (entry.nativeDrainTimedOut) return "stop_timeout";
    const draining = disabled ? activeInFlight(entry) : activeOlderInFlight(entry);
    if (draining > 0) return entry.stopTimedOut ? "stop_timeout" : "stopping";
  }
  return disabled ? "disabled" : "enabled";
}

export function beginHaScopeDisable(
  scope: string | null | undefined,
  storage?: HaGateStorageLike | null,
): HaConnectionLifecyclePhase {
  const normalized = haConnectionScope(scope);
  if (!normalized) return "disabled";
  const entry = ensureEntry(normalized);
  clearDrainTimer(entry);
  cancelPendingEnableCallbacks(entry);
  entry.stopTimedOut = false;
  entry.nativeDrainTimedOut = false;
  entry.generation += 1;
  entry.controller.abort();
  entry.controller = new AbortController();
  clearActiveHaEndpoint(normalized);
  const nativeDrain = retireNativeHaScope(normalized);
  if (nativeDrain) {
    entry.nativeDrain = nativeDrain;
    void nativeDrain.then(
      () => {
        if (entry.nativeDrain !== nativeDrain) return;
        entry.nativeDrain = null;
        entry.nativeDrainTimedOut = false;
        finishDrain(normalized, entry, storage);
      },
      (error: unknown) => {
        if (entry.nativeDrain !== nativeDrain) return;
        entry.nativeDrain = null;
        clearDrainTimer(entry);
        if (isNativeHaDrainTimeoutError(error)) {
          // Native confirmed a blocking worker did not exit within its drain deadline.
          // Keep `stop_timeout` visible so the user can retry draining (`abandonHungHaScopeInFlight`).
          entry.nativeDrainTimedOut = true;
          entry.stopTimedOut = true;
          cancelPendingEnableCallbacks(entry, { timedOut: true });
          notifyPhaseListeners(normalized, "stop_timeout");
        } else {
          // A rejected registration (e.g. IPC unavailable) must not pin the lifecycle at
          // `stop_timeout` or starve later `requestHaScopeEnableAfterDrain`.
          entry.nativeDrainTimedOut = false;
          finishDrain(normalized, entry, storage);
        }
      },
    );
  }
  const draining = activeInFlight(entry) > 0;
  const phase: HaConnectionLifecyclePhase = draining ? "stopping" : "disabled";
  if (draining) {
    armDrainTimer(normalized, entry);
  }
  notifyPhaseListeners(normalized, phase);
  return phase;
}

/**
 * Abandons hung pre-timeout in-flight tracking so user-initiated retry / re-enable
 * can recover from `stop_timeout` without allowing late settlement of abandoned
 * generations (`lease.isCurrent() === false`) to write state.
 */
export function abandonHungHaScopeInFlight(
  scope: string | null | undefined,
  storage?: HaGateStorageLike | null,
): HaConnectionLifecyclePhase {
  const normalized = haConnectionScope(scope);
  if (!normalized) return "disabled";
  const entry = ensureEntry(normalized);
  clearDrainTimer(entry);
  cancelPendingEnableCallbacks(entry);
  if (entry.nativeDrain || entry.nativeDrainTimedOut) return beginHaScopeDisable(normalized, storage);
  entry.abandonedBeforeGen = entry.generation;
  entry.generation += 1;
  entry.controller.abort();
  entry.controller = new AbortController();
  entry.stopTimedOut = false;
  entry.nativeDrainTimedOut = false;
  const nextPhase: HaConnectionLifecyclePhase = isHaScopeDisabledInStorage(normalized, storage)
    ? "disabled"
    : "enabled";
  notifyPhaseListeners(normalized, nextPhase);
  return nextPhase;
}

export function requestHaScopeEnableAfterDrain(
  scope: string | null | undefined,
  onReady: (ready: boolean, meta?: HaDrainReadyMeta) => void,
  storage?: HaGateStorageLike | null,
): { readonly immediate: boolean; readonly generation: number } {
  const normalized = haConnectionScope(scope);
  if (!normalized) {
    onReady(true);
    return { immediate: true, generation: 0 };
  }
  const entry = ensureEntry(normalized);
  if (entry.nativeDrainTimedOut && activeInFlight(entry) <= 0) {
    clearDrainTimer(entry);
    cancelPendingEnableCallbacks(entry);
    notifyPhaseListeners(normalized, "stop_timeout");
    onReady(false, { timedOut: true });
    return { immediate: false, generation: entry.generation };
  }
  if (activeInFlight(entry) > 0) {
    entry.stopTimedOut = false;
    cancelPendingEnableCallbacks(entry);
    entry.pendingEnableCallbacks = [onReady];
    armDrainTimer(normalized, entry);
    notifyPhaseListeners(normalized, "stopping");
    return { immediate: false, generation: entry.generation };
  }
  clearDrainTimer(entry);
  entry.stopTimedOut = false;
  cancelPendingEnableCallbacks(entry);
  entry.generation += 1;
  entry.controller = new AbortController();
  if (!isHaScopeDisabledInStorage(normalized, storage)) {
    notifyPhaseListeners(normalized, "enabled");
    onReady(true);
  } else {
    onReady(false);
  }
  return { immediate: true, generation: entry.generation };
}

export function clearHaScopeLifecycle(scope?: string | null): void {
  const entries = getScopeEntries();
  const normalized = haConnectionScope(scope);
  clearActiveHaEndpoint(normalized);
  if (!scope || normalized) void retireNativeHaScope(normalized);
  if (!scope) {
    for (const [key, entry] of entries.entries()) {
      clearDrainTimer(entry);
      cancelPendingEnableCallbacks(entry);
      entry.generation += 1;
      entry.controller.abort();
      entry.controller = new AbortController();
      entries.delete(key);
    }
    return;
  }
  if (!normalized) return;
  const entry = entries.get(normalized);
  if (!entry) return;
  clearDrainTimer(entry);
  cancelPendingEnableCallbacks(entry);
  entry.generation += 1;
  entry.controller.abort();
  entry.controller = new AbortController();
  entries.delete(normalized);
}

function finishDrain(scope: string, entry: ScopeLifecycleEntry, storage?: HaGateStorageLike | null): void {  if (activeInFlight(entry) > 0 || getScopeEntries().get(scope) !== entry) return;
  clearDrainTimer(entry);
  entry.stopTimedOut = false;
  const disabled = isHaScopeDisabledInStorage(scope, storage);
  if (entry.pendingEnableCallbacks.length > 0 && !disabled) {
    const callbacks = entry.pendingEnableCallbacks.splice(0);
    entry.generation += 1;
    entry.controller = new AbortController();
    notifyPhaseListeners(scope, "enabled");
    for (const callback of callbacks) callback(true);
    return;
  }
  cancelPendingEnableCallbacks(entry);
  notifyPhaseListeners(scope, disabled ? "disabled" : "enabled");
}

export function acquireHaTransportLease(
  baseURL: string,
  options?: {
    readonly storage?: HaGateStorageLike | null;
    readonly token?: string;
    readonly endpointURL?: string | null;
  },
): HaTransportLease | null {
  const scope = haConnectionScope(baseURL);
  if (!scope) {
    if (baseURL.trim() !== "") return null;
    const fallbackController = new AbortController();
    let released = false;
    return {
      scope: null,
      endpointURL: baseURL,
      generation: 0,
      signal: fallbackController.signal,
      isCurrent: () => !released && !fallbackController.signal.aborted,
      release: () => {
        released = true;
      },
    };
  }
  if (getHaScopeLifecyclePhase(scope, options?.storage) !== "enabled") {
    return null;
  }
  const env = currentEnvKey();
  const hasNativeHost = typeof window !== "undefined" && Boolean(window.__TAURI_INTERNALS__?.invoke);
  const requestedEndpointURL = options?.endpointURL?.trim() || null;
  const requestedEndpointScope = requestedEndpointURL ? haConnectionScope(requestedEndpointURL) : null;
  if (requestedEndpointURL && !requestedEndpointScope) {
    return null;
  }
  let registration = nativeRegistrations.get(env);
  if (hasNativeHost) {
    const token = options?.token?.trim() ?? "";
    const needsEndpointSwitch =
      registration !== undefined &&
      registration.status !== "failed" &&
      registration.scope === scope &&
      requestedEndpointScope !== null &&
      registration.endpointScope !== requestedEndpointScope &&
      token !== "" &&
      registration.token === token;
    if (!registration || needsEndpointSwitch) {
      if (!token) return null;
      syncHaNativeConnection(baseURL, token, requestedEndpointURL ?? getActiveHaEndpointUrl(baseURL));
      registration = nativeRegistrations.get(env);
      if (!registration) return null;
    }
    if (
      registration.status === "failed" ||
      registration.scope !== scope ||
      (requestedEndpointScope !== null && registration.endpointScope !== requestedEndpointScope) ||
      (options?.token !== undefined && registration.token !== options.token.trim())
    ) {
      return null;
    }
  } else if (
    registration &&
    (registration.status === "failed" ||
      registration.scope !== scope ||
      (requestedEndpointScope !== null && registration.endpointScope !== requestedEndpointScope) ||
      (options?.token !== undefined && registration.token !== options.token.trim()))
  ) {
    return null;
  }
  const activeEndpointURL =
    requestedEndpointURL ?? registration?.endpointUrl ?? getActiveHaEndpointUrl(baseURL) ?? baseURL;
  const entry = ensureEntry(scope);
  const leaseGeneration = entry.generation;
  const leaseSignal = entry.controller.signal;
  entry.inFlightByGen.set(leaseGeneration, (entry.inFlightByGen.get(leaseGeneration) ?? 0) + 1);
  let released = false;

  return {
    scope,
    endpointURL: activeEndpointURL,
    get generation(): number {
      return registration ? (registration.generation ?? 0) : leaseGeneration;
    },
    ...(registration && registration.status !== "ready" ? { nativeReady: registration.ready } : {}),
    signal: leaseSignal,
    isCurrent(storage?: HaGateStorageLike | null): boolean {
      const effectiveStorage = storage === undefined ? options?.storage : storage;
      return (
        nativeRegistrations.get(env) === registration &&
        (!registration || registration.status !== "failed") &&
        !leaseSignal.aborted &&
        leaseGeneration >= entry.abandonedBeforeGen &&
        entry.generation === leaseGeneration &&
        activeOlderInFlight(entry) === 0 &&
        !isHaScopeDisabledInStorage(scope, effectiveStorage)
      );
    },
    release(): void {
      if (released) return;
      released = true;
      const prev = entry.inFlightByGen.get(leaseGeneration) ?? 0;
      if (prev <= 1) {
        entry.inFlightByGen.delete(leaseGeneration);
      } else {
        entry.inFlightByGen.set(leaseGeneration, prev - 1);
      }
      if (leaseGeneration < entry.abandonedBeforeGen) {
        return;
      }
      finishDrain(scope, entry, options?.storage);
    },
  };
}

export function subscribeHaScopeLifecycle(
  listener: (scope: string, phase: HaConnectionLifecyclePhase) => void,
): () => void {
  const listeners = getPhaseListeners();
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

export interface HaDrainWaitResult {
  readonly drained: boolean;
  readonly timedOut: boolean;
}

/**
 * Resolves once nothing of `scope` is still in flight, or when the stop drain times out.
 *
 * Connection removal uses this between "stop using it" and "delete its credentials": a transport
 * still holding the old generation must finish (or time out) before the token it carries is gone.
 */
export function waitForHaScopeDrained(
  scope: string | null | undefined,
  timeoutMs: number = getHaStopDrainTimeoutMs(),
): Promise<HaDrainWaitResult> {
  const normalized = haConnectionScope(scope);
  if (!normalized || (getHaScopeInFlightCount(normalized) === 0 && !isHaScopeStopTimedOut(normalized))) {
    return Promise.resolve({ drained: true, timedOut: false });
  }
  if (isHaScopeStopTimedOut(normalized)) {
    return Promise.resolve({ drained: false, timedOut: true });
  }
  return new Promise<HaDrainWaitResult>((resolve) => {
    let settled = false;
    let timer: ReturnType<typeof setTimeout> | null = null;
    let unsubscribe = (): void => undefined;
    const finish = (result: HaDrainWaitResult): void => {
      if (settled) return;
      settled = true;
      if (timer !== null) clearTimeout(timer);
      unsubscribe();
      resolve(result);
    };
    timer = setTimeout(() => finish({ drained: false, timedOut: true }), Math.max(1, timeoutMs));
    unsubscribe = subscribeHaScopeLifecycle((changed, phase) => {
      if (changed !== normalized) return;
      if (phase === "stop_timeout") {
        finish({ drained: false, timedOut: true });
        return;
      }
      if (phase === "disabled" || phase === "enabled") {
        finish({ drained: getHaScopeInFlightCount(normalized) === 0, timedOut: false });
      }
    });
    // The drain may have finished between the check above and the subscription.
    if (getHaScopeInFlightCount(normalized) === 0) finish({ drained: true, timedOut: false });
    else if (isHaScopeStopTimedOut(normalized)) finish({ drained: false, timedOut: true });
  });
}

export function resetHaTransportGateForTests(): void {
  const entries = getScopeEntries();
  for (const entry of entries.values()) {
    clearDrainTimer(entry);
    cancelPendingEnableCallbacks(entry);
    entry.controller.abort();
  }
  entries.clear();
  getPhaseListeners().clear();
  const envKey = currentEnvKey();
  nativeRegistrations.delete(envKey);
  activeEndpointsByEnv.delete(envKey);
  nativeCancelReadyOverrideByEnv.delete(envKey);
  stopDrainTimeoutMsOverrideByEnv.delete(envKey);
}
