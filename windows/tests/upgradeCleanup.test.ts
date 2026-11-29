import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { RETIRED_WINDOWS_STORAGE_KEYS, UPGRADE_CLEANUP_1_5_0_DONE_KEY, runUpgradeCleanup150 } from "../src/core/upgradeCleanup.js";

function createFakeStorage(initial: Record<string, string> = {}) {
  const map = new Map<string, string>(Object.entries(initial));
  return {
    get length() { return map.size; },
    key(index: number) { return Array.from(map.keys())[index] ?? null; },
    getItem(k: string) { return map.get(k) ?? null; },
    setItem(k: string, v: string) { map.set(k, v); },
    removeItem(k: string) { map.delete(k); },
  };
}

describe("runUpgradeCleanup150 (Windows)", () => {
  it("runs native cleanup once, removes retired storage keys, preserves active state, and is idempotent", async () => {
    const keepKeys = ["menumijia.windows.settings.v2", "menumijia.windows.miAccounts.v1", "menumijia.windows.capabilitySelection.v1", "menumijia.windows.canonicalDevices.v1"];
    const dropKeys = [...RETIRED_WINDOWS_STORAGE_KEYS, "menumijia.windows.energyHistory.v1.home1"];
    const storage = createFakeStorage(Object.fromEntries([...keepKeys, ...dropKeys].map((k) => [k, "v"])));
    let nativeCalls = 0;
    const warnings: string[] = [];

    const first = await runUpgradeCleanup150({
      storage, invokeNative: async () => { nativeCalls += 1; return { completed: true, removedSecrets: 4 }; }, logWarn: (m) => warnings.push(m),
    });
    assert.equal(first.completed, true);
    assert.equal(first.skippedAlreadyDone, false);
    assert.equal(nativeCalls, 1);
    assert.equal(warnings.length, 0);
    assert.equal(storage.getItem(UPGRADE_CLEANUP_1_5_0_DONE_KEY), "1");
    for (const k of dropKeys) assert.equal(storage.getItem(k), null, `expected ${k} removed`);
    for (const k of keepKeys) assert.equal(storage.getItem(k), "v", `expected ${k} preserved`);

    const second = await runUpgradeCleanup150({
      storage, invokeNative: async () => { nativeCalls += 1; return { completed: true }; }, logWarn: (m) => warnings.push(m),
    });
    assert.equal(second.completed, true);
    assert.equal(second.skippedAlreadyDone, true);
    assert.equal(nativeCalls, 1);
  });

  it("leaves done flag unset on native incomplete result and retries next run", async () => {
    const storage = createFakeStorage({ automation_rules_v1: "[]" });
    let ok = false;
    const warnings: string[] = [];
    const invokeNative = async () => ({ completed: ok, failures: ok ? [] : ["cred_enumerate_failed"] });

    const failed = await runUpgradeCleanup150({ storage, invokeNative, logWarn: (m) => warnings.push(m) });
    assert.equal(failed.completed, false);
    assert.equal(storage.getItem(UPGRADE_CLEANUP_1_5_0_DONE_KEY), null);
    assert.equal(warnings.length, 1);

    ok = true;
    const retried = await runUpgradeCleanup150({ storage, invokeNative, logWarn: (m) => warnings.push(m) });
    assert.equal(retried.completed, true);
    assert.equal(storage.getItem(UPGRADE_CLEANUP_1_5_0_DONE_KEY), "1");
  });

  it("swallows native exceptions and missing native bridge without throwing or marking done", async () => {
    const storage = createFakeStorage();
    const warnings: string[] = [];
    const thrown = await runUpgradeCleanup150({
      storage, invokeNative: async () => { throw new Error("ipc unavailable"); }, logWarn: (m) => warnings.push(m),
    });
    assert.equal(thrown.completed, false);
    assert.equal(storage.getItem(UPGRADE_CLEANUP_1_5_0_DONE_KEY), null);
    assert.equal(warnings.length, 1);

    const noNative = await runUpgradeCleanup150({ storage, invokeNative: null, logWarn: (m) => warnings.push(m) });
    assert.equal(noNative.completed, false);
    assert.equal(storage.getItem(UPGRADE_CLEANUP_1_5_0_DONE_KEY), null);
  });
});
