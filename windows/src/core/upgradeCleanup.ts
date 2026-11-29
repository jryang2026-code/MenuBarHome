/**
 * One-shot 1.4.x → 1.5.0 Windows upgrade cleanup (PC).
 * Invokes the dedicated zero-argument native Rust command (`run_upgrade_cleanup_1_5_0`) and clears
 * confirmed retired `localStorage` keys. Marks done only when every required step succeeds.
 */
export const UPGRADE_CLEANUP_1_5_0_DONE_KEY = "upgrade_cleanup_1_5_0_done";

export interface NativeUpgradeCleanupReport {
  readonly completed: boolean;
  readonly removedSecrets?: number;
  readonly removedPaths?: readonly string[];
  readonly terminatedPids?: readonly number[];
  readonly failures?: readonly string[];
}

export interface UpgradeCleanupResult {
  readonly completed: boolean;
  readonly skippedAlreadyDone: boolean;
  readonly removedStorageKeys: readonly string[];
  readonly nativeCompleted: boolean;
}

export interface UpgradeCleanupDeps {
  readonly storage?: Pick<Storage, "getItem" | "setItem" | "removeItem" | "key" | "length"> | null;
  readonly invokeNative?: (() => Promise<NativeUpgradeCleanupReport | null | undefined>) | null;
  readonly logWarn?: (message: string, detail?: unknown) => void;
}

/** Confirmed retired `localStorage` keys (P3/P5/P6/P7). Never touches active settings, accounts, registry, or sensor history. */
export const RETIRED_WINDOWS_STORAGE_KEYS: readonly string[] = [
  "tv_bridge_config_v1", "external_display_ddc_enabled", "weekly_health_report_delivered_at_v1",
  "offline_day_history_v1", "offline_outage_spans_v1", "menumijia.windows.diagnosticsErrors.v1",
  "menumijia.windows.energyPrice.v1", "menumijia.windows.energyHistory.v1", "menumijia.windows.scheduledCommands.v1",
  "automation_rules_v1", "automation_context_stack_v1", "automation_trigger_last_fired_v1", "automation_run_history_v1",
  "menubarmijia.cameraChannels", "menubarmijia.cameraLocalIPs", "menubarmijia.cameraPipAutoOpen", "menubarmijia.cameraPipPinnedSwitches",
];

export function isRetiredWindowsStorageKey(key: string): boolean {
  return RETIRED_WINDOWS_STORAGE_KEYS.includes(key) || key.startsWith("menumijia.windows.energyHistory.v1.");
}

function defaultStorage(): Storage | null {
  try { return typeof localStorage === "undefined" ? null : localStorage; } catch { return null; }
}

function defaultInvokeNative(): (() => Promise<NativeUpgradeCleanupReport | null | undefined>) | null {
  const invoke = typeof window !== "undefined"
    ? (window as { __TAURI_INTERNALS__?: { invoke?: (cmd: string) => Promise<unknown> } }).__TAURI_INTERNALS__?.invoke
    : undefined;
  return typeof invoke === "function"
    ? () => invoke("run_upgrade_cleanup_1_5_0") as Promise<NativeUpgradeCleanupReport | null | undefined>
    : null;
}

export async function runUpgradeCleanup150(deps: UpgradeCleanupDeps = {}): Promise<UpgradeCleanupResult> {
  const warn = deps.logWarn ?? ((msg: string, detail?: unknown) => console.warn(msg, detail));
  const storage = deps.storage !== undefined ? deps.storage : defaultStorage();
  const invokeNative = deps.invokeNative !== undefined ? deps.invokeNative : defaultInvokeNative();

  if (storage) {
    try {
      if (storage.getItem(UPGRADE_CLEANUP_1_5_0_DONE_KEY) === "1") {
        return { completed: true, skippedAlreadyDone: true, removedStorageKeys: [], nativeCompleted: true };
      }
    } catch (error) {
      warn("[upgrade-cleanup] failed to read completion flag", error);
      return { completed: false, skippedAlreadyDone: false, removedStorageKeys: [], nativeCompleted: false };
    }
  }

  const removedStorageKeys: string[] = [];
  let storageOk = storage !== null;
  if (storage) {
    try {
      const targets = new Set<string>(RETIRED_WINDOWS_STORAGE_KEYS);
      for (let i = 0; i < storage.length; i += 1) {
        const key = storage.key(i);
        if (key && isRetiredWindowsStorageKey(key)) targets.add(key);
      }
      for (const key of targets) {
        if (storage.getItem(key) !== null) { storage.removeItem(key); removedStorageKeys.push(key); }
      }
    } catch (error) {
      storageOk = false;
      warn("[upgrade-cleanup] failed to clear retired storage keys", error);
    }
  }

  let nativeCompleted = false;
  if (invokeNative) {
    try {
      const report = await invokeNative();
      nativeCompleted = report?.completed === true;
      if (!nativeCompleted) warn("[upgrade-cleanup] native cleanup incomplete; will retry next launch", report?.failures);
    } catch (error) {
      warn("[upgrade-cleanup] native cleanup invocation failed", error);
    }
  }

  const completed = storageOk && nativeCompleted;
  if (completed && storage) {
    try { storage.setItem(UPGRADE_CLEANUP_1_5_0_DONE_KEY, "1"); } catch (error) {
      warn("[upgrade-cleanup] failed to persist completion flag", error);
      return { completed: false, skippedAlreadyDone: false, removedStorageKeys, nativeCompleted };
    }
  }
  return { completed, skippedAlreadyDone: false, removedStorageKeys, nativeCompleted };
}

export function scheduleUpgradeCleanup150(): void {
  const storage = defaultStorage();
  try { if (storage?.getItem(UPGRADE_CLEANUP_1_5_0_DONE_KEY) === "1") return; } catch { return; }
  if (!defaultInvokeNative()) return;
  setTimeout(() => { void runUpgradeCleanup150(); }, 0);
}
