import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { closeTestWindow, mountTestWindow } from "./uiHarness.js";
import { setLanguage } from "../src/core/i18n.js";
import { readConnectionRemovalState } from "../src/core/connectionRemoval.js";
import { DUAL_SOURCE_ENABLED_STORAGE_KEY } from "../src/core/dualSourceProvider.js";
import { acquireHaTransportLease, getHaScopeLifecyclePhase, isHaScopeDisabledInStorage } from "../src/core/haTransportGate.js";
import {
  CAPABILITY_SELECTION_STORAGE_KEY,
  DISABLED_CONNECTIONS_STORAGE_KEY,
  MI_ACCOUNT_CAPABILITY_STORAGE_KEY,
  evaluateDeviceEntityWriteGate,
  evaluateDisabledDeviceUrlGate,
  evaluateIntentsWriteGate,
  evaluateQuickActionSourceWriteGate,
  filterEnabledMiAccounts,
  isHaScopeEnabledInState,
  isMiSessionEnabledInState,
  planWritableAllOff,
  queueMiAccountReenableFromLogin,
  removeDisconnectedHaFromSelection,
  removeSignedOutMiAccountFromSelection,
  resolveMiAccountSelectionState,
  writeMiAccountSelectionMutation,
} from "../src/core/miAccountControl.js";
import { makeMiAccount } from "../src/core/miAccountsStore.js";
import { serializeMiSession } from "../src/core/secureStore.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { getHostHaLifecyclePhase, getHostMiAccountsStore, isDualSourceEnabled, isHostHaEnabled, isHostMiSessionEnabled, resolveHostMiSelectionState, setHostDualSourceEnabled } from "../src/ui/cloudRefresh.js";
import { setHaConnectionEnabledOnHost, setMiAccountEnabledOnHost } from "../src/ui/connectionsAndDiagView.js";
import { resolveConnectionStatus } from "../src/ui/connectionStatus.js";
import {
  detectPersistedLocalData,
  evaluateLegacyOnboardingMigration,
  loadSettings,
} from "../src/ui/settings.js";

let dom: Window;

function el<T extends HTMLElement = HTMLElement>(selector: string): T {
  const found = document.querySelector<T>(selector);
  assert.ok(found, `Missing element: ${selector}`);
  return found;
}

async function click(selector: string): Promise<void> {
  el(selector).click();
  await setImmediate();
}

function typeInput(selector: string, value: string): void {
  const input = el<HTMLInputElement>(selector);
  input.value = value;
  input.dispatchEvent(new window.Event("input", { bubbles: true }));
}

function readStoredMigrationComplete(): boolean | null {
  const raw = localStorage.getItem(MI_ACCOUNT_CAPABILITY_STORAGE_KEY);
  if (!raw) return null;
  const parsed = JSON.parse(raw) as { migrationComplete?: unknown };
  return typeof parsed.migrationComplete === "boolean" ? parsed.migrationComplete : null;
}

function qrTicketResponse() {
  return {
    status: 200, headers: {},
    body: JSON.stringify({
      qr: "https://account.xiaomi.com/image",
      loginUrl: "https://account.xiaomi.com/login",
      lp: "https://account.xiaomi.com/poll",
      timeout: 60,
    }),
  };
}

function qrScanResponse() {
  return {
    status: 200, headers: {},
    body: JSON.stringify({ userId: "10086", ssecurity: "c21hcnQ=", location: "https://sts.api.io.mi.com/sts" }),
  };
}

describe("P4a-W / WP4a · First-run 3-card onboarding, on-demand LAN gate, and legacy migration", () => {
  beforeEach(() => {
    dom = mountTestWindow();
    setLanguage("zh-Hans");
  });

  afterEach(async () => {
    await closeTestWindow(dom);
  });

  it("preserves disabled connections when upgrading from a 1.4.x capabilitySelection.v1 blob and fails closed on corrupt blobs", () => {
    const legacy14x = {
      schemaVersion: 1,
      migrationComplete: true,
      disabledMiAccountIds: ["cn:10086"],
      disabledHaScopes: ["ha:http://192.168.1.9:8123"],
      enabledCategories: ["light", "switch"],
      enabledFeatures: ["quick-actions"],
      pausedQuickActionIds: ["lightsOff"],
      pendingRevalidationAccountIds: ["mi:cn:10086"],
      knownDisabledDevices: [
        {
          id: "cn:10086/did-1",
          rawDid: "did-1",
          name: "客厅灯",
          category: "light",
          accountId: "mi:cn:10086",
          entityIds: ["cn:10086/did-1", "miot:did-1:2"],
        },
      ],
      knownDisabledHaDevices: [
        {
          id: "ha:light.hall",
          rawHaId: "light.hall",
          name: "玄关灯",
          category: "light",
          scope: "ha:http://192.168.1.9:8123",
          entityIds: ["light.hall"],
        },
      ],
    };
    localStorage.setItem(CAPABILITY_SELECTION_STORAGE_KEY, JSON.stringify(legacy14x));
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), null);
    assert.equal(isHaScopeDisabledInStorage("http://192.168.1.9:8123", localStorage), true);

    const upgraded = resolveMiAccountSelectionState({
      storage: localStorage,
      accounts: [],
      haBaseURL: "http://192.168.1.9:8123",
      haToken: "tok",
      connectionMode: "homeAssistant",
      hasExistingPreferences: true,
    });
    assert.equal(upgraded.mode, "explicit");
    assert.equal(upgraded.disabledAccountIds.has("mi:cn:10086"), true);
    assert.equal(upgraded.disabledHaScopes.has("ha:http://192.168.1.9:8123"), true);
    assert.equal(upgraded.knownDisabledDevices.length, 1);
    assert.equal(upgraded.knownDisabledDevices[0]?.deviceKind, "light");
    assert.equal(upgraded.knownDisabledHaDevices.length, 1);

    assert.equal(upgraded.persistIfMigrationReady(), true);
    const migratedRaw = localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY);
    assert.ok(migratedRaw, "migrates 1.4.x disabled connections into disabledConnections.v1");
    const migrated = JSON.parse(migratedRaw!) as Record<string, unknown>;
    assert.deepEqual(migrated["disabledMiAccountIds"], ["cn:10086"]);
    assert.deepEqual(migrated["disabledHaScopes"], ["ha:http://192.168.1.9:8123"]);
    assert.equal("enabledCategories" in migrated, false);
    assert.equal("pausedQuickActionIds" in migrated, false);
    assert.equal(isHaScopeDisabledInStorage("http://192.168.1.9:8123", localStorage), true);

    // Corrupt 1.4.x blob fails closed without overwriting.
    localStorage.clear();
    localStorage.setItem(CAPABILITY_SELECTION_STORAGE_KEY, "{not-json");
    const corrupt = resolveMiAccountSelectionState({
      storage: localStorage,
      accounts: [],
      hasExistingPreferences: true,
    });
    assert.equal(corrupt.mode, "uncertainFallback");
    assert.equal(corrupt.persistIfMigrationReady(), false);
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), null);

    // Fresh install keeps empty disabled sets and does not seal migrationComplete prematurely.
    localStorage.clear();
    const freshLoaded = loadSettings();
    assert.equal(evaluateLegacyOnboardingMigration(freshLoaded).shouldShowOnboarding, true);
    const freshState = resolveHostMiSelectionState({
      settings: freshLoaded.settings,
      loadedSettings: freshLoaded,
      timerCredentialsReady: false,
    });
    assert.equal(freshState.mode, "freshInstall");
    assert.equal(readStoredMigrationComplete(), null, "fresh install must not prematurely seal migrationComplete");
  });

  it("fails closed when disabledConnections.v1 is corrupt/incomplete even with valid legacy, and migrates 1.4.0 legacy only when new key is absent", async () => {
    const haUrl = "http://192.168.1.9:8123", haScope = `ha:${haUrl}`;
    const sessA = { userId: "10086", cUserId: "c1", passToken: "p1", serviceToken: "s1", ssecurity: "k1", region: "cn" };
    const sessB = { userId: "20086", cUserId: "c2", passToken: "p2", serviceToken: "s2", ssecurity: "k2", region: "cn" };
    const acctA = makeMiAccount(sessA), acctB = makeMiAccount(sessB);
    const staleLegacyEnabled = JSON.stringify({ schemaVersion: 1, migrationComplete: true, disabledMiAccountIds: [] });

    for (const badNew of ["{corrupt", JSON.stringify({ schemaVersion: 1 })]) {
      localStorage.clear();
      localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "homeAssistant", haBaseURL: haUrl, haToken: "tok", hasCompletedOnboarding: true }));
      localStorage.setItem(CAPABILITY_SELECTION_STORAGE_KEY, staleLegacyEnabled);
      localStorage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, badNew);
      assert.equal(isHaScopeDisabledInStorage(haUrl, localStorage), true);
      assert.equal(acquireHaTransportLease(haUrl, { storage: localStorage }), null);
      const blocked = resolveMiAccountSelectionState({ storage: localStorage, accounts: [acctA, acctB], haBaseURL: haUrl, haToken: "tok", dualSourceEnabled: true, hasExistingPreferences: true });
      assert.equal(blocked.mode, "uncertainFallback");
      assert.equal(blocked.connectionStorageBlocked, true);
      assert.deepEqual(filterEnabledMiAccounts([acctA, acctB], blocked), []);
      assert.equal(isHaScopeEnabledInState(haScope, blocked), false);
      assert.equal(blocked.persistIfMigrationReady(), false);
      assert.equal(writeMiAccountSelectionMutation({ storage: localStorage, mutate: (p) => p }), false);
      assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), badNew);
      const ctx = { state: blocked, accounts: [acctA, acctB], devices: [], scenes: [], haBaseURL: haUrl, haToken: "tok", connectionMode: "xiaomiCloud", dualSourceEnabled: true };
      assert.notEqual(evaluateDeviceEntityWriteGate({ targetKind: "device", targetIdOrEntityId: "light.hall", resolvedActiveDeviceId: null, context: ctx }), null);
      assert.notEqual(evaluateDeviceEntityWriteGate({ targetKind: "device", targetIdOrEntityId: `${acctA.id}/did-1`, resolvedActiveDeviceId: null, context: ctx }), null);
      assert.notEqual(evaluateDisabledDeviceUrlGate("light.hall", { connectionMode: "homeAssistant", haBaseURL: haUrl, haToken: "tok" }, localStorage), null);

      const app = new MenuMijiaWindowsApp(el("#app"));
      await setImmediate();
      assert.equal(app.identityMigrationDiagnostic, "corrupt_capability_selection_storage");
      assert.equal(resolveConnectionStatus(app).action?.kind, "retryIdentity");
      assert.equal(isHostHaEnabled(app), false);
      assert.equal(isHostMiSessionEnabled(app, sessA), false);
      await app.retryIdentityMigration();
      assert.equal(app.identityMigrationDiagnostic, "corrupt_capability_selection_storage");
      localStorage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, staleLegacyEnabled);
      await app.retryIdentityMigration();
      assert.equal(app.identityMigrationDiagnostic, null);
      assert.equal(isHostHaEnabled(app), true);
      assert.equal(isHostMiSessionEnabled(app, sessA), true);
      app.dispose();
    }

    localStorage.clear();
    localStorage.setItem(CAPABILITY_SELECTION_STORAGE_KEY, JSON.stringify({ schemaVersion: 1, migrationComplete: true, disabledMiAccountIds: [acctA.id] }));
    const migrated = resolveMiAccountSelectionState({ storage: localStorage, accounts: [acctA, acctB], haBaseURL: haUrl, haToken: "tok", dualSourceEnabled: true, hasExistingPreferences: true });
    assert.equal(migrated.mode, "explicit");
    assert.deepEqual(filterEnabledMiAccounts([acctA, acctB], migrated).map((a) => a.id), [acctB.id]);
    assert.equal(isHaScopeEnabledInState(haScope, migrated), true);

    localStorage.clear();
    localStorage.setItem(CAPABILITY_SELECTION_STORAGE_KEY, JSON.stringify({ schemaVersion: 1 }));
    assert.equal(isHaScopeDisabledInStorage(haUrl, localStorage), true);

    localStorage.clear();
    assert.equal(isHaScopeDisabledInStorage(haUrl, localStorage), false);
    const freshConfigured = resolveMiAccountSelectionState({ storage: localStorage, accounts: [acctA], haBaseURL: haUrl, haToken: "tok", dualSourceEnabled: true });
    assert.equal(freshConfigured.mode, "legacyPreserved");
    assert.deepEqual(filterEnabledMiAccounts([acctA], freshConfigured).map((a) => a.id), [acctA.id]);
    assert.equal(isHaScopeEnabledInState(haScope, freshConfigured), true);
    assert.equal(evaluateLegacyOnboardingMigration(loadSettings()).shouldShowOnboarding, true);
  });

  it("recovers from corrupt disabledConnections.v1 only via explicit Settings enable of one connection, keeping others disabled and quarantining raw", async () => {
    const haUrl = "http://192.168.1.9:8123", haScope = `ha:${haUrl}`;
    const sessX = { userId: "10086", cUserId: "c1", passToken: "p1", serviceToken: "s1", ssecurity: "k1", region: "cn" };
    const sessY = { userId: "20086", cUserId: "c2", passToken: "p2", serviceToken: "s2", ssecurity: "k2", region: "cn" };
    const acctX = makeMiAccount(sessX), acctY = makeMiAccount(sessY);
    const vault = new Map([["mi_session", serializeMiSession(sessX)], [`mi_session_${acctX.slotId}`, serializeMiSession(sessX)], [`mi_session_${acctY.slotId}`, serializeMiSession(sessY)], ["ha_token", "tok"]]);
    const haSetCalls: Array<Record<string, unknown>> = [];
    let gen = 0;
    Object.defineProperty(window, "__TAURI_INTERNALS__", { configurable: true, value: { invoke: async (cmd: string, args: Record<string, unknown> = {}) => {
      if (cmd === "secure_store_get") return vault.get(String(args["name"] ?? "")) ?? null;
      if (cmd === "secure_store_list_mi_account_slots") return [acctX.slotId, acctY.slotId];
      if (cmd === "ha_set_connection") { haSetCalls.push(args); return ++gen; }
      return null;
    } } });
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "xiaomiCloud", haBaseURL: haUrl, dualSourceEnabled: true, hasCompletedOnboarding: true }));
    localStorage.setItem("menumijia.windows.miAccountsIndex.v1", JSON.stringify([acctX, acctY].map(({ id, slotId, region, maskedUserId }) => ({ id, slotId, region, maskedUserId }))));
    localStorage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, "{corrupt");

    const app = new MenuMijiaWindowsApp(el("#app"));
    await app.initialCredentialsReady;
    await getHostMiAccountsStore(app).load();
    app.openSettingsSheet("connection");
    await setImmediate();

    for (const sel of [`[data-mi-account-enabled="${acctX.id}"]`, `[data-mi-account-enabled="${acctY.id}"]`, "[data-ha-connection-enabled]"]) {
      const box = el<HTMLInputElement>(sel);
      assert.equal(box.checked, false); assert.equal(box.disabled, false);
    }
    assert.equal(el<HTMLButtonElement>("[data-ha-reenable]").disabled, false);

    removeSignedOutMiAccountFromSelection(acctX.id, localStorage);
    removeDisconnectedHaFromSelection(haScope, localStorage);
    queueMiAccountReenableFromLogin(acctX.id, { storage: localStorage });
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt");
    assert.equal(localStorage.getItem(`${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable`), null);

    const origGetItem = localStorage.getItem.bind(localStorage);
    Object.defineProperty(localStorage, "getItem", { configurable: true, writable: true, value: (k: string) => { if (k === DISABLED_CONNECTIONS_STORAGE_KEY) throw new Error("EIO"); return origGetItem(k); } });
    try { assert.equal((await setMiAccountEnabledOnHost(app, acctX.id, true)).status, "blocked"); assert.equal(app.identityMigrationDiagnostic, "corrupt_capability_selection_storage"); }
    finally { Object.defineProperty(localStorage, "getItem", { configurable: true, writable: true, value: origGetItem }); }

    assert.equal((await setMiAccountEnabledOnHost(app, acctX.id, true)).status, "applied");
    assert.equal(localStorage.getItem(`${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable`), "{corrupt");
    assert.equal(app.identityMigrationDiagnostic, null);
    assert.equal(isHostMiSessionEnabled(app, sessX), true);
    assert.equal(isHostMiSessionEnabled(app, sessY), false);
    assert.equal(isHostHaEnabled(app), false);
    assert.equal(getHaScopeLifecyclePhase(haUrl, localStorage), "disabled");
    assert.equal(acquireHaTransportLease(haUrl, { storage: localStorage, token: "tok" }), null);

    const reResolved = resolveMiAccountSelectionState({ storage: localStorage, accounts: [acctX, acctY], haBaseURL: haUrl, haToken: "tok", dualSourceEnabled: true, hasExistingPreferences: true });
    assert.equal(reResolved.mode, "explicit");
    assert.deepEqual(filterEnabledMiAccounts([acctX, acctY], reResolved).map((a) => a.id), [acctX.id]);
    assert.equal(isHaScopeEnabledInState(haScope, reResolved), false);
    const ctxAfterX = { state: reResolved, accounts: [acctX, acctY], devices: [], scenes: [], haBaseURL: haUrl, haToken: "tok", connectionMode: "xiaomiCloud", dualSourceEnabled: true };
    assert.equal(evaluateDeviceEntityWriteGate({ targetKind: "device", targetIdOrEntityId: `${acctX.id}/did-1`, resolvedActiveDeviceId: null, context: ctxAfterX }), null);
    assert.notEqual(evaluateDeviceEntityWriteGate({ targetKind: "device", targetIdOrEntityId: `${acctY.id}/did-2`, resolvedActiveDeviceId: null, context: ctxAfterX }), null);
    assert.notEqual(evaluateDeviceEntityWriteGate({ targetKind: "device", targetIdOrEntityId: "light.hall", resolvedActiveDeviceId: null, context: ctxAfterX }), null);

    localStorage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, "{corrupt-ha");
    app.identityMigrationDiagnostic = "corrupt_capability_selection_storage";
    haSetCalls.length = 0;
    assert.equal((await setHaConnectionEnabledOnHost(app, true)).status, "applied");
    assert.equal(localStorage.getItem(`${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable.1`), "{corrupt-ha");
    assert.equal(app.identityMigrationDiagnostic, null);
    assert.equal(getHaScopeLifecyclePhase(haUrl, localStorage), "enabled");
    assert.equal(getHostHaLifecyclePhase(app), "enabled");
    assert.equal(isHostHaEnabled(app), true);
    assert.ok(haSetCalls.some((c) => c["baseUrl"] === haUrl));
    const lease = acquireHaTransportLease(haUrl, { storage: localStorage, token: "tok" });
    assert.ok(lease);
    lease?.release();
    assert.equal(isHostMiSessionEnabled(app, sessX), false);
    assert.equal(isHostMiSessionEnabled(app, sessY), false);
    app.dispose();
  });

  it("refuses corrupt disabledConnections recovery when credentials, settings, or account index are incomplete, supports 1.4.x legacy recovery and write-failure safety (#620)", async () => {
    const haUrl = "http://192.168.1.9:8123";
    const sessX = { userId: "10086", cUserId: "c1", passToken: "p1", serviceToken: "s1", ssecurity: "k1", region: "cn" };
    const sessY = { userId: "20086", cUserId: "c2", passToken: "p2", serviceToken: "s2", ssecurity: "k2", region: "cn" };
    const acctX = makeMiAccount(sessX), acctY = makeMiAccount(sessY);
    const indexJson = JSON.stringify([acctX, acctY].map(({ id, slotId, region, maskedUserId }) => ({ id, slotId, region, maskedUserId })));
    const vaultMap = new Map([
      ["mi_session", serializeMiSession(sessX)],
      [`mi_session_${acctX.slotId}`, serializeMiSession(sessX)],
      [`mi_session_${acctY.slotId}`, serializeMiSession(sessY)],
      ["ha_token", "tok"],
    ]);
    let failGetKeys = new Set<string>();
    let listSlotsResult: string[] | null = [acctX.slotId, acctY.slotId];
    let gen = 0;
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      configurable: true,
      value: {
        invoke: async (cmd: string, args: Record<string, unknown> = {}) => {
          if (cmd === "secure_store_get") {
            const name = String(args["name"] ?? "");
            if (failGetKeys.has(name)) throw new Error(`vault_read_failed:${name}`);
            return vaultMap.get(name) ?? null;
          }
          if (cmd === "secure_store_list_mi_account_slots") return listSlotsResult;
          if (cmd === "ha_set_connection") return ++gen;
          return null;
        },
      },
    });

    const mountApp = async () => {
      const app = new MenuMijiaWindowsApp(el("#app"));
      await app.initialCredentialsReady;
      return app;
    };

    // 1. Legacy 1.4.x capabilitySelection.v1 corrupt -> enabling X writes disabledConnections.v1, backs up raw, relaunch reads new key.
    localStorage.clear();
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "xiaomiCloud", haBaseURL: haUrl, dualSourceEnabled: true, hasCompletedOnboarding: true }));
    localStorage.setItem("menumijia.windows.miAccountsIndex.v1", indexJson);
    localStorage.setItem(CAPABILITY_SELECTION_STORAGE_KEY, "{broken-1.4x");
    const legacyApp = await mountApp();
    await getHostMiAccountsStore(legacyApp).load();
    assert.equal((await setMiAccountEnabledOnHost(legacyApp, acctX.id, true)).status, "applied");
    assert.equal(localStorage.getItem(`${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable`), "{broken-1.4x");
    assert.ok(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY));
    assert.equal(isHostMiSessionEnabled(legacyApp, sessX), true);
    assert.equal(isHostMiSessionEnabled(legacyApp, sessY), false);
    assert.equal(isHostHaEnabled(legacyApp), false);
    legacyApp.dispose();

    const relaunched = await mountApp();
    assert.equal(relaunched.identityMigrationDiagnostic, null);
    assert.equal(isHostMiSessionEnabled(relaunched, sessX), true);
    assert.equal(isHostMiSessionEnabled(relaunched, sessY), false);
    assert.equal(isHostHaEnabled(relaunched), false);
    relaunched.dispose();

    // 2. Credential vault read failure (load failed + diagnostic) refuses both Mi and HA recovery, raw untouched.
    localStorage.clear();
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "homeAssistant", haBaseURL: haUrl, dualSourceEnabled: true, hasCompletedOnboarding: true }));
    localStorage.setItem("menumijia.windows.miAccountsIndex.v1", indexJson);
    localStorage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, "{corrupt-vault");
    failGetKeys = new Set(["mi_session", "ha_token"]);
    const vaultFailApp = await mountApp();
    vaultFailApp.settings.haToken = "tok";
    assert.equal(vaultFailApp.credentialVault.didLastCredentialLoadFail(), true);
    assert.equal((await setHaConnectionEnabledOnHost(vaultFailApp, true)).status, "blocked");
    assert.equal((await setMiAccountEnabledOnHost(vaultFailApp, acctX.id, true)).status, "blocked");
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt-vault");
    assert.equal(localStorage.getItem(`${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable`), null);
    assert.match(vaultFailApp.replyBanner?.text ?? "", /凭据|credentials/i);
    vaultFailApp.dispose();

    // 3. Primary session read failure refuses recovery even when vault.load() previously succeeded.
    failGetKeys = new Set();
    localStorage.clear();
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "xiaomiCloud", haBaseURL: haUrl, dualSourceEnabled: true, hasCompletedOnboarding: true }));
    localStorage.setItem("menumijia.windows.miAccountsIndex.v1", indexJson);
    localStorage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, "{corrupt-primary");
    const primaryFailApp = await mountApp();
    failGetKeys = new Set(["mi_session"]);
    await getHostMiAccountsStore(primaryFailApp).load();
    assert.equal(primaryFailApp.credentialVault.didLastPrimaryMiSessionReadFail(), true);
    assert.equal((await setHaConnectionEnabledOnHost(primaryFailApp, true)).status, "blocked");
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt-primary");
    assert.equal(localStorage.getItem(`${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable`), null);
    primaryFailApp.dispose();

    // 4. Secondary slot read failure / partial read refuses recovery; once slot heals, single re-read recovers with all accounts disabled except chosen HA.
    failGetKeys = new Set();
    localStorage.clear();
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "xiaomiCloud", haBaseURL: haUrl, dualSourceEnabled: true, hasCompletedOnboarding: true }));
    localStorage.setItem("menumijia.windows.miAccountsIndex.v1", indexJson);
    localStorage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, "{corrupt-partial");
    const partialApp = await mountApp();
    failGetKeys = new Set([`mi_session_${acctY.slotId}`]);
    await getHostMiAccountsStore(partialApp).load();
    assert.equal(getHostMiAccountsStore(partialApp).getAccountsReadState(), "partial");
    assert.equal((await setHaConnectionEnabledOnHost(partialApp, true)).status, "blocked");
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt-partial");
    assert.equal(localStorage.getItem(`${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable`), null);

    // Slot heals -> re-reads once on partial and recovers safely keeping both X and Y disabled.
    failGetKeys = new Set();
    assert.equal((await setHaConnectionEnabledOnHost(partialApp, true)).status, "applied");
    assert.equal(localStorage.getItem(`${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable`), "{corrupt-partial");
    assert.equal(isHostHaEnabled(partialApp), true);
    assert.equal(isHostMiSessionEnabled(partialApp, sessX), false);
    assert.equal(isHostMiSessionEnabled(partialApp, sessY), false);
    partialApp.dispose();

    // 5. Corrupt account index refuses recovery and leaves corrupt index & corrupt disable key untouched.
    failGetKeys = new Set();
    listSlotsResult = [acctX.slotId, acctY.slotId];
    localStorage.clear();
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "xiaomiCloud", haBaseURL: haUrl, dualSourceEnabled: true, hasCompletedOnboarding: true }));
    localStorage.setItem("menumijia.windows.miAccountsIndex.v1", "{bad-index");
    localStorage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, "{corrupt-idx");
    const badIndexApp = await mountApp();
    assert.equal((await setMiAccountEnabledOnHost(badIndexApp, acctX.id, true)).status, "blocked");
    assert.equal((await setHaConnectionEnabledOnHost(badIndexApp, true)).status, "blocked");
    assert.equal(localStorage.getItem("menumijia.windows.miAccountsIndex.v1"), "{bad-index");
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt-idx");
    assert.equal(localStorage.getItem(`${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable`), null);

    // 6. Settings read error, other identity diagnostic, corrupt connectionRemoval, and write failure all refuse without corrupting raw.
    localStorage.setItem("menumijia.windows.miAccountsIndex.v1", indexJson);
    await getHostMiAccountsStore(badIndexApp).load();
    const origLoaded = badIndexApp.loadedSettings;
    badIndexApp.loadedSettings = { ...origLoaded, settingsReadError: "corrupt_settings_storage" };
    assert.equal((await setMiAccountEnabledOnHost(badIndexApp, acctX.id, true)).status, "blocked");
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt-idx");
    badIndexApp.loadedSettings = origLoaded;

    badIndexApp.identityMigrationDiagnostic = "partial_mi_accounts_vault";
    assert.equal((await setMiAccountEnabledOnHost(badIndexApp, acctX.id, true)).status, "blocked");
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt-idx");
    badIndexApp.identityMigrationDiagnostic = "corrupt_capability_selection_storage";

    localStorage.setItem("menumijia.windows.connectionRemoval.v1", "{bad-removal");
    assert.equal((await setMiAccountEnabledOnHost(badIndexApp, acctX.id, true)).status, "blocked");
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt-idx");
    // Valid outer removal envelope with a corrupt single entry is tolerated by default reader, but rejected by recovery.
    localStorage.setItem("menumijia.windows.connectionRemoval.v1", JSON.stringify({ schemaVersion: 1, ownerVersion: 1, removals: [{ kind: "mi", scope: "broken-no-prefix" }] }));
    assert.equal(readConnectionRemovalState().readError, false);
    assert.equal((await setMiAccountEnabledOnHost(badIndexApp, acctX.id, true)).status, "blocked");
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt-idx");
    localStorage.removeItem("menumijia.windows.connectionRemoval.v1");

    // Non-recovery mutations (disable, removal, retry, auto-migration) and write failure all leave raw untouched.
    assert.equal(writeMiAccountSelectionMutation({ storage: localStorage, mutate: (p) => ({ ...p, disabledAccountIds: [...p.disabledAccountIds, acctX.id] }) }), false);
    assert.equal(resolveMiAccountSelectionState({ storage: localStorage, accounts: [acctX, acctY], haBaseURL: haUrl, haToken: "tok", dualSourceEnabled: true, hasExistingPreferences: true }).persistIfMigrationReady(), false);
    await badIndexApp.retryIdentityMigration();
    assert.equal(badIndexApp.identityMigrationDiagnostic, "corrupt_capability_selection_storage");
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt-idx");

    const origSetItem = localStorage.setItem.bind(localStorage);
    for (const failKey of [`${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable`, DISABLED_CONNECTIONS_STORAGE_KEY]) {
      Object.defineProperty(localStorage, "setItem", {
        configurable: true,
        writable: true,
        value: (k: string, v: string) => {
          if (k === failKey) throw new Error("QuotaExceeded");
          origSetItem(k, v);
        },
      });
      try {
        assert.equal((await setMiAccountEnabledOnHost(badIndexApp, acctX.id, true)).status, "blocked");
        assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt-idx");
      } finally {
        Object.defineProperty(localStorage, "setItem", { configurable: true, writable: true, value: origSetItem });
        localStorage.removeItem(`${DISABLED_CONNECTIONS_STORAGE_KEY}.unreadable`);
      }
    }
    badIndexApp.dispose();

    // 7. Unindexed second account in vault is still discovered via forced enumeration during corrupt recovery; enumeration failure refuses.
    failGetKeys = new Set();
    listSlotsResult = [acctX.slotId, acctY.slotId];
    localStorage.clear();
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "xiaomiCloud", haBaseURL: haUrl, dualSourceEnabled: true, hasCompletedOnboarding: true }));
    localStorage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, "{corrupt-unindexed");
    const unindexedApp = await mountApp();
    // Do NOT seed miAccountsIndex.v1 or call store.load() beforehand; acctY exists only in vault.
    listSlotsResult = null;
    assert.equal((await setMiAccountEnabledOnHost(unindexedApp, acctX.id, true)).status, "blocked");
    assert.equal(localStorage.getItem(DISABLED_CONNECTIONS_STORAGE_KEY), "{corrupt-unindexed");
    listSlotsResult = [acctX.slotId, acctY.slotId];
    assert.equal((await setMiAccountEnabledOnHost(unindexedApp, acctX.id, true)).status, "applied");
    assert.equal(isHostMiSessionEnabled(unindexedApp, sessX), true);
    assert.equal(isHostMiSessionEnabled(unindexedApp, sessY), false);
    assert.equal(isHostHaEnabled(unindexedApp), false);
    unindexedApp.dispose();

    // 8. Normal (non-corrupt) disable/enable path stays unaffected even with credential_vault_read_failed or partial accounts.
    localStorage.clear();
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "xiaomiCloud", haBaseURL: haUrl, dualSourceEnabled: true, hasCompletedOnboarding: true }));
    localStorage.setItem("menumijia.windows.miAccountsIndex.v1", indexJson);
    localStorage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, JSON.stringify({ schemaVersion: 1, migrationComplete: true, disabledMiAccountIds: [acctX.id] }));
    const normalApp = await mountApp();
    failGetKeys = new Set([`mi_session_${acctY.slotId}`]);
    await getHostMiAccountsStore(normalApp).load();
    normalApp.identityMigrationDiagnostic = "credential_vault_read_failed";
    assert.equal((await setMiAccountEnabledOnHost(normalApp, acctX.id, true)).status, "applied");
    assert.equal(isHostMiSessionEnabled(normalApp, sessX), true);
    normalApp.dispose();
  });

  it("keeps healthy accounts and HA usable on partial_mi_accounts_vault and credential_vault_read_failed without sealing migration", async () => {
    const haUrl = "http://192.168.1.9:8123", haScope = `ha:${haUrl}`;
    const sessA = { userId: "10086", cUserId: "c1", passToken: "p1", serviceToken: "s1", ssecurity: "k1", region: "cn" };
    const sessB = { userId: "20086", cUserId: "c2", passToken: "p2", serviceToken: "s2", ssecurity: "k2", region: "cn" };
    const acctA = makeMiAccount(sessA), acctB = makeMiAccount(sessB);
    const mkLight = (id: string, name: string, extra: Record<string, unknown>) => ({
      id, name, roomId: "r1", roomName: "客厅", model: "m", isOnline: true, ...extra,
      kind: { kind: "light" as const, entityId: id, isOn: true, brightnessPercent: 80, colorTempKelvin: 4000, minKelvin: 2700, maxKelvin: 6500, currentEffect: null, availableEffects: [] },
    });
    const devs = [mkLight(`${acctA.id}/did-1`, "灯A", { accountId: acctA.id }), mkLight(`${acctB.id}/did-2`, "灯B", { accountId: acctB.id }), mkLight("light.hall", "玄关灯", { sourceBackend: "homeAssistant" })];

    for (const reason of ["partial_mi_accounts_vault", "credential_vault_read_failed"] as const) {
      localStorage.clear();
      const state = resolveMiAccountSelectionState({ storage: localStorage, accounts: [acctA, acctB], haBaseURL: haUrl, haToken: "tok", dualSourceEnabled: true, hasExistingPreferences: true, identityReadFailure: reason });
      assert.equal(state.mode, "uncertainFallback");
      assert.equal(state.connectionStorageBlocked, false);
      assert.equal(state.persistIfMigrationReady(), false);
      assert.deepEqual(filterEnabledMiAccounts([acctA, acctB], state).map((a) => a.id), [acctA.id, acctB.id]);
      assert.equal(isMiSessionEnabledInState(sessA, state) && isMiSessionEnabledInState(sessB, state) && isHaScopeEnabledInState(haScope, state), true);
      const ctx = { state, accounts: [acctA, acctB], devices: devs, scenes: [], haBaseURL: haUrl, haToken: "tok", connectionMode: "xiaomiCloud", dualSourceEnabled: true };
      for (const d of devs) assert.equal(evaluateDeviceEntityWriteGate({ targetKind: "device", targetIdOrEntityId: d.id, resolvedActiveDeviceId: d.id, context: ctx }), null);
      assert.equal(evaluateIntentsWriteGate({ intents: [{ targetId: devs[1]!.id, operation: { kind: "power", isOn: false } }], context: ctx }), null);
      assert.equal(evaluateQuickActionSourceWriteGate({ actionId: "lightsOff", scopeDevices: devs, context: ctx }), null);
      assert.equal(planWritableAllOff(devs, {}, ctx).targets.length, 3);
      assert.equal(evaluateDisabledDeviceUrlGate("light.hall", { connectionMode: "homeAssistant", haBaseURL: haUrl, haToken: "tok" }, localStorage), null);

      localStorage.setItem(DISABLED_CONNECTIONS_STORAGE_KEY, JSON.stringify({ schemaVersion: 1, migrationComplete: true, disabledMiAccountIds: [acctA.id] }));
      const withOneDisabled = resolveMiAccountSelectionState({ storage: localStorage, accounts: [acctA, acctB], haBaseURL: haUrl, haToken: "tok", dualSourceEnabled: true, hasExistingPreferences: true, identityReadFailure: reason });
      assert.equal(withOneDisabled.mode, "uncertainFallback");
      assert.deepEqual(filterEnabledMiAccounts([acctA, acctB], withOneDisabled).map((a) => a.id), [acctB.id]);
      assert.equal(isHaScopeEnabledInState(haScope, withOneDisabled), true);
    }

    localStorage.clear();
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "xiaomiCloud", haBaseURL: haUrl, haToken: "tok", dualSourceEnabled: true, hasCompletedOnboarding: true }));
    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    app.identityMigrationDiagnostic = "credential_vault_read_failed";
    assert.equal(isHostHaEnabled(app) && isHostMiSessionEnabled(app, sessA) && isHostMiSessionEnabled(app, sessB), true);
    app.dispose();
  });

  it("renders 3 platform cards on fresh install with zero automatic LAN or network requests", async () => {
    const tauriCalls: Array<{ name: string; args: Record<string, unknown> }> = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (name: string, args: Record<string, unknown> = {}) => {
          tauriCalls.push({ name, args });
          return null;
        },
      },
      configurable: true,
    });

    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    await setImmediate();

    assert.equal(app.activeSheet, "onboarding");
    assert.ok(document.querySelector('[data-onboarding-card="xiaomiCloud"]'));
    assert.ok(document.querySelector('[data-onboarding-card="homeAssistant"]'));
    assert.ok(document.querySelector('[data-onboarding-card="demo"]'));

    const forbidden = new Set(["native_http", "ha_verify_onboarding", "ha_snapshot", "set_service_endpoints", "discover_home_assistant"]);
    assert.deepEqual(
      tauriCalls.filter((c) => forbidden.has(c.name)),
      [],
      "fresh install must not make automatic LAN, HA, or HTTP requests before user action",
    );

    // Selecting Mi card reveals the non-official risk note and expandable region selector without network calls.
    await click('[data-onboarding-card="xiaomiCloud"]');
    assert.ok(document.querySelector("[data-onboarding-mi-warning]"), "Mi card shows non-official risk note");
    assert.ok(document.querySelector("[data-onboarding-mi-region-details]"), "Mi card keeps region selector expandable");

    // Selecting HA card renders the on-demand discovery button without triggering any automatic LAN scan.
    await click('[data-onboarding-card="homeAssistant"]');
    assert.ok(document.querySelector("#btn-onboarding-discover-ha"));
    assert.match(el("#btn-onboarding-discover-ha").textContent ?? "", /在局域网中查找/);
    assert.ok(document.querySelector("#onboarding-ha-url"));
    assert.deepEqual(
      tauriCalls.filter((c) => forbidden.has(c.name)),
      [],
      "selecting HA card must not trigger any LAN or HTTP requests",
    );
  });

  it("preserves HA draft on verification error and enables dual-source via setHostDualSourceEnabled when adding Mi as second platform", async () => {
    let failNext = true;
    const savedTokens: string[] = [];
    const haFixture = JSON.parse(readFileSync(resolve(process.cwd(), "..", "Tests/Fixtures/ha_snapshot.json"), "utf8")) as unknown;
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (name: string, args: Record<string, unknown>) => {
          if (name === "secure_store_set" && args.name === "ha_token") savedTokens.push(String(args.value));
          if (name === "ha_verify_onboarding" || name === "ha_snapshot") {
            if (failNext) throw new Error("401 Unauthorized");
            return haFixture;
          }
          return null;
        },
      },
      configurable: true,
    });

    const app = new MenuMijiaWindowsApp(el("#app"));
    // Simulate a user who previously turned off dual-source in the same session.
    setHostDualSourceEnabled(app, false, { persist: true });
    await setImmediate();

    await click('[data-onboarding-card="homeAssistant"]');
    assert.equal(el("[data-onboarding-ha-http-warning]").hidden, true);
    typeInput("#onboarding-ha-url", "http://203.0.113.5:8123");
    assert.equal(el("[data-onboarding-ha-http-warning]").hidden, false, "remote plaintext HTTP shows warning live");
    typeInput("#onboarding-ha-url", "http://192.168.1.50:8123");
    assert.equal(el("[data-onboarding-ha-http-warning]").hidden, true, "private LAN HTTP stays quiet");
    typeInput("#onboarding-ha-token", "bad-token-123");

    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    assert.match(el("[data-onboarding-ha-error]").textContent ?? "", /专属连接钥匙无效或已过期.*设备还未同步/);
    assert.equal(el<HTMLInputElement>("#onboarding-ha-url").value, "http://192.168.1.50:8123", "draft URL kept on error");
    assert.equal(el<HTMLInputElement>("#onboarding-ha-token").value, "bad-token-123", "draft token kept on error");
    assert.equal(app.settings.haToken, "");
    assert.equal(loadSettings().settings.haBaseURL, "");
    assert.deepEqual(savedTokens, []);
    assert.equal(loadSettings().settings.hasCompletedOnboarding, false);

    failNext = false;
    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    assert.ok(document.querySelector("[data-onboarding-ha-verified]"));

    assert.equal(loadSettings().settings.haBaseURL, "http://192.168.1.50:8123");
    assert.deepEqual(savedTokens, ["bad-token-123"]);
    const addSecond = el("#btn-onboarding-add-second-platform");
    assert.equal(addSecond.dataset.secondPlatform, "xiaomiCloud");
    await click("#btn-onboarding-add-second-platform");
    assert.ok(document.querySelector("#btn-start-qr"), "navigates to Mi QR step for second platform");
    assert.equal(isDualSourceEnabled(app), false, "does not enable dual-source before connecting second platform");
    const originalInvoke = window.__TAURI_INTERNALS__!.invoke;
    let poll: ((value: unknown) => void) | undefined;
    window.__TAURI_INTERNALS__!.invoke = (async (command: string, args: Record<string, unknown>) => {
      if (command === "native_http") {
        const url = String(args.url);
        if (url.includes("/longPolling/loginUrl")) return qrTicketResponse();
        if (url.endsWith("/poll")) return new Promise<unknown>((resolve) => { poll = resolve; });
        if (url.endsWith("/sts")) return { status: 200, headers: { "set-cookie": "serviceToken=st; Path=/" }, body: "" };
      }
      return originalInvoke(command, args);
    }) as typeof originalInvoke;
    await click("#btn-start-qr");
    assert.ok(poll);
    assert.equal(app.settings.dualSourceEnabled, false, "dual-source waits for successful sign-in");
    assert.equal(localStorage.getItem(DUAL_SOURCE_ENABLED_STORAGE_KEY), null);

    poll(qrScanResponse());
    await setImmediate();
    assert.equal(localStorage.getItem(DUAL_SOURCE_ENABLED_STORAGE_KEY), "1");
    assert.equal(isDualSourceEnabled(app), true, "dual-source activates after the second sign-in");
  });

  it("counts down to QR expiry in place and shows the selected region when folded", async () => {
    let tick: (() => void) | undefined;
    const clearCalls: number[] = [];
    Object.defineProperty(window, "setInterval", {
      value: (callback: () => void, interval: number) => {
        if (interval === 250) tick = callback;
        return 42;
      },
      configurable: true,
    });
    Object.defineProperty(window, "clearInterval", {
      value: (timer: number) => { clearCalls.push(timer); },
      configurable: true,
    });
    const app = new MenuMijiaWindowsApp(el("#app"));
    await app.initialCredentialsReady;
    await click('[data-onboarding-mode="xiaomiCloud"]');
    assert.match(el("[data-onboarding-mi-region-details] summary").textContent ?? "", /地区：中国大陆/);

    const select = el<HTMLSelectElement>("[data-mi-region]");
    select.value = "de";
    select.dispatchEvent(new window.Event("change", { bubbles: true }));
    assert.match(el("[data-onboarding-mi-region-details] summary").textContent ?? "", /地区：欧洲/);

    const now = Date.now;
    const startedAt = now();
    Date.now = () => startedAt;
    try {
      app.isPollingQR = true;
      app.qrWaitDeadlineMs = startedAt + 60_000;
      app.render();
      const countdown = el("[data-onboarding-qr-countdown]");
      assert.match(countdown.textContent ?? "", /60 秒/);
      assert.ok(tick);
      Date.now = () => startedAt + 19_500;
      tick();
      assert.equal(el("[data-onboarding-qr-countdown]"), countdown);
      assert.match(countdown.textContent ?? "", /41 秒/);
      await click("#btn-onboarding-back");
      assert.equal(document.querySelector("[data-onboarding-qr-countdown]"), null);
      assert.ok(clearCalls.includes(42));
    } finally {
      Date.now = now;
    }
  });

  it("keeps the guide open after Xiaomi login, then reports first-sync counts and offers HA", async () => {
    let releaseHomes: ((value: unknown) => void) | undefined;
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (command: string, args: Record<string, unknown>) => {
          if (command !== "native_http") return null;
          const url = String(args.url);
          if (url.includes("/longPolling/loginUrl")) return qrTicketResponse();
          if (url.endsWith("/poll")) return qrScanResponse();
          if (url.endsWith("/sts")) return { status: 200, headers: { "set-cookie": "serviceToken=st; Path=/" }, body: "" };
          if (url.endsWith("/v2/homeroom/gethome_merged")) {
            return new Promise<unknown>((resolve) => { releaseHomes = resolve; });
          }
          const result = url.endsWith("/v2/home/device_list_page") ? { list: [] } : {};
          return { status: 200, headers: {}, body: JSON.stringify({ code: 0, result }) };
        },
      },
      configurable: true,
    });

    const app = new MenuMijiaWindowsApp(el("#app"));
    await app.initialCredentialsReady;
    await click('[data-onboarding-mode="xiaomiCloud"]');
    await click("#btn-start-qr");
    assert.equal(app.activeSheet, "onboarding");
    assert.match(el("[data-onboarding-mi-complete] h2").textContent ?? "", /已连接米家/);
    assert.equal(el("[data-onboarding-mi-counts]").textContent, "");
    assert.ok(document.querySelector("#btn-finish-onboarding"));
    assert.ok(releaseHomes);
    releaseHomes({
      status: 200, headers: {},
      body: JSON.stringify({ code: 0, result: { homelist: [{ id: "1", name: "测试家庭", roomlist: [] }] } }),
    });
    await setImmediate();
    await setImmediate();
    assert.match(el("[data-onboarding-mi-counts]").textContent ?? "", /找到 1 个家庭 · 0 台设备/);
    await click("#btn-onboarding-mi-add-ha");
    assert.equal(document.querySelector("[data-onboarding-mi-complete]"), null);
    assert.equal(document.activeElement, el("#onboarding-ha-url"));
    assert.equal(app.settings.miSession?.userId, "10086");
  });

  it("cancels a pending Xiaomi scan on every onboarding exit and ignores late confirmation", async () => {
    let poll: ((value: unknown) => void) | undefined;
    let serviceTokenRequests = 0;
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (command: string, args: Record<string, unknown>) => {
          if (command !== "native_http") return null;
          const url = String(args.url);
          if (url.includes("/longPolling/loginUrl")) return qrTicketResponse();
          if (url.endsWith("/poll")) return new Promise<unknown>((resolve) => { poll = resolve; });
          serviceTokenRequests++;
          return null;
        },
      },
      configurable: true,
    });

    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    const actions = {
      button: () => el("#btn-onboarding-cancel-qr").click(),
      back: () => el("#btn-onboarding-back").click(),
      skip: () => el("#btn-onboarding-skip").click(),
      close: () => el("#btn-close-onboarding").click(),
      region: () => {
        const select = el<HTMLSelectElement>("[data-mi-region]");
        select.value = "us";
        select.dispatchEvent(new window.Event("change", { bubbles: true }));
      },
      hide: () => window.dispatchEvent(new window.CustomEvent("menumijia:panel-dismiss", { detail: { seq: 1 } })),
      escape: () => window.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Escape" })),
    };
    for (const [label, dismiss] of Object.entries(actions)) {
      app.activeSheet = "onboarding";
      app.render();
      await click('[data-onboarding-mode="xiaomiCloud"]');
      poll = undefined;
      await click("#btn-start-qr");
      const completePoll = poll as ((value: unknown) => void) | undefined;
      assert.ok(completePoll, label);
      dismiss();
      assert.equal(app.isPollingQR, false, label);
      assert.equal(app.qrTicket, null, label);
      completePoll(qrScanResponse());
      await setImmediate();
      assert.equal(serviceTokenRequests, 0, label);
      assert.equal(app.settings.miSession, null, label);
    }
  });

  it("preserves the existing Mi connection when HA verification fails and enables dual-source after success", async () => {
    let failHa = true;
    const haFixture = JSON.parse(readFileSync(resolve(process.cwd(), "..", "Tests/Fixtures/ha_snapshot.json"), "utf8")) as {
      states?: unknown[];
    };
    const miDevices = [
      {
        id: "mi-d1",
        name: "客厅吸顶灯",
        roomId: "r1",
        roomName: "客厅",
        model: "yeelink.light.lamp1",
        isOnline: true,
        kind: {
          kind: "light" as const,
          entityId: "mi-d1",
          isOn: true,
          brightnessPercent: 80,
          colorTempKelvin: 4000,
          minKelvin: 2700,
          maxKelvin: 6500,
          currentEffect: null,
          availableEffects: [],
        },
      },
      {
        id: "mi-d2",
        name: "卧室台灯",
        roomId: "r2",
        roomName: "卧室",
        model: "yeelink.light.lamp2",
        isOnline: true,
        kind: {
          kind: "light" as const,
          entityId: "mi-d2",
          isOn: false,
          brightnessPercent: 50,
          colorTempKelvin: 3500,
          minKelvin: 2700,
          maxKelvin: 6500,
          currentEffect: null,
          availableEffects: [],
        },
      },
    ];
    localStorage.setItem(STORAGE_KEY, JSON.stringify({
      connectionMode: "xiaomiCloud",
      hasCompletedOnboarding: true,
      cachedXiaomiDevices: miDevices,
    }));
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (name: string) => {
          if (name === "ha_snapshot" || name === "ha_verify_onboarding") {
            if (failHa) throw new Error("401 Unauthorized");
            return haFixture;
          }
          return null;
        },
      },
      configurable: true,
    });

    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    app.settings.miSession = {
      userId: "10086",
      cUserId: "c10086",
      passToken: "pt-secret",
      serviceToken: "st-secret",
      ssecurity: "ss-secret",
      region: "cn",
    };
    app.devices = miDevices;
    // Simulate a user who previously disabled dual-source in the current session.
    setHostDualSourceEnabled(app, false, { persist: true });
    assert.equal(isDualSourceEnabled(app), false);

    // Open onboarding with Mi connected and add Home Assistant as the second platform.
    app.activeSheet = "onboarding";
    app.render();
    await click('[data-onboarding-card="xiaomiCloud"]');
    await click("#btn-onboarding-add-second-platform");
    assert.ok(document.querySelector("#onboarding-ha-url"));

    typeInput("#onboarding-ha-url", "http://192.168.1.50:8123");
    typeInput("#onboarding-ha-token", "invalid-ha-token");
    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    await setImmediate();

    assert.equal(document.querySelector("[data-onboarding-ha-verified]"), null, "bad token must not report HA connected");
    assert.match(el("[data-onboarding-ha-error]").textContent ?? "", /专属连接钥匙无效或已过期.*设备还未同步/);
    assert.equal(isDualSourceEnabled(app), false, "failed dual-source HA verify must keep dual-source disabled");
    assert.notEqual(localStorage.getItem(DUAL_SOURCE_ENABLED_STORAGE_KEY), "1");
    assert.equal(app.settings.haToken, "", "failed dual-source HA verify never stores the HA token");
    assert.equal(el<HTMLInputElement>("#onboarding-ha-url").value, "http://192.168.1.50:8123", "draft URL preserved");
    assert.equal(el<HTMLInputElement>("#onboarding-ha-token").value, "invalid-ha-token", "draft token preserved");

    // Retry with a valid token: the verified snapshot enables dual-source.
    failHa = false;
    typeInput("#onboarding-ha-token", "valid-ha-token");
    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    await setImmediate();

    const verifiedText = el("[data-onboarding-ha-verified]").textContent ?? "";
    const haCount = app.dualSourceCoordinator?.getLastHASnapshot()?.home.devices.length ?? 0;
    assert.ok(haCount > 0, "dual-source coordinator received a real HA snapshot");
    assert.ok(verifiedText.includes(String(haCount)), "verified badge reports actual HA device count");
    assert.equal(isDualSourceEnabled(app), true, "dual-source enabled after verified HA snapshot");
    assert.equal(app.dualSourceEnabledOverride, true, "prior false override cleared via setHostDualSourceEnabled");
    assert.equal(localStorage.getItem(DUAL_SOURCE_ENABLED_STORAGE_KEY), "1");
  });

  it("resets HA connecting state when a stale verification resolves after sourceEpoch advances", async () => {
    const resolvers: Array<(value: unknown) => void> = [];
    const haFixture = JSON.parse(readFileSync(resolve(process.cwd(), "..", "Tests/Fixtures/ha_snapshot.json"), "utf8")) as unknown;
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (name: string) => {
          if (name === "ha_verify_onboarding") {
            return await new Promise((resolve) => {
              resolvers.push(resolve);
            });
          }
          return null;
        },
      },
      configurable: true,
    });

    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();

    await click('[data-onboarding-card="homeAssistant"]');
    typeInput("#onboarding-ha-url", "http://192.168.1.50:8123");
    typeInput("#onboarding-ha-token", "valid-token");
    await click("#btn-onboarding-connect-ha");
    assert.equal(el<HTMLButtonElement>("#btn-onboarding-connect-ha").disabled, true);

    // Advance sourceEpoch so capturedToken.isCurrent() returns false when the promise settles.
    app.sourceEpoch.advance("source");
    assert.equal(resolvers.length, 1, "ha_snapshot request started");
    resolvers[0]!(haFixture);
    await setImmediate();
    await setImmediate();

    assert.equal(
      el<HTMLButtonElement>("#btn-onboarding-connect-ha").disabled,
      false,
      "button must not remain permanently disabled after stale verification settles",
    );
  });

  it("restores the previously working HA address and token when a mistyped reconnect fails", async () => {
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (name: string) => {
          if (name === "ha_verify_onboarding") throw new Error("401 Unauthorized");
          return null;
        },
      },
      configurable: true,
    });
    localStorage.setItem(STORAGE_KEY, JSON.stringify({
      connectionMode: "homeAssistant",
      hasCompletedOnboarding: true,
      haBaseURL: "http://192.168.1.50:8123",
    }));

    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    app.settings.haToken = "live-ha-token";

    app.activeSheet = "onboarding";
    app.render();
    await click('[data-onboarding-card="homeAssistant"]');
    assert.equal(el<HTMLInputElement>("#onboarding-ha-token").value, "live-ha-token", "reconnect step pre-fills the working token");

    typeInput("#onboarding-ha-url", "http://192.168.1.77:8123");
    typeInput("#onboarding-ha-token", "mistyped-token");
    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    await setImmediate();

    assert.match(el("[data-onboarding-ha-error]").textContent ?? "", /专属连接钥匙无效或已过期.*设备还未同步/);
    assert.equal(app.settings.haBaseURL, "http://192.168.1.50:8123", "failed attempt restores the working HA address");
    assert.equal(app.settings.haToken, "live-ha-token", "failed attempt restores the working HA token");
    assert.equal(app.settings.connectionMode, "homeAssistant");
    const stored = JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "{}") as { haBaseURL?: string };
    assert.equal(stored.haBaseURL, "http://192.168.1.50:8123", "unverified address is not left on disk");
    assert.equal(el<HTMLInputElement>("#onboarding-ha-url").value, "http://192.168.1.77:8123", "draft URL kept for retry");
    assert.equal(el<HTMLInputElement>("#onboarding-ha-token").value, "mistyped-token", "draft token kept for retry");
  });

  it("does not persist an unverified HA token or dual-source when the guide closes mid-verification", async () => {
    const haFixture = JSON.parse(readFileSync(resolve(process.cwd(), "..", "Tests/Fixtures/ha_snapshot.json"), "utf8")) as unknown;
    const pending: Array<(value: unknown) => void> = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (name: string) => {
          if (name === "ha_verify_onboarding") {
            return await new Promise((resolve) => {
              pending.push(resolve);
            });
          }
          return null;
        },
      },
      configurable: true,
    });
    const miDevices = [
      {
        id: "mi-d1",
        name: "客厅吸顶灯",
        roomId: "r1",
        roomName: "客厅",
        model: "yeelink.light.lamp1",
        isOnline: true,
        kind: {
          kind: "light" as const,
          entityId: "mi-d1",
          isOn: true,
          brightnessPercent: 80,
          colorTempKelvin: 4000,
          minKelvin: 2700,
          maxKelvin: 6500,
          currentEffect: null,
          availableEffects: [],
        },
      },
    ];
    localStorage.setItem(STORAGE_KEY, JSON.stringify({
      connectionMode: "xiaomiCloud",
      hasCompletedOnboarding: true,
      cachedXiaomiDevices: miDevices,
    }));

    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    app.settings.miSession = {
      userId: "10086",
      cUserId: "c10086",
      passToken: "pt-secret",
      serviceToken: "st-secret",
      ssecurity: "ss-secret",
      region: "cn",
    };
    app.devices = miDevices;
    setHostDualSourceEnabled(app, false, { persist: true });

    app.activeSheet = "onboarding";
    app.render();
    await click('[data-onboarding-card="xiaomiCloud"]');
    await click("#btn-onboarding-add-second-platform");
    typeInput("#onboarding-ha-url", "http://192.168.1.50:8123");
    typeInput("#onboarding-ha-token", "unverified-token");
    await click("#btn-onboarding-connect-ha");
    assert.equal(pending.length, 1, "verification request is in flight");
    assert.equal(el<HTMLButtonElement>("#btn-onboarding-connect-ha").disabled, true);

    await click("#btn-onboarding-skip");
    await setImmediate();

    assert.equal(app.activeSheet, "none", "skip closes the guide while verification is pending");
    assert.equal(app.settings.haToken, "", "unverified token is rolled back in memory");
    assert.equal(app.settings.haBaseURL, "", "unverified address is rolled back in memory");
    assert.notEqual(app.settings.dualSourceEnabled, true, "dual-source is not left enabled in memory");
    assert.notEqual(localStorage.getItem(DUAL_SOURCE_ENABLED_STORAGE_KEY), "1", "dual-source flag is not left on disk");
    const storedAfterClose = JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "{}") as {
      haBaseURL?: string;
      dualSourceEnabled?: boolean;
    };
    assert.equal(storedAfterClose.haBaseURL ?? "", "", "unverified address is not left on disk");
    assert.notEqual(storedAfterClose.dualSourceEnabled, true, "unverified dual-source flag is not left on disk");

    // A verification that resolves after the guide closed must not resurrect the unverified state.
    pending[0]!(haFixture);
    await setImmediate();
    await setImmediate();
    assert.equal(app.settings.haToken, "", "late verification resolution does not persist the unverified token");
    assert.notEqual(app.settings.dualSourceEnabled, true);
    assert.notEqual(localStorage.getItem(DUAL_SOURCE_ENABLED_STORAGE_KEY), "1");
  });

  it("supports skip without forcing demo and restores prior mode when leaving demo home", async () => {
    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();

    await click("#btn-skip-onboarding");
    assert.equal(app.activeSheet, "none");
    assert.notEqual(app.settings.connectionMode, "demo");
    assert.match(el(".cc-footer-label").textContent ?? "", /还没连接家居平台/);

    app.openSettingsSheet("general");
    assert.match(el("#btn-reopen-onboarding").textContent ?? "", /继续初始设置/);

    await click("#btn-reopen-onboarding");
    await click('[data-onboarding-card="demo"]');
    await click("#btn-finish-onboarding");
    assert.equal(app.settings.connectionMode, "demo");

    // Opening the guide from demo keeps the sample home available until a connection succeeds.
    await click('[data-connection-action="leaveDemo"]');
    assert.equal(app.activeSheet, "onboarding");
    assert.equal(app.settings.connectionMode, "demo");

    // When a real platform existed before demo, leaving demo restores it directly.
    app.settings.connectionMode = "homeAssistant";
    app.settings.haBaseURL = "http://homeassistant.local:8123";
    app.settings.haToken = "live-ha-token";
    app.settings.hasCompletedOnboarding = true;
    app.activeSheet = "onboarding";
    app.render();
    await click('[data-onboarding-card="demo"]');
    await click("#btn-finish-onboarding");
    assert.equal(app.settings.connectionMode, "demo");
    assert.equal(app.settings.preDemoConnectionMode, "homeAssistant");

    await click('[data-connection-action="leaveDemo"]');
    assert.equal(app.settings.connectionMode, "homeAssistant");
    assert.equal(app.activeSheet, "none");
  });

  it("silently migrates legacy Mi, HA, dual-source, demo, cached, and local-data installs without popping onboarding", async () => {
    const scenarios: Array<{ label: string; setup: () => void }> = [
      {
        label: "legacy Mi-only with cached devices (offline)",
        setup: () => localStorage.setItem(STORAGE_KEY, JSON.stringify({
          connectionMode: "xiaomiCloud",
          cachedXiaomiDevices: [{
            id: "d1", name: "客厅灯", roomId: "r1", roomName: "客厅", model: "yeelink.light.lamp1", isOnline: true,
            kind: { kind: "generic", readouts: [], summary: "在线" },
          }],
        })),
      },
      {
        label: "legacy HA-only without explicit hasCompletedOnboarding",
        setup: () => localStorage.setItem(STORAGE_KEY, JSON.stringify({
          haBaseURL: "http://192.168.1.9:8123",
          haToken: "legacy-ha-token",
        })),
      },
      {
        label: "legacy dual-source",
        setup: () => localStorage.setItem(STORAGE_KEY, JSON.stringify({
          connectionMode: "xiaomiCloud",
          dualSourceEnabled: true,
          haBaseURL: "http://192.168.1.9:8123",
        })),
      },
      {
        label: "legacy demo user without explicit hasCompletedOnboarding",
        setup: () => localStorage.setItem(STORAGE_KEY, JSON.stringify({
          connectionMode: "demo",
        })),
      },
      {
        label: "legacy auxiliary local data (mi capability storage only)",
        setup: () => localStorage.setItem(MI_ACCOUNT_CAPABILITY_STORAGE_KEY, JSON.stringify({
          schemaVersion: 1,
          migrationComplete: true,
          disabledMiAccountIds: [],
        })),
      },
    ];

    for (const scenario of scenarios) {
      localStorage.clear();
      scenario.setup();
      const app = new MenuMijiaWindowsApp(el("#app"));
      await setImmediate();
      assert.equal(app.activeSheet, "none", `${scenario.label}: must not pop onboarding`);
      assert.equal(app.settings.hasCompletedOnboarding, true, `${scenario.label}: marks onboarding complete`);
      const state = resolveHostMiSelectionState(app);
      assert.ok(state.mode === "legacyPreserved" || state.mode === "explicit", `${scenario.label}: migrated cleanly`);
      assert.equal(readStoredMigrationComplete(), true, `${scenario.label}: seals migrationComplete`);
    }
  });

  it("holds the guide as a loading state until credential hydration settles, then skips it for a returning user (P2-6)", async () => {
    // Empty localStorage copy with a Mi session only in the Windows Credential Manager: exactly the
    // returning-user shape the synchronous verdict cannot see.
    const startupCalls: string[] = [];
    const pendingVault = {
      resolve: null as ((value: string | null) => void) | null,
    };
    const miSessionPayload = serializeMiSession({
      userId: "10086",
      cUserId: "c10086",
      passToken: "pt-secret",
      serviceToken: "st-secret",
      ssecurity: "ss-secret",
      region: "cn",
    });
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (name: string, args: Record<string, unknown> = {}) => {
          if (name === "present_startup_onboarding") startupCalls.push(name);
          if (name === "secure_store_get" && args.name === "mi_session") {
            return new Promise<string | null>((resolve) => {
              pendingVault.resolve = resolve;
            });
          }
          return null;
        },
      },
      configurable: true,
    });

    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();

    // Before hydration settles the sheet exists but shows only the loading state: no platform cards,
    // so the user never sees the guide appear and disappear.
    assert.equal(app.activeSheet, "onboarding");
    assert.equal(app.onboardingAwaitingCredentials, true);
    assert.deepEqual(startupCalls, []);
    assert.ok(document.querySelector("[data-onboarding-loading]"), "loading state is mounted");
    assert.equal(document.querySelector('[data-onboarding-card="homeAssistant"]'), null, "no platform cards yet");
    assert.equal(document.querySelector("#btn-skip-onboarding"), null, "no footer actions yet");
    assert.match(
      document.querySelector("[data-onboarding-announcer]")?.textContent ?? "",
      /正在读取已保存的连接/,
      "the loading state is spoken through the persistent live region",
    );

    app.render();
    pendingVault.resolve?.(miSessionPayload);
    await setImmediate();
    await setImmediate();
    await new Promise<void>((resolve) => window.setTimeout(resolve, 0));

    assert.equal(app.onboardingAwaitingCredentials, false);
    assert.deepEqual(startupCalls, []);
    assert.equal(app.activeSheet, "none", "a vault-backed Mi session must not re-show onboarding");
    assert.equal(app.settings.miSession?.userId, "10086");
    assert.equal(document.querySelector("[data-onboarding-loading]"), null);
    assert.equal(
      el("[data-onboarding-announcer]").textContent,
      "",
      "the queued loading announcement must stay cleared after the guide closes",
    );
  });

  it("requests first-launch presentation after empty vault hydration and shows the registered shortcut", async () => {
    const calls: string[] = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (command: string) => {
          calls.push(command);
          return command === "set_global_shortcut" ? "Ctrl+Shift+M" : null;
        },
      },
      configurable: true,
    });

    const app = new MenuMijiaWindowsApp(el("#app"));
    await app.initialCredentialsReady;
    await setImmediate();
    assert.equal(app.onboardingAwaitingCredentials, false);
    assert.equal(app.activeSheet, "onboarding");
    assert.ok(document.querySelector('[data-onboarding-card="homeAssistant"]'));
    assert.ok(document.querySelector("#btn-finish-onboarding"));
    const tray = el("[data-onboarding-tray-hint]").textContent ?? "";
    assert.match(tray, /系统托盘.*\^/);
    assert.match(tray, /Ctrl\+Shift\+M/);
    assert.doesNotMatch(tray, /Alt\+M/);
    assert.equal(calls.filter((command) => command === "present_startup_onboarding").length, 1);
  });

  it("offers to change an occupied shortcut at its Settings control", async () => {
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (command: string) => {
          if (command === "set_global_shortcut") throw new Error("already registered");
          return null;
        },
      },
      configurable: true,
    });
    const app = new MenuMijiaWindowsApp(el("#app"));
    await app.initialCredentialsReady;
    await setImmediate();
    assert.match(el("[data-onboarding-tray-hint]").textContent ?? "", /快捷键被占用/);
    assert.doesNotMatch(el("[data-onboarding-tray-hint]").textContent ?? "", /Alt\+M/);
    await click("#btn-onboarding-change-hotkey");
    assert.equal(app.activeSheet, "settings");
    assert.equal(app.settingsTab, "general");
    assert.ok(el('[data-settings-anchor="globalHotkey"]').contains(el("#btn-record-hotkey")));
  });

  it("keeps keyboard focus on the chosen platform radio and answers arrow keys (P2-8/P2-9)", async () => {
    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    await setImmediate();
    assert.equal(app.activeSheet, "onboarding");

    const cards = () => Array.from(document.querySelectorAll<HTMLElement>("[data-onboarding-mode]"));
    const miCard = el('[data-onboarding-mode="xiaomiCloud"]');
    assert.equal(miCard.getAttribute("role"), "radio");
    assert.equal(miCard.getAttribute("aria-checked"), "false");
    assert.equal(miCard.hasAttribute("aria-pressed"), false, "radiogroup children must not use aria-pressed");

    // A radio click rebuilds the whole sheet; focus must come back to the same radio.
    miCard.click();
    await setImmediate();
    assert.equal(document.activeElement, document.querySelector('[data-onboarding-mode="xiaomiCloud"]'), "focus returns to the pressed radio");
    assert.equal(el('[data-onboarding-mode="xiaomiCloud"]').getAttribute("aria-checked"), "true");
    assert.equal(cards().filter((card) => card.getAttribute("tabindex") === "0").length, 1, "roving tabindex keeps one stop");

    // Arrow keys move selection inside the group instead of scrolling the sheet. The sheet is rebuilt
    // on every change, so each key goes to the freshly mounted group.
    const pressKey = async (key: string) => {
      el("[data-onboarding-mode-group]").dispatchEvent(
        new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true }),
      );
      await setImmediate();
    };
    await pressKey("ArrowDown");
    assert.equal(el('[data-onboarding-mode="homeAssistant"]').getAttribute("aria-checked"), "true");
    assert.equal(document.activeElement, document.querySelector('[data-onboarding-mode="homeAssistant"]'));

    await pressKey("End");
    assert.equal(el('[data-onboarding-mode="demo"]').getAttribute("aria-checked"), "true", "End jumps to the last radio");
    await pressKey("ArrowRight");
    assert.equal(el('[data-onboarding-mode="xiaomiCloud"]').getAttribute("aria-checked"), "true", "arrows wrap around the group");
  });

  it("announces async guide status through one persistent live region (P2-9)", async () => {
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: { invoke: async () => null },
      configurable: true,
    });
    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    assert.equal(app.activeSheet, "onboarding");
    await setImmediate();

    // The announcer lives outside the sheet, so a rebuild cannot replace it before it speaks.
    const announcer = () => document.querySelector("[data-onboarding-announcer]");
    const first = announcer();
    assert.ok(first, "announcer is mounted");
    assert.equal(first.getAttribute("role"), "status");
    assert.equal(first.getAttribute("aria-live"), "polite");
    assert.equal(first.getAttribute("aria-atomic"), "true");
    assert.equal(first.closest(".cc-sheet"), null, "announcer must survive the sheet rebuild");

    await click('[data-onboarding-mode="xiaomiCloud"]');
    assert.equal(announcer(), first, "the same node survives a platform switch");
    assert.equal(document.querySelector(".cc-qr-frame img"), null, "no QR image before a ticket");
    // The QR status line is now plain text; the announcer carries the spoken copy.
    assert.equal(el(".cc-qr-status").hasAttribute("aria-live"), false);

    await click('[data-onboarding-mode="homeAssistant"]');
    typeInput("#onboarding-ha-url", "http://192.168.1.50:8123");
    typeInput("#onboarding-ha-token", "ha-token");
    const refreshGate = { release: null as (() => void) | null };
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (name: string) => {
          if (name === "ha_verify_onboarding") {
            await new Promise<void>((resolve) => { refreshGate.release = resolve; });
          }
          return { areas: [], devices: [], entities: [], states: [] };
        },
      },
      configurable: true,
    });
    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    assert.match(announcer()?.textContent ?? "", /正在连接并验证 Home Assistant/, "pending state is announced");
    refreshGate.release?.();
    await setImmediate();
    await setImmediate();
    assert.ok(document.querySelector("[data-onboarding-ha-verified]"), "success line is still rendered");
    assert.match(announcer()?.textContent ?? "", /已连接 Home Assistant · 0 台设备/, "success is announced by the persistent node");
    assert.equal(announcer(), first, "announcements never replace the live region");
  });

  it("names a failed TLS/WebSocket handshake without guessing the cause or suggesting plaintext (P2-13)", async () => {
    let nextError = "Home Assistant read timed out";
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (name: string) => {
          if (name === "ha_verify_onboarding") throw new Error(nextError);
          return null;
        },
      },
      configurable: true,
    });
    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    await setImmediate();
    assert.equal(app.activeSheet, "onboarding");

    await click('[data-onboarding-mode="homeAssistant"]');
    typeInput("#onboarding-ha-url", "http://192.168.1.50:8123");
    typeInput("#onboarding-ha-token", "ha-token");
    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    await setImmediate();
    assert.match(el("[data-onboarding-ha-error]").textContent ?? "", /连接超时/, "a timeout is named as such");

    // `client_tls` folds the TLS upgrade and the WebSocket HTTP Upgrade into one string, so the copy
    // must cover both without claiming a certificate failure, and must never suggest plaintext.
    nextError = "Home Assistant handshake failed";
    typeInput("#onboarding-ha-url", "https://homeassistant.example.com");
    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    await setImmediate();
    const handshakeError = el("[data-onboarding-ha-error]").textContent ?? "";
    assert.match(handshakeError, /安全连接或 WebSocket 握手未能完成/, "both possible causes are named");
    assert.match(handshakeError, /WebSocket Upgrade/, "reverse-proxy guidance is given");
    assert.match(handshakeError, /证书/, "certificate check is offered");
    assert.match(handshakeError, /系统时间/, "clock check is offered");
    assert.doesNotMatch(handshakeError, /http 局域网|改用 http/, "never advises falling back to plaintext");

    // The same string over plain http is also possible (a proxy answering 404/5xx), so the copy is
    // independent of the scheme and does not imply TLS was even attempted.
    typeInput("#onboarding-ha-url", "http://192.168.1.50:8123");
    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    await setImmediate();
    assert.match(el("[data-onboarding-ha-error]").textContent ?? "", /安全连接或 WebSocket 握手未能完成/);

    nextError = "Home Assistant address lookup failed";
    typeInput("#onboarding-ha-url", "http://missing.invalid:8123");
    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    await setImmediate();
    assert.match(el("[data-onboarding-ha-error]").textContent ?? "", /找不到这个地址对应的主机/, "a DNS failure is named as such");

    // Anything else keeps the original generic copy rather than inventing a cause.
    nextError = "Home Assistant connection failed";
    typeInput("#onboarding-ha-url", "http://192.168.1.50:8123");
    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    await setImmediate();
    assert.match(el("[data-onboarding-ha-error]").textContent ?? "", /无法访问此地址/);

    // An auth-handshake failure is the protocol step after a working socket, so it stays generic.
    nextError = "Home Assistant authentication handshake failed";
    typeInput("#onboarding-ha-url", "https://homeassistant.example.com");
    await click("#btn-onboarding-connect-ha");
    await setImmediate();
    await setImmediate();
    const authError = el("[data-onboarding-ha-error]").textContent ?? "";
    assert.doesNotMatch(authError, /安全连接或 WebSocket 握手/);
    assert.match(authError, /无法访问此地址/);
  });

  it("distinguishes declined HTTPS and LAN origins from public HTTP in all three languages", async () => {
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (cmd: string, args: Record<string, unknown>) => {
          if (cmd === "ha_verify_onboarding") throw `未授权的网络来源：${args.baseUrl}`;
          return null;
        },
      },
      configurable: true,
    });
    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    await click('[data-onboarding-mode="homeAssistant"]');
    typeInput("#onboarding-ha-token", "draft");
    for (const [language, declined, blocked] of [
      ["zh-Hans", /未授权的网络来源/, /公网明文 HTTP/],
      ["zh-Hant", /未授權的網路來源/, /公網明文 HTTP/],
      ["en", /Network origin was not approved/, /Unencrypted HTTP over the public internet/],
    ] as const) {
      app.settings.interfaceLanguage = language;
      app.applyInterfaceLanguage();
      for (const [url, expected] of [
        ["https://home.example", declined],
        ["http://homeassistant.local:8123", declined],
        ["http://home.example:8123", blocked],
      ] as const) {
        typeInput("#onboarding-ha-url", url);
        await click("#btn-onboarding-connect-ha");
        assert.match(el("[data-onboarding-ha-error]").textContent ?? "", expected);
      }
    }
    assert.equal(app.settings.haToken, "");
  });

  it("warns about plaintext HA only for public hosts, matching the shared LAN corpus (P2-10)", async () => {
    const corpus = JSON.parse(
      readFileSync(resolve(process.cwd(), "..", "Tests/Fixtures/local_network_endpoint_golden.json"), "utf8"),
    ) as { cases: readonly { host: string; isLocalNetwork: boolean }[] };
    assert.ok(corpus.cases.length >= 50);

    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    await setImmediate();
    await click('[data-onboarding-mode="homeAssistant"]');

    const warning = () => el<HTMLElement>("[data-onboarding-ha-http-warning]");
    // Every host form a person actually types into the HA field: bare name, name:port, the
    // /api/websocket suffix, and an upper-case host. The warning must follow the shared corpus in all
    // four, so the guide can never be stricter or looser than the native origin consent.
    for (const item of corpus.cases) {
      const forms = item.host.includes(":")
        ? [`http://[${item.host}]`, `http://[${item.host}]:8123`, `http://[${item.host}]/api/websocket`]
        : [
            `http://${item.host}`,
            `http://${item.host}:8123`,
            `http://${item.host}:8123/api/websocket`,
            item.host.toUpperCase(),
          ];
      for (const form of forms) {
        typeInput("#onboarding-ha-url", form);
        assert.equal(
          warning().hidden,
          item.isLocalNetwork,
          `${form}: public plaintext must warn (${!item.isLocalNetwork}), LAN must stay quiet (${item.isLocalNetwork})`,
        );
      }
    }

    // Scheme-less input is read as http, and https never warns regardless of host.
    typeInput("#onboarding-ha-url", "203.0.113.5:8123");
    assert.equal(warning().hidden, false, "scheme-less public host defaults to http and warns");
    typeInput("#onboarding-ha-url", "https://203.0.113.5:8123");
    assert.equal(warning().hidden, true, "https never warns");
    typeInput("#onboarding-ha-url", "");
    assert.equal(warning().hidden, true, "an empty draft is not a warning");
    assert.equal(app.activeSheet, "onboarding");
  });

  it("fails closed when auxiliary localStorage reads throw in detectPersistedLocalData", () => {
    const originalGetItem = localStorage.getItem.bind(localStorage);
    Object.defineProperty(localStorage, "getItem", {
      value: () => {
        throw new Error("storage locked");
      },
      configurable: true,
      writable: true,
    });
    try {
      assert.equal(detectPersistedLocalData(), true, "unreadable auxiliary localStorage must fail closed as persisted data");
    } finally {
      Object.defineProperty(localStorage, "getItem", {
        value: originalGetItem,
        configurable: true,
        writable: true,
      });
    }
  });

  it("quarantines unreadable settings payload before overwriting on saveSettings", async () => {
    localStorage.setItem(STORAGE_KEY, "{not-valid-json");
    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    assert.equal(localStorage.getItem(STORAGE_KEY), "{not-valid-json");

    // Any subsequent saveSettings() backs up the corrupt payload to .unreadable before writing.
    app.saveSettings();
    assert.equal(localStorage.getItem(`${STORAGE_KEY}.unreadable`), "{not-valid-json");
    assert.doesNotThrow(() => JSON.parse(localStorage.getItem(STORAGE_KEY) ?? ""));

    // A second corrupt payload increments the suffix without clobbering the first backup.
    localStorage.setItem(STORAGE_KEY, "still-broken");
    app.saveSettings();
    assert.equal(localStorage.getItem(`${STORAGE_KEY}.unreadable`), "{not-valid-json");
    assert.equal(localStorage.getItem(`${STORAGE_KEY}.unreadable.1`), "still-broken");
  });

  it("surfaces identityMigrationDiagnostic in connectionStatus with trilingual retry action and seals on retry", async () => {
    // 1. Corrupt settings JSON
    localStorage.setItem(STORAGE_KEY, "{not-valid-json");
    const corruptApp = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    assert.equal(corruptApp.activeSheet, "none", "corrupt settings must not pop onboarding");
    assert.equal(corruptApp.identityMigrationDiagnostic, "corrupt_settings_storage");
    assert.equal(readStoredMigrationComplete(), null, "must not seal migrationComplete while settings are unreadable");
    assert.equal(localStorage.getItem(STORAGE_KEY), "{not-valid-json", "must not overwrite unreadable settings payload");
    assert.match(el(".cc-footer-label").textContent ?? "", /本机配置读取失败，可重试/);
    assert.equal(el("#btn-connection-action").dataset.connectionAction, "retryIdentity");

    // Once storage is repaired, clicking the retry action invokes retryIdentityMigration(), clears diagnostic, and seals migration.
    localStorage.setItem(STORAGE_KEY, JSON.stringify({
      connectionMode: "homeAssistant",
      haBaseURL: "http://homeassistant.local:8123",
      haToken: "repaired-token",
    }));
    await click("#btn-connection-action");
    await setImmediate();
    assert.equal(corruptApp.identityMigrationDiagnostic, null);
    assert.equal(readStoredMigrationComplete(), true);

    // 2. Credential vault read failure (uncertain identity even with empty localStorage)
    localStorage.clear();
    let failVault = true;
    const miSessionPayload = serializeMiSession({
      userId: "10086",
      cUserId: "c10086",
      passToken: "pt-secret",
      serviceToken: "st-secret",
      ssecurity: "ss-secret",
      region: "cn",
    });
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (name: string, args: Record<string, unknown> = {}) => {
          if (name === "secure_store_get") {
            if (failVault) throw new Error("Windows Credential Manager locked");
            if (args.name === "mi_session") return miSessionPayload;
          }
          return null;
        },
      },
      configurable: true,
    });

    const vaultApp = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    await setImmediate();
    assert.equal(vaultApp.activeSheet, "none", "vault failure must fall back without popping onboarding");
    assert.equal(vaultApp.identityMigrationDiagnostic, "credential_vault_read_failed");
    assert.equal(readStoredMigrationComplete(), null, "must not seal migrationComplete on vault failure");

    // Verify trilingual footer copy & retryIdentity action.
    assert.equal(resolveConnectionStatus(vaultApp).text, "凭据读取失败，可重试");
    assert.equal(resolveConnectionStatus(vaultApp).action?.kind, "retryIdentity");
    assert.equal(resolveConnectionStatus(vaultApp).action?.label, "重试读取");
    vaultApp.settings.interfaceLanguage = "zh-Hant";
    assert.equal(resolveConnectionStatus(vaultApp).text, "憑據讀取失敗，可重試");
    assert.equal(resolveConnectionStatus(vaultApp).action?.label, "重試讀取");
    vaultApp.settings.interfaceLanguage = "en";
    assert.equal(resolveConnectionStatus(vaultApp).text, "Could not read credentials; retry");
    assert.equal(resolveConnectionStatus(vaultApp).action?.label, "Retry");
    vaultApp.settings.interfaceLanguage = "zh-Hans";
    vaultApp.render();
    assert.match(el(".cc-footer-label").textContent ?? "", /凭据读取失败，可重试/);

    failVault = false;
    await click("#btn-connection-action");
    await setImmediate();
    await setImmediate();
    assert.equal(vaultApp.identityMigrationDiagnostic, null);
    assert.equal(vaultApp.settings.miSession?.userId, "10086");
    assert.equal(readStoredMigrationComplete(), true);
    assert.doesNotMatch(el(".cc-footer-label").textContent ?? "", /凭据读取失败/);
  });

  it("discovers HA on demand via host command, fills URL on pick without auto-connecting or sending token, and cancels on navigation", async () => {
    const calls: Array<{ name: string; args: Record<string, unknown> }> = [];
    const pendingDiscovery: Array<(value: unknown) => void> = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (name: string, args: Record<string, unknown> = {}) => {
          calls.push({ name, args });
          if (name === "discover_home_assistant") {
            return new Promise((resolve) => {
              pendingDiscovery.push(resolve);
            });
          }
          return null;
        },
      },
      configurable: true,
    });

    const app = new MenuMijiaWindowsApp(el("#app"));
    await setImmediate();
    await setImmediate();

    await click('[data-onboarding-card="homeAssistant"]');
    typeInput("#onboarding-ha-token", "secret-ha-token-never-sent");
    assert.equal(calls.filter((c) => c.name === "discover_home_assistant").length, 0);

    await click("#btn-onboarding-discover-ha");
    assert.equal(calls.filter((c) => c.name === "discover_home_assistant").length, 1);
    const discoverCall = calls.find((c) => c.name === "discover_home_assistant");
    assert.equal(JSON.stringify(discoverCall?.args ?? {}).includes("secret-ha-token-never-sent"), false);
    assert.equal(el<HTMLButtonElement>("#btn-onboarding-discover-ha").disabled, true);

    // Navigating back cancels the in-flight discovery and ignores late replies.
    await click("#btn-onboarding-back");
    assert.ok(calls.some((c) => c.name === "cancel_ha_discovery"));
    pendingDiscovery.shift()?.([
      { name: "Stale Home", host: "192.168.1.99", port: 8123, baseUrl: "http://192.168.1.99:8123" },
    ]);
    await setImmediate();
    await setImmediate();

    await click('[data-onboarding-card="homeAssistant"]');
    assert.equal(document.querySelector("[data-onboarding-ha-candidate]"), null);

    // Trigger again and receive deduplicated HTTP + HTTPS candidates.
    await click("#btn-onboarding-discover-ha");
    pendingDiscovery.shift()?.([
      { name: "Home", host: "192.168.1.50", port: 8123, baseUrl: "http://192.168.1.50:8123", version: "2026.2.1" },
      { name: "Studio", host: "studio.local", port: 8443, baseUrl: "https://studio.local:8443" },
    ]);
    await setImmediate();
    await setImmediate();

    const candidateButtons = Array.from(document.querySelectorAll<HTMLButtonElement>("[data-onboarding-ha-candidate]"));
    assert.equal(candidateButtons.length, 2);

    // Picking an HTTP candidate fills the URL field without auto-connecting or calling set_service_endpoints.
    candidateButtons[0]!.click();
    await setImmediate();
    assert.equal(el<HTMLInputElement>("#onboarding-ha-url").value, "http://192.168.1.50:8123");
    assert.equal(el("[data-onboarding-ha-http-warning]").hidden, true);
    assert.equal(calls.some((c) => c.name === "ha_snapshot" || c.name === "set_service_endpoints"), false);

    // Picking the HTTPS candidate updates the field as well.
    document.querySelectorAll<HTMLButtonElement>("[data-onboarding-ha-candidate]")[1]!.click();
    await setImmediate();
    assert.equal(el<HTMLInputElement>("#onboarding-ha-url").value, "https://studio.local:8443");
    assert.equal(calls.some((c) => c.name === "ha_snapshot" || c.name === "set_service_endpoints"), false);

    // English label check
    setLanguage("en");
    app.render();
    await setImmediate();
    assert.match(el("#btn-onboarding-discover-ha").textContent ?? "", /Find on my network/);
  });
});

