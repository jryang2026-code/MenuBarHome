import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { afterEach, beforeEach, describe, it } from "node:test";
import type { Window } from "happy-dom";

import "./dom.js";
import { closeTestWindow, mountTestWindow } from "./uiHarness.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import {
  getHostDualSourceState, getHostMiAccountsState, refreshDevices, setHostDeviceSourcePin,
  setHostDualSourceEnabled, setHostHAInvokeOverride, setHostMiAccounts,
} from "../src/ui/cloudRefresh.js";
import { setLanguage } from "../src/core/i18n.js";
import {
  MI_SESSION_WARNING_LEAD_MS,
  maskedMiUserId,
  miSessionExpiryState,
} from "../src/core/miCloud/session.js";
import {
  MiCloudClient, MiotSpecResolver, parseMiotDeviceSpec, type HttpRequest, type HttpResponse,
  type HttpTransport, type MiDeviceRecord, type MiSession,
} from "../src/core/miCloudClient.js";
import {
  CredentialVault, WIN32_CRED_MAX_BLOB_BYTES, assertCredentialBlobWithinLimit, credentialBlobByteLength,
  miAccountSessionCredentialName, sanitizeSettingsForStorage,
} from "../src/core/secureStore.js";
import {
  MI_ACCOUNTS_INDEX_STORAGE_KEY, MiAccountScope, MiAccountsStore,
  executeMultiAccountMiotCommand, formatAccountTokenNotice, getAccountTokenStatus,
  hasSecondaryMiAccountsInIndex, makeMiAccount, markAccountSessionRejected, mergeMiAccountSnapshots,
  miAccountId, refreshMiAccountsConcurrently,
} from "../src/core/miAccountsStore.js";
import { MiCloudRateLimiter } from "../src/core/miCloud/rateLimiter.js";
import {
  CanonicalDeviceRegistry, CANONICAL_DEVICE_REGISTRY_STORAGE_KEY, DUAL_SOURCE_ENABLED_STORAGE_KEY, DeviceDeduplicator, DeviceIdentityNormalizer, DeviceSourcePinStorage,
  DualSourceCoordinator, DualSourceHomeProvider, PINNED_DEVICE_SOURCES_STORAGE_KEY, ROOM_IDENTITY_REGISTRY_STORAGE_KEY, RoomIdentityRegistry, commandTargetBackend,
  currentSourceMenuTitle, extractHADeviceIdentities, extractMiDeviceIdentities, makeDeviceSourceIdentity, offlineFallbackBadgeText,
} from "../src/core/dualSourceProvider.js";
import {
  miSessionFingerprint,
  miSessionRejectedStorageKey,
} from "../src/core/pollingPolicy.js";
import { clearHostSessionAndDualSourceState } from "../src/ui/appLifecycle.js";
import { homeProviderFor } from "../src/ui/commandDispatch.js";
import { resolveConnectionStatus } from "../src/ui/connectionStatus.js";
import {
  LIGHT_SPEC_RAW,
  TEST_MI_SSECURITY as SECURITY,
  decryptMiPayload,
  makeInMemorySecureStore as makeInMemoryInvoke,
  makeMiSession,
  okMiResponse as okMi,
  parseMiCookieRequest as cookieHeaderAccount,
} from "./helpers/fixtures.js";
import { appDiagnosticsLog, redactSensitiveText, renderDiagnosticsSummary } from "../src/core/diagnosticsSummary.js";
import type { CameraSpec, SmartDevice, SynthesizedHome } from "../src/core/models.js";

const SESSION_CN_PRIMARY: MiSession = makeMiSession({
  userId: "100200300",
  serviceToken: "tok-cn-primary-alpha",
  passToken: "should-be-stripped-pass-1",
  region: "cn",
});

const SESSION_SG_SECONDARY: MiSession = makeMiSession({
  userId: "550066007",
  serviceToken: "tok-sg-secondary-beta",
  passToken: "should-be-stripped-pass-2",
  region: "sg",
});

const SESSION_FAMILY_CN: MiSession = makeMiSession({
  userId: "998877665",
  serviceToken: "tok-cn-family-gamma",
  passToken: "should-be-stripped-pass-3",
  region: "cn",
});

const LIGHT_MODEL = "yeelink.light.lamp4";
const COOKER_MODEL = "chunmi.cooker.normal2";
const SPEAKER_MODEL = "xiaomi.wifispeaker.lx06";
const CAMERA_MODEL = "isa.camera.hlc7";

let dom: Window | null = null;

beforeEach(() => {
  dom = mountTestWindow({ stubInterval: true });
  setLanguage("zh-Hans");
  appDiagnosticsLog.clear();
});

afterEach(async () => {
  if (dom) {
    await closeTestWindow(dom);
    dom = null;
  }
});

describe("B6: secureStore multi-account slots & 2-phase credential migration guard (ADR-0010)", () => {
  it("isolates secondary Xiaomi accounts in mi_session_<slotId> slots, strips passToken, and enforces 2560B limit", async () => {
    const { invoke, data } = makeInMemoryInvoke();
    const vault = new CredentialVault(invoke);

    const sanitized = sanitizeSettingsForStorage({
      miSession: SESSION_CN_PRIMARY,
      miAccounts: [SESSION_CN_PRIMARY, SESSION_SG_SECONDARY],
      haToken: "secret-ha",
      openRouterApiKey: "sk-secret",
      connectionMode: "xiaomiCloud",
    });
    assert.equal("miAccounts" in sanitized, false, "miAccounts stripped before localStorage write");
    assert.equal("miSession" in sanitized, false);

    await vault.savePrimaryMiSession(SESSION_CN_PRIMARY);
    const sgAcc = makeMiAccount(SESSION_SG_SECONDARY);
    await vault.saveMiAccountSlot(sgAcc.slotId, SESSION_SG_SECONDARY);

    const primaryRaw = data.get("mi_session") ?? "";
    const sgSlotKey = miAccountSessionCredentialName(sgAcc.slotId);
    const sgRaw = data.get(sgSlotKey) ?? "";

    assert.ok(primaryRaw !== "" && !primaryRaw.includes("should-be-stripped"), "passToken stripped on primary");
    assert.ok(sgRaw !== "" && !sgRaw.includes("should-be-stripped"), "passToken stripped on secondary slot");
    assert.ok(credentialBlobByteLength(primaryRaw) < 400, "each slot stays far under 2560B");
    assert.ok(credentialBlobByteLength(sgRaw) < 400);

    const hugeToken = "x".repeat(WIN32_CRED_MAX_BLOB_BYTES + 100);
    assert.throws(
      () => assertCredentialBlobWithinLimit(hugeToken, sgSlotKey),
      /exceeds Win32 CRED_MAX_CREDENTIAL_BLOB_SIZE/,
    );
    await assert.rejects(
      () => vault.saveMiAccountSlot("overflow_slot", { ...SESSION_SG_SECONDARY, serviceToken: hugeToken }),
      /exceeds Win32 CRED_MAX_CREDENTIAL_BLOB_SIZE/,
    );

    for (let i = 1; i <= 5; i += 1) {
      const s: MiSession = {
        userId: `7000000${i}`,
        cUserId: `c-7000000${i}`,
        ssecurity: SECURITY,
        serviceToken: "t".repeat(700) + String(i),
        passToken: "",
        region: "cn",
      };
      const acc = makeMiAccount(s);
      await vault.saveMiAccountSlot(acc.slotId, s);
    }
    assert.equal((await vault.loadPrimaryMiSession())?.userId, SESSION_CN_PRIMARY.userId);
    assert.equal((await vault.loadMiAccountSlot(sgAcc.slotId))?.userId, SESSION_SG_SECONDARY.userId);
  });

  it("revokes all secondary mi_session_<slotId> slots and index on deleteMiSession / clearAll (fail-closed)", async () => {
    const failOnDelete = new Set<string>();
    const { invoke, data } = makeInMemoryInvoke({ failOnDelete });
    const vault = new CredentialVault(invoke);
    const store = new MiAccountsStore(vault, localStorage);
    const r1 = await store.upsertAccount(SESSION_CN_PRIMARY);
    const r2 = await store.upsertAccount(SESSION_SG_SECONDARY);
    const r3 = await store.upsertAccount(SESSION_FAMILY_CN);
    markAccountSessionRejected(SESSION_SG_SECONDARY, true, { isPrimary: false, storage: localStorage });
    const sgSlotKey = miAccountSessionCredentialName(r2.account.slotId);
    const famSlotKey = miAccountSessionCredentialName(r3.account.slotId);
    assert.equal(hasSecondaryMiAccountsInIndex(), true);
    assert.ok(
      localStorage.getItem(miSessionRejectedStorageKey(miSessionFingerprint(SESSION_SG_SECONDARY))) !== null,
    );

    failOnDelete.add(sgSlotKey);
    await assert.rejects(() => store.clearAll(), /simulated delete failure/);
    assert.ok(localStorage.getItem(MI_ACCOUNTS_INDEX_STORAGE_KEY) !== null, "index retained after clearAll failure");
    assert.ok(data.has(sgSlotKey), "failed secondary slot still tracked for retry");
    await assert.rejects(() => vault.deleteMiSession(), /simulated delete failure/);
    assert.ok(localStorage.getItem(MI_ACCOUNTS_INDEX_STORAGE_KEY) !== null, "index retained after deleteMiSession failure");

    failOnDelete.clear();
    await vault.deleteMiSession();
    assert.equal(data.has("mi_session"), false);
    assert.equal(data.has(miAccountSessionCredentialName(r1.account.slotId)), false);
    assert.equal(data.has(sgSlotKey), false);
    assert.equal(data.has(famSlotKey), false);
    assert.equal(localStorage.getItem(MI_ACCOUNTS_INDEX_STORAGE_KEY), null);
    assert.equal(
      localStorage.getItem(miSessionRejectedStorageKey(miSessionFingerprint(SESSION_SG_SECONDARY))),
      null,
    );
    assert.equal(hasSecondaryMiAccountsInIndex(), false);
    assert.equal(store.getAccounts().length, 0, "stale in-memory cachedAccounts invalidated on external deleteMiSession");
    assert.deepEqual(await store.load(), []);
  });
});

describe("B6: MiAccountsStore coexistence, <accountId>/ namespacing, shared did dedupe & fault isolation", () => {
  it("adds CN + SG + family accounts without overwriting, updates in place, and promotes accounts[1] two-phase when primary signs out", async () => {
    const { invoke, data, writes, deletes } = makeInMemoryInvoke();
    const vault = new CredentialVault(invoke);
    const store = new MiAccountsStore(vault, localStorage);

    const r1 = await store.upsertAccount(SESSION_CN_PRIMARY);
    assert.equal(r1.added, true);
    assert.equal(r1.accounts.length, 1);

    const r2 = await store.upsertAccount(SESSION_SG_SECONDARY);
    assert.equal(r2.added, true);
    assert.equal(r2.accounts.length, 2);

    const r3 = await store.upsertAccount(SESSION_FAMILY_CN);
    assert.equal(r3.added, true);
    assert.equal(r3.accounts.length, 3);

    const rawIndex = localStorage.getItem(MI_ACCOUNTS_INDEX_STORAGE_KEY) ?? "";
    assert.ok(!rawIndex.includes(SESSION_CN_PRIMARY.userId));
    assert.ok(!rawIndex.includes(SESSION_SG_SECONDARY.serviceToken));

    const refreshedSg = { ...SESSION_SG_SECONDARY, serviceToken: "tok-sg-rotated-new" };
    const r2Update = await store.upsertAccount(refreshedSg);
    assert.equal(r2Update.added, false);
    assert.equal(r2Update.accounts.length, 3);
    assert.equal(r2Update.account.session.serviceToken, "tok-sg-rotated-new");

    const sgId = miAccountId({ userId: SESSION_SG_SECONDARY.userId, region: "sg" });
    const afterRemoveSg = await store.removeAccount(sgId);
    assert.equal(afterRemoveSg.accounts.length, 2);
    assert.equal(data.has(miAccountSessionCredentialName(r2.account.slotId)), false);

    writes.length = 0;
    deletes.length = 0;
    const primaryId = miAccountId({ userId: SESSION_CN_PRIMARY.userId, region: "cn" });
    const familySlotKey = miAccountSessionCredentialName(r3.account.slotId);
    const afterRemovePrimary = await store.removeAccount(primaryId);
    assert.equal(afterRemovePrimary.accounts.length, 1);
    assert.equal(afterRemovePrimary.accounts[0]?.session.userId, SESSION_FAMILY_CN.userId);
    assert.equal((await vault.loadPrimaryMiSession())?.userId, SESSION_FAMILY_CN.userId);
    assert.equal(data.has(familySlotKey), false);
    assert.equal(writes[0]?.[0], "mi_session", "promoted primary written BEFORE secondary slot deletion");
    assert.ok(deletes.includes(familySlotKey));
  });

  it("tracks per-account serviceToken 3-day expiringSoon & server-rejected expired states independently", () => {
    const nowMs = Date.UTC(2026, 10, 14, 0, 0, 0);
    const twoDaysMs = nowMs + 2 * 24 * 3600 * 1000;
    const twoDaysUtc = new Date(twoDaysMs).toUTCString();
    const tenDaysUtc = new Date(nowMs + 10 * 24 * 3600 * 1000).toUTCString();
    const pastUtc = new Date(nowMs - 3600 * 1000).toUTCString();

    const accSoon = makeMiAccount({
      ...SESSION_CN_PRIMARY,
      serviceToken: `tok-soon; Expires=${twoDaysUtc}; Path=/`,
    });
    const accFresh = makeMiAccount({
      ...SESSION_SG_SECONDARY,
      serviceToken: `tok-fresh; Expires=${tenDaysUtc}; Path=/`,
    });
    const accPast = makeMiAccount({
      ...SESSION_FAMILY_CN,
      serviceToken: `tok-past; Expires=${pastUtc}; Path=/`,
    });

    const stSoon = getAccountTokenStatus(accSoon, nowMs, localStorage);
    assert.equal(stSoon.kind, "expiringSoon");
    if (stSoon.kind === "expiringSoon") {
      assert.equal(stSoon.expiresAtMs, twoDaysMs);
    }
    assert.match(formatAccountTokenNotice(accSoon, stSoon, "zh-Hans") ?? "", /将在 .* 到期/);
    assert.match(formatAccountTokenNotice(accSoon, stSoon, "zh-Hant") ?? "", /將在 .* 到期/);
    assert.match(formatAccountTokenNotice(accSoon, stSoon, "en") ?? "", /expires on/i);

    const accExplicitSoon = makeMiAccount({ ...SESSION_CN_PRIMARY, expiresAt: twoDaysMs });
    assert.equal(getAccountTokenStatus(accExplicitSoon, nowMs, localStorage).kind, "expiringSoon");

    assert.equal(getAccountTokenStatus(accFresh, nowMs, localStorage).kind, "valid");
    assert.equal(getAccountTokenStatus(accPast, nowMs, localStorage).kind, "expired");

    markAccountSessionRejected(accFresh.session, true, { isPrimary: false, storage: localStorage, nowMs });
    assert.equal(getAccountTokenStatus(accFresh, nowMs, localStorage).kind, "expired");
    assert.equal(getAccountTokenStatus(accSoon, nowMs, localStorage).kind, "expiringSoon");
  });

  it("retains cloud values and applies LAN reads during an account read cooldown", async () => {
    const account = makeMiAccount(SESSION_CN_PRIMARY);
    let now = 0;
    const limiter = new MiCloudRateLimiter(() => now, () => now, () => 0);
    const lamp = {
      did: "lamp", name: "Lamp", model: LIGHT_MODEL, isOnline: true,
      localip: "192.168.0.5", token: "0123456789abcdef".repeat(2),
    };
    let cloudRequests = 0;
    let lanAvailable = false;
    let lanReads = 0;
    const transport: HttpTransport = async ({ url }) => {
      cloudRequests++;
      const path = new URL(url).pathname;
      if (path === "/app/v2/home/device_list_page") return okMi({ list: [lamp] });
      if (path === "/app/miotspec/prop/get") {
        return okMi([
          { did: lamp.did, siid: 2, piid: 1, value: true },
          { did: lamp.did, siid: 2, piid: 2, value: 80 },
        ]);
      }
      return okMi({});
    };
    const options = {
      accounts: [account],
      transport,
      storage: null,
      specResolver: new MiotSpecResolver(transport, { [LIGHT_MODEL]: parseMiotDeviceSpec(LIGHT_SPEC_RAW)! }),
      clientFactory: () => {
        const client = new MiCloudClient(account.session, transport, limiter);
        return lanAvailable ? client.withLAN([MiCloudClient.parseDeviceRecord(lamp)!], [], async <T>() => {
          lanReads++;
          return { values: [{ did: lamp.did, siid: 2, piid: 1, value: false }] } as T;
        }) : client;
      },
    };
    const first = await refreshMiAccountsConcurrently(options);
    assert.equal(first.merged.accountStatuses[account.id]?.kind, "connected");
    const previousLight = first.merged.home.devices[0]?.kind;
    assert.equal(previousLight?.kind, "light");
    assert.equal(previousLight.isOn, true);
    assert.equal(previousLight.brightnessPercent, 80);

    await limiter.recordLimit(account.id, "30");
    const beforeCooldownRefresh = cloudRequests;
    const cold = await refreshMiAccountsConcurrently(options);
    assert.equal(cold.merged.accountStatuses[account.id]?.kind, "connecting");
    assert.equal(cold.merged.home.devices.length, 0);

    const paused = await refreshMiAccountsConcurrently({ ...options, previousSnapshots: first.children });
    assert.equal(paused.merged.accountStatuses[account.id]?.kind, "connected");
    assert.deepEqual(paused.merged.home.devices, first.merged.home.devices);
    assert.equal(paused.merged.staleDeviceIds.size, 0);

    lanAvailable = true;
    const withLan = await refreshMiAccountsConcurrently({ ...options, previousSnapshots: paused.children });
    const updatedLight = withLan.merged.home.devices[0]?.kind;
    assert.equal(updatedLight?.kind, "light");
    assert.equal(updatedLight.isOn, false);
    assert.equal(updatedLight.brightnessPercent, 80);
    assert.equal(withLan.merged.accountStatuses[account.id]?.kind, "connected");
    assert.equal(cloudRequests, beforeCooldownRefresh);
    assert.equal(lanReads, 1);

    now = 30_000;
    lanAvailable = false;
    const resumed = await refreshMiAccountsConcurrently({ ...options, previousSnapshots: withLan.children });
    assert.ok(cloudRequests > beforeCooldownRefresh);
    assert.deepEqual(resumed.merged.home.devices, first.merged.home.devices);
  });

  it("namespaces rooms with <accountId>/, deduplicates shared physical did primary-first, isolates secondary errors, and fails over MIoT commands", async () => {
    const acc1 = makeMiAccount(SESSION_CN_PRIMARY);
    const acc2 = makeMiAccount(SESSION_SG_SECONDARY);
    const acc3Failing = makeMiAccount(SESSION_FAMILY_CN);

    let failAcc3Mode: "http500" | "expired" = "http500";
    let expireAcc1OnSetProps = false;
    let expireAcc2OnReadBack = false;
    const setPropsByUserId: string[] = [];

    const transport: HttpTransport = async (req: HttpRequest): Promise<HttpResponse> => {
      if (req.url.includes("miot-spec.org")) {
        return { status: 200, headers: {}, body: JSON.stringify(LIGHT_SPEC_RAW) };
      }
      const { userId, path } = cookieHeaderAccount(req);
      const payload = req.body ? decryptMiPayload(req.body) : {};

      if (userId === SESSION_FAMILY_CN.userId) {
        if (failAcc3Mode === "expired") {
          return { status: 401, headers: {}, body: JSON.stringify({ code: 401, message: "invalid_token" }) };
        }
        return { status: 500, headers: {}, body: JSON.stringify({ error: "Internal Server Error" }) };
      }

      if (path === "v2/homeroom/gethome_merged" || path === "v2/homeroom/gethome") {
        return okMi({
          homelist: [
            {
              id: userId === SESSION_CN_PRIMARY.userId ? "home-cn-1" : "home-sg-1",
              name: "我的家",
              roomlist: [
                {
                  id: "room-living",
                  name: "客厅",
                  dids:
                    userId === SESSION_CN_PRIMARY.userId
                      ? ["did-shared-lamp", "did-cn-only"]
                      : ["did-shared-lamp", "did-sg-only"],
                },
              ],
            },
          ],
        });
      }

      if (path === "v2/home/device_list_page" || path === "home/device_list") {
        if (userId === SESSION_CN_PRIMARY.userId) {
          return okMi({
            list: [
              { did: "did-shared-lamp", name: "主账号共享吸顶灯", model: LIGHT_MODEL, isOnline: true },
              { did: "did-cn-only", name: "国区台灯", model: LIGHT_MODEL, isOnline: true },
            ],
          });
        }
        return okMi({
          list: [
            { did: "did-shared-lamp", name: "副账号重复吸顶灯", model: LIGHT_MODEL, isOnline: true },
            { did: "did-sg-only", name: "新加坡落地灯", model: LIGHT_MODEL, isOnline: true },
          ],
        });
      }

      if (path === "miotspec/prop/get") {
        if (userId === SESSION_SG_SECONDARY.userId && expireAcc2OnReadBack) {
          return { status: 401, headers: {}, body: "" };
        }
        const params = (payload["params"] as Array<{ did: string; siid: number; piid: number }>) ?? [];
        return okMi(
          params.map((p) => ({
            did: p.did,
            siid: p.siid,
            piid: p.piid,
            code: 0,
            value: p.piid === 1 ? true : 80,
          })),
        );
      }

      if (path === "miotspec/prop/set") {
        if (userId === SESSION_CN_PRIMARY.userId && expireAcc1OnSetProps) {
          return { status: 401, headers: {}, body: JSON.stringify({ code: 401, message: "invalid_token" }) };
        }
        setPropsByUserId.push(userId);
        const params = (payload["params"] as Array<{ did: string; siid: number; piid: number }>) ?? [];
        return okMi(params.map((p) => ({ ...p, code: 0 })));
      }

      return okMi({});
    };

    const specResolver = new MiotSpecResolver(transport, {
      [LIGHT_MODEL]: parseMiotDeviceSpec(LIGHT_SPEC_RAW)!,
    });

    const { merged } = await refreshMiAccountsConcurrently({
      accounts: [acc1, acc2, acc3Failing],
      transport,
      specResolver,
      storage: localStorage,
    });

    assert.equal(merged.aggregateStatus.kind, "connected");
    assert.equal(merged.accountStatuses[acc1.id]?.kind, "connected");
    assert.equal(merged.accountStatuses[acc2.id]?.kind, "connected");
    assert.equal(merged.accountStatuses[acc3Failing.id]?.kind, "disconnected");

    const roomIds = merged.home.rooms.map((r) => r.id);
    assert.deepEqual(roomIds, [`${acc1.id}/room_room-living`, `${acc2.id}/room_room-living`]);
    assert.ok(MiAccountScope.isOwned(`${acc1.id}/room_room-living`, acc1.id));
    assert.equal(MiAccountScope.localId(`${acc2.id}/room_room-living`), "room_room-living");

    assert.equal(merged.home.devices.length, 3);
    const sharedLamp = merged.home.devices.find((d) => d.id === "did-shared-lamp");
    const sgLamp = merged.home.devices.find((d) => d.id === "did-sg-only");
    assert.ok(sharedLamp && sgLamp);
    assert.equal(sharedLamp.name, "主账号共享吸顶灯");
    assert.equal(sharedLamp.roomId, `${acc1.id}/room_room-living`);
    assert.equal(sharedLamp.accountId, acc1.id);
    assert.equal(sgLamp.roomId, `${acc2.id}/room_room-living`);
    assert.equal(sgLamp.accountId, acc2.id);
    assert.deepEqual(merged.deviceOwners["did-shared-lamp"], [acc1.id, acc2.id]);

    expireAcc1OnSetProps = true;
    const cmdRes = await executeMultiAccountMiotCommand(
      { kind: "setLightPower", entityId: "miot:did-shared-lamp:2", isOn: false },
      {
        accounts: [acc1, acc2],
        deviceOwners: merged.deviceOwners,
        specsByModel: merged.specsByModel,
        devices: merged.home.devices,
        transport,
        storage: localStorage,
      },
    );
    assert.equal(cmdRes.executedByAccountId, acc2.id);
    assert.deepEqual(setPropsByUserId, [SESSION_SG_SECONDARY.userId]);

    markAccountSessionRejected(acc1.session, false, { isPrimary: true, storage: localStorage });
    failAcc3Mode = "expired";
    const root = document.getElementById("app")!;
    const app = new MenuMijiaWindowsApp(root);
    Object.assign(app, { transport, specResolver });
    app.settings.connectionMode = "xiaomiCloud";
    app.settings.miSession = SESSION_CN_PRIMARY;
    setHostMiAccounts(app, [acc1, acc2, acc3Failing]);

    await refreshDevices(app, false);
    assert.equal(app.devices.length, 3);
    assert.equal(app.miSessionExpired, false);
    assert.equal(getHostMiAccountsState(app)?.accounts.length, 3);
    assert.equal(app.roomOptions.length, 2, "two distinct room pills for the two accounts' 客厅");

    // The panel is still usable through the secondary; that must not clear a parked primary.
    markAccountSessionRejected(acc1.session, true);
    await refreshDevices(app, true);
    assert.equal(app.miSessionExpired, false);
    assert.equal(getAccountTokenStatus(acc1).kind, "expired");
    markAccountSessionRejected(acc1.session, false);
    await refreshDevices(app, false);

    // A write can land before its owner refuses the read-back. Don't replay it via the primary,
    // and don't persist the panel's "all owners expired" result on a different login.
    expireAcc2OnReadBack = true;
    setPropsByUserId.length = 0;
    assert.equal(await app.applyCommand({ kind: "setLightPower", entityId: "miot:did-sg-only:2", isOn: false }, true), false);
    assert.deepEqual(setPropsByUserId, [acc2.session.userId], app.replyBanner?.text);
    assert.equal(getAccountTokenStatus(acc2).kind, "expired");
    assert.equal(getAccountTokenStatus(acc1).kind, "valid");
    assert.equal(app.miSessionExpired, false);

    // A second command to this parked owner must also leave the unrelated primary untouched.
    assert.equal(await app.applyCommand({ kind: "setLightPower", entityId: "miot:did-sg-only:2", isOn: true }), false);
    assert.deepEqual(setPropsByUserId, [acc2.session.userId], app.replyBanner?.text);
    assert.equal(getAccountTokenStatus(acc1).kind, "valid");
    assert.equal(app.miSessionExpired, false);

    assert.equal(await app.applyCommand({ kind: "setLightPower", entityId: "miot:did-cn-only:2", isOn: false }), false);
    assert.equal(getAccountTokenStatus(acc1).kind, "expired");
    assert.equal(app.miSessionExpired, true, "only now are all enabled accounts expired");
  });

  it("sends a refused MIoT write once, then parks the rejected account instead of reusing the dead session (#6)", async () => {
    const rejected = makeMiAccount({ ...SESSION_CN_PRIMARY, serviceToken: "tok-cn-refused-write-once" });
    const live = makeMiAccount({ ...SESSION_SG_SECONDARY, serviceToken: "tok-sg-write-after-reject" });
    const setPropsTokens: string[] = [];
    const transport: HttpTransport = async (req) => {
      if (req.url.includes("miot-spec.org")) {
        return { status: 200, headers: {}, body: JSON.stringify(LIGHT_SPEC_RAW) };
      }
      const { serviceToken, path } = cookieHeaderAccount(req);
      if (path === "miotspec/prop/set") {
        setPropsTokens.push(serviceToken);
        if (serviceToken === rejected.session.serviceToken) {
          return { status: 401, headers: {}, body: "" };
        }
        return okMi([{ did: "did-lamp", siid: 2, piid: 1, code: 0 }]);
      }
      return okMi({});
    };
    const device: SmartDevice = {
      id: "did-lamp",
      name: "台灯",
      roomId: "room-living",
      roomName: "客厅",
      model: LIGHT_MODEL,
      isOnline: true,
      kind: {
        kind: "light",
        entityId: "miot:did-lamp:2",
        isOn: true,
        brightnessPercent: 50,
        colorTempKelvin: 4000,
        minKelvin: 2700,
        maxKelvin: 6500,
        availableEffects: [],
        currentEffect: null,
      },
    };
    const command = { kind: "setLightPower", entityId: "miot:did-lamp:2", isOn: false } as const;
    const options = {
      accounts: [rejected, live],
      deviceOwners: { "did-lamp": [rejected.id, live.id] },
      specsByModel: { [LIGHT_MODEL]: parseMiotDeviceSpec(LIGHT_SPEC_RAW)! },
      devices: [device],
      transport,
      storage: localStorage,
    };

    const first = await executeMultiAccountMiotCommand(command, options);
    assert.equal(first.executedByAccountId, live.id);
    assert.deepEqual(
      setPropsTokens,
      [rejected.session.serviceToken, live.session.serviceToken],
      "one write per account: the refused serviceToken is never retried",
    );
    assert.equal(getAccountTokenStatus(rejected, Date.now(), localStorage).kind, "expired");

    const second = await executeMultiAccountMiotCommand(command, options);
    assert.equal(second.executedByAccountId, live.id);
    assert.deepEqual(
      setPropsTokens,
      [rejected.session.serviceToken, live.session.serviceToken, live.session.serviceToken],
      "a parked account is skipped instead of sending the dead credential again",
    );
  });

  /** Footer probes for the #697 tests: the panel mounts one connection trigger with one dot and label. */
  const footerLabel = (app: MenuMijiaWindowsApp): string =>
    app.root.querySelector(".cc-footer-label")?.textContent?.trim() ?? "";
  const footerDotClass = (app: MenuMijiaWindowsApp): string =>
    app.root.querySelector(".cc-status-dot")?.className ?? "";
  const footerAction = (app: MenuMijiaWindowsApp): string =>
    app.root.querySelector("#btn-connection-action")?.textContent?.trim() ?? "";
  const sourceBadge = (app: MenuMijiaWindowsApp, id: "mi" | "ha"): string =>
    app.root.querySelector(`[data-connection-source='${id}'] [data-connection-badge]`)?.getAttribute("data-connection-badge") ?? "";

  function makeTwoHealthyAccountsTransport() {
    const acc1 = makeMiAccount(SESSION_CN_PRIMARY);
    const acc2 = makeMiAccount(SESSION_SG_SECONDARY);
    let expireAcc1OnSetProps = false;
    let expireAcc2OnSetProps = false;
    let deviceListRequests = 0;
    const transport: HttpTransport = async (req: HttpRequest): Promise<HttpResponse> => {
      if (req.url.includes("miot-spec.org")) {
        return { status: 200, headers: {}, body: JSON.stringify(LIGHT_SPEC_RAW) };
      }
      const { userId, path } = cookieHeaderAccount(req);
      const payload = req.body ? decryptMiPayload(req.body) : {};
      if (path === "v2/homeroom/gethome_merged" || path === "v2/homeroom/gethome") {
        return okMi({
          homelist: [
            {
              id: userId === SESSION_CN_PRIMARY.userId ? "home-cn-1" : "home-sg-1",
              name: "我的家",
              roomlist: [
                {
                  id: "room-living",
                  name: "客厅",
                  dids: userId === SESSION_CN_PRIMARY.userId ? ["did-cn-only"] : ["did-sg-only"],
                },
              ],
            },
          ],
        });
      }
      if (path === "v2/home/device_list_page" || path === "home/device_list") {
        deviceListRequests += 1;
        if (userId === SESSION_CN_PRIMARY.userId) {
          return okMi({ list: [{ did: "did-cn-only", name: "国区台灯", model: LIGHT_MODEL, isOnline: true }] });
        }
        return okMi({ list: [{ did: "did-sg-only", name: "新加坡落地灯", model: LIGHT_MODEL, isOnline: true }] });
      }
      if (path === "miotspec/prop/get") {
        const params = (payload["params"] as Array<{ did: string; siid: number; piid: number }>) ?? [];
        return okMi(params.map((p) => ({ did: p.did, siid: p.siid, piid: p.piid, code: 0, value: p.piid === 1 ? true : 80 })));
      }
      if (path === "miotspec/prop/set") {
        if (
          (userId === SESSION_CN_PRIMARY.userId && expireAcc1OnSetProps) ||
          (userId === SESSION_SG_SECONDARY.userId && expireAcc2OnSetProps)
        ) {
          return { status: 401, headers: {}, body: JSON.stringify({ code: 401, message: "invalid_token" }) };
        }
        const params = (payload["params"] as Array<{ did: string; siid: number; piid: number }>) ?? [];
        return okMi(params.map((p) => ({ ...p, code: 0 })));
      }
      return okMi({});
    };
    return { acc1, acc2, transport, deviceList: () => deviceListRequests, expireAcc1: (v: boolean) => { expireAcc1OnSetProps = v; }, expireAcc2: (v: boolean) => { expireAcc2OnSetProps = v; } };
  }

  function mountMiCloudApp(transport: HttpTransport): MenuMijiaWindowsApp {
    const specResolver = new MiotSpecResolver(transport, {
      [LIGHT_MODEL]: parseMiotDeviceSpec(LIGHT_SPEC_RAW)!,
    });
    const app = new MenuMijiaWindowsApp(document.getElementById("app")!);
    Object.assign(app, { transport, specResolver });
    app.settings.connectionMode = "xiaomiCloud";
    app.settings.hasCompletedOnboarding = true;
    app.activeSheet = "none";
    app.timerCredentialsReady = true;
    return app;
  }

  it("degrades the footer right away when a command parks one account's rejection, without waiting for a refresh (#697)", async () => {
    const mi = makeTwoHealthyAccountsTransport();
    const app = mountMiCloudApp(mi.transport);
    app.settings.miSession = SESSION_CN_PRIMARY;
    setHostMiAccounts(app, [mi.acc1, mi.acc2]);

    await refreshDevices(app, false);
    assert.equal(app.devices.length, 2);
    assert.equal(footerLabel(app), "设备同步正常");
    assert.match(footerDotClass(app), /is-online/);
    assert.equal(footerAction(app), "", "a healthy panel offers no recovery button");
    const requestsAfterRefresh = mi.deviceList();

    // The SG device's owner refuses the write; the multi-account provider parks that rejection.
    mi.expireAcc2(true);
    assert.equal(await app.applyCommand({ kind: "setLightPower", entityId: "miot:did-sg-only:2", isOn: false }), false);
    assert.equal(mi.deviceList(), requestsAfterRefresh, "the footer must not wait for the next poll to catch up");
    assert.equal(getAccountTokenStatus(mi.acc2).kind, "expired", "the command persisted the rejection");
    assert.equal(getAccountTokenStatus(mi.acc1).kind, "valid", "the untouched sibling account stays valid");
    assert.equal(app.miSessionExpired, false, "one healthy login keeps the platform alive");
    assert.equal(footerLabel(app), "部分米家账号异常 · 部分设备暂无数据");
    assert.match(footerDotClass(app), /is-degraded/);
    assert.equal(footerAction(app), "重试连接");
    assert.equal(resolveConnectionStatus(app).tone, "degraded");

    // The last healthy owner refusing too is a full outage: re-scan, not a partial warning.
    mi.expireAcc1(true);
    assert.equal(await app.applyCommand({ kind: "setLightPower", entityId: "miot:did-cn-only:2", isOn: false }), false);
    assert.equal(app.miSessionExpired, true, "only now are all enabled accounts expired");
    assert.equal(mi.deviceList(), requestsAfterRefresh, "still no refresh has run");
    assert.equal(footerLabel(app), "米家登录已过期 · 重新扫码");
    assert.match(footerDotClass(app), /is-offline/);
    assert.equal(footerAction(app), "重新扫码");

    // A silent poll never re-validates a refused session, so the parked rejection survives it;
    // the footer's retry runs a user-initiated refresh, which revalidates and heals both logins.
    mi.expireAcc1(false);
    mi.expireAcc2(false);
    await refreshDevices(app, true);
    assert.equal(getAccountTokenStatus(mi.acc1).kind, "expired", "a silent poll keeps a refused session parked");
    assert.equal(footerLabel(app), "米家登录已过期 · 重新扫码");
    await refreshDevices(app, false);
    assert.equal(getAccountTokenStatus(mi.acc1).kind, "valid", "a user-initiated refresh revalidates and heals");
    assert.equal(getAccountTokenStatus(mi.acc2).kind, "valid");
    assert.equal(app.miSessionExpired, false);
    assert.equal(footerLabel(app), "设备同步正常");
    assert.match(footerDotClass(app), /is-online/);
  });

  it("degrades only the Xiaomi source in dual mode when a command parks one account's rejection (#697)", async () => {
    const mi = makeTwoHealthyAccountsTransport();
    const app = mountMiCloudApp(mi.transport);
    app.settings.miSession = SESSION_CN_PRIMARY;
    app.settings.haBaseURL = "https://ha.example.test:8123";
    app.settings.haToken = "ha-tok";
    setHostDualSourceEnabled(app, true, { persist: true });
    setHostHAInvokeOverride(app, async <T>(cmd: string): Promise<T> => {
      if (cmd === "ha_snapshot") {
        return ({
          areas: [{ area_id: "ha_living", name: "HA客厅" }],
          devices: [{ id: "ha-dev-1", area_id: "ha_living", name: "HA客厅灯" }],
          entities: [{ entity_id: "light.ha_living", device_id: "ha-dev-1" }],
          states: [{ entity_id: "light.ha_living", state: "on", attributes: { friendly_name: "HA客厅灯" } }],
        } as unknown) as T;
      }
      return (null as unknown) as T;
    });
    setHostMiAccounts(app, [mi.acc1, mi.acc2]);

    await refreshDevices(app, false);
    assert.ok(app.devices.some((d) => d.name === "HA客厅灯"), "the HA side of the dual merge is mounted");
    assert.equal(footerLabel(app), "设备同步正常");
    app.root.querySelector<HTMLButtonElement>("#btn-connection-status")!.click();
    assert.equal(sourceBadge(app, "mi"), "online");
    assert.equal(sourceBadge(app, "ha"), "online");
    app.root.querySelector<HTMLButtonElement>("[data-close-connection-details]")!.click();
    const requestsAfterRefresh = mi.deviceList();

    mi.expireAcc2(true);
    assert.equal(await app.applyCommand({ kind: "setLightPower", entityId: "miot:did-sg-only:2", isOn: false }), false);
    assert.equal(mi.deviceList(), requestsAfterRefresh, "no refresh ran before the footer caught up");
    assert.equal(getAccountTokenStatus(mi.acc2).kind, "expired");
    assert.equal(app.miSessionExpired, false);
    assert.equal(footerLabel(app), "部分米家账号异常 · 部分设备暂无数据");
    assert.equal(resolveConnectionStatus(app).tone, "degraded");
    // Per-source badges live in the keyboard-reachable detail card; open it to verify each side.
    app.root.querySelector<HTMLButtonElement>("#btn-connection-status")!.click();
    assert.equal(sourceBadge(app, "mi"), "degraded");
    assert.equal(sourceBadge(app, "ha"), "online", "Home Assistant keeps serving devices");
  });
});

describe("B7: Home Assistant + Xiaomi Cloud dual-source parallel fusion, 3-tier dedupe & offline fallback pin (ADR-0008)", () => {
  function makeLightDevice(overrides: {
    id: string;
    name: string;
    roomId: string;
    roomName: string;
    entityId: string;
    model?: string;
    isOnline?: boolean;
    isOn?: boolean;
  }): SmartDevice {
    return {
      id: overrides.id,
      name: overrides.name,
      roomId: overrides.roomId,
      roomName: overrides.roomName,
      model: overrides.model ?? LIGHT_MODEL,
      isOnline: overrides.isOnline ?? true,
      kind: {
        kind: "light",
        entityId: overrides.entityId,
        isOn: overrides.isOn ?? true,
        brightnessPercent: 75,
        colorTempKelvin: 4000,
        minKelvin: 2700,
        maxKelvin: 6500,
        availableEffects: [],
        currentEffect: null,
      },
    };
  }

  it("deduplicates across all 3 hardware tiers (1: explicit did -> 2: normalized MAC -> 3: unique same-room category) and guards ambiguous multi-light rooms", () => {
    assert.equal(DeviceIdentityNormalizer.macAddress("AA:BB:CC:DD:EE:FF"), "aabbccddeeff");
    assert.equal(DeviceIdentityNormalizer.macAddress("aa-bb-cc-dd-ee-ff"), "aabbccddeeff");
    assert.deepEqual(DeviceIdentityNormalizer.didCandidates(["cn_987654321"]), ["987654321"]);

    const haDevices: SmartDevice[] = [
      makeLightDevice({ id: "ha-dev-tier1", name: "Living Lamp HA", roomId: "area-1", roomName: "Living", entityId: "light.living_ha" }),
      makeLightDevice({ id: "ha-dev-tier2", name: "Bedroom Ceiling", roomId: "area-2", roomName: "主卧", entityId: "light.master_ha" }),
      makeLightDevice({ id: "ha-dev-tier3", name: "书房台灯 HA", roomId: "area-3", roomName: "书房", entityId: "light.study_ha", model: LIGHT_MODEL }),
      makeLightDevice({ id: "ha-ambig-1", name: "次卧筒灯左", roomId: "area-4", roomName: "次卧", entityId: "light.guest_1", model: LIGHT_MODEL }),
      makeLightDevice({ id: "ha-ambig-2", name: "次卧筒灯右", roomId: "area-4", roomName: "次卧", entityId: "light.guest_2", model: LIGHT_MODEL }),
    ];

    const miRiceCooker: SmartDevice = {
      id: "did-cooker-only",
      name: "米家智能电饭煲",
      roomId: "mi-kitchen",
      roomName: "厨房",
      model: COOKER_MODEL,
      isOnline: true,
      kind: {
        kind: "appliance",
        entityId: "miot:did-cooker-only:2:1",
        isOn: true,
        powerPresent: false,
        powerWritable: false,
        currentMode: "精煮",
        availableModes: ["精煮", "快煮"],
        modeWritable: true,
        targetTemperature: null,
        currentTemperature: null,
        minTemp: 40,
        maxTemp: 100,
        step: 1,
        temperatureWritable: false,
        statusText: "煮饭中",
        faultText: null,
        remainingMinutes: 18,
        startAction: { kind: "start", entityId: "miot-action:did-cooker-only:2:1" },
        pauseAction: null,
        stopAction: { kind: "stop", entityId: "miot-action:did-cooker-only:2:2" },
        powerEntityId: "",
        modeEntityId: "miot:did-cooker-only:2:2",
        temperatureEntityId: "",
        light: null,
        fanLevel: null,
        currentHumidity: null,
        symbolName: null,
        roomReading: false,
        heats: true,
      },
    };
    const miSpeaker: SmartDevice = {
      id: "did-xiaoai",
      name: "小爱音箱 Pro",
      roomId: "mi-living",
      roomName: "客厅",
      model: SPEAKER_MODEL,
      isOnline: true,
      kind: {
        kind: "speaker",
        mediaEntityId: "miot:did-xiaoai:3:1",
        state: "playing",
        volumePercent: 45,
        isMuted: false,
        muteSwitchEntityId: "miot:did-xiaoai:3:2",
        sleepModeEntityId: null,
        isSleepMode: false,
        volumeWritable: true,
        ttsActionId: "miot-action:did-xiaoai:5:1",
        directiveActionId: "miot-action:did-xiaoai:5:3",
      },
    };
    const haBasicSpeaker: SmartDevice = {
      id: "ha-xiaoai",
      name: "XiaoAi Media Player",
      roomId: "area-1",
      roomName: "客厅",
      model: SPEAKER_MODEL,
      isOnline: true,
      kind: {
        kind: "speaker",
        mediaEntityId: "media_player.xiaoai",
        state: "playing",
        volumePercent: 45,
        isMuted: false,
        muteSwitchEntityId: null,
        sleepModeEntityId: null,
        isSleepMode: false,
        volumeWritable: true,
      },
    };
    const streamlessCamSpec: CameraSpec = {
      kind: "camera",
      entityId: "switch.cam_power",
      isOn: true,
      nightShot: null,
      availableNightShots: [],
      motionDetectionEntityId: null,
      isMotionDetectionOn: null,
      streamEntityId: null,
      snapshotPath: null,
    };
    const haStreamlessCamera: SmartDevice = {
      id: "ha-cam-nostream",
      name: "门口摄像机",
      roomId: "area-1",
      roomName: "玄关",
      model: CAMERA_MODEL,
      isOnline: true,
      kind: streamlessCamSpec,
    };
    const miP2PCamera: SmartDevice = {
      ...haStreamlessCamera,
      id: "did-cam-p2p",
      kind: {
        ...streamlessCamSpec,
        entityId: "miot:did-cam-p2p:2:1",
      },
    };

    const allHADevices = [...haDevices, haBasicSpeaker, haStreamlessCamera];
    const miDevices: SmartDevice[] = [
      makeLightDevice({ id: "987654321", name: "客厅吸顶灯", roomId: "mi-r1", roomName: "客厅", entityId: "miot:987654321:2:1" }),
      makeLightDevice({ id: "did-mac-lamp", name: "主卧吸顶灯", roomId: "mi-r2", roomName: "主卧", entityId: "miot:did-mac-lamp:2:1" }),
      makeLightDevice({ id: "did-study-lamp", name: "书房台灯", roomId: "mi-r3", roomName: "书房", entityId: "miot:did-study-lamp:2:1", model: LIGHT_MODEL }),
      makeLightDevice({ id: "did-guest-1", name: "次卧筒灯", roomId: "mi-r4", roomName: "次卧", entityId: "miot:did-guest-1:2:1", model: LIGHT_MODEL }),
      miRiceCooker,
      miSpeaker,
      miP2PCamera,
    ];

    const haSnapshotRaw = {
      areas: [
        { area_id: "area-1", name: "客厅" },
        { area_id: "area-2", name: "主卧" },
        { area_id: "area-3", name: "书房" },
        { area_id: "area-4", name: "次卧" },
      ],
      devices: [
        { id: "ha-dev-tier1", area_id: "area-1", name: "Living Lamp HA", model: LIGHT_MODEL, identifiers: [["xiaomi_home", "cn_987654321"]], connections: [] },
        { id: "ha-dev-tier2", area_id: "area-2", name: "Bedroom Ceiling", model: LIGHT_MODEL, identifiers: [], connections: [["mac", "AA:BB:CC:DD:EE:11"]] },
        { id: "ha-dev-tier3", area_id: "area-3", name: "书房台灯 HA", model: LIGHT_MODEL, identifiers: [], connections: [] },
        { id: "ha-ambig-1", area_id: "area-4", name: "次卧筒灯左", model: LIGHT_MODEL, identifiers: [], connections: [] },
        { id: "ha-ambig-2", area_id: "area-4", name: "次卧筒灯右", model: LIGHT_MODEL, identifiers: [], connections: [] },
        { id: "ha-xiaoai", area_id: "area-1", name: "XiaoAi Media Player", model: SPEAKER_MODEL, identifiers: [["xiaomi_home", "did-xiaoai"]], connections: [] },
        { id: "ha-cam-nostream", area_id: "area-1", name: "门口摄像机", model: CAMERA_MODEL, identifiers: [["xiaomi_home", "did-cam-p2p"]], connections: [] },
      ],
      entities: [],
      states: [],
    };
    const haHome: SynthesizedHome = {
      devices: allHADevices,
      rooms: [],
      environmentReadings: [],
      scenes: [{ id: "scene.movie_night", name: "观影模式", entityId: "scene.movie_night" }],
    };
    const miHome: SynthesizedHome = {
      devices: miDevices,
      rooms: [],
      environmentReadings: [],
      scenes: [],
    };
    const miRawRecords: MiDeviceRecord[] = [
      { did: "987654321", name: "客厅吸顶灯", model: LIGHT_MODEL, specType: null, isOnline: true },
      { did: "did-mac-lamp", name: "主卧吸顶灯", model: LIGHT_MODEL, specType: null, isOnline: true, mac: "aa-bb-cc-dd-ee-11" },
      { did: "did-study-lamp", name: "书房台灯", model: LIGHT_MODEL, specType: null, isOnline: true },
      { did: "did-guest-1", name: "次卧筒灯", model: LIGHT_MODEL, specType: null, isOnline: true },
      { did: "did-cooker-only", name: "米家智能电饭煲", model: COOKER_MODEL, specType: null, isOnline: true },
      { did: "did-xiaoai", name: "小爱音箱 Pro", model: SPEAKER_MODEL, specType: null, isOnline: true },
      { did: "did-cam-p2p", name: "门口摄像机", model: CAMERA_MODEL, specType: null, isOnline: true },
    ];

    const haIdentities = extractHADeviceIdentities(haSnapshotRaw, haHome);
    const miIdentities = extractMiDeviceIdentities(miRawRecords, miHome);

    const res = DeviceDeduplicator.merge({
      homeAssistant: { home: haHome, identities: haIdentities },
      xiaomiCloud: { home: miHome, identities: miIdentities },
      knownPreferenceIds: new Set(["987654321"]),
    });

    assert.equal(res.home.devices.length, 9);
    assert.equal(res.pairedDeviceIds.size, 5);
    assert.equal(res.home.scenes.length, 1, "HA scenes preserved");

    const tier1Card = res.home.devices.find((d) => d.id === "987654321");
    assert.ok(tier1Card);
    assert.equal(res.routes["987654321"]?.backend, "homeAssistant");
    assert.equal(tier1Card.kind.kind === "light" ? tier1Card.kind.entityId : "", "light.living_ha");

    const tier2Cid = res.miCanonicalIds["did-mac-lamp"]!;
    const tier3Cid = res.miCanonicalIds["did-study-lamp"]!;
    assert.equal(tier2Cid, res.haCanonicalIds["ha-dev-tier2"]);
    assert.equal(tier3Cid, res.haCanonicalIds["ha-dev-tier3"]);
    assert.equal(res.routes[tier2Cid]?.backend, "homeAssistant");
    assert.equal(res.routes[tier3Cid]?.backend, "homeAssistant");

    assert.notEqual(res.miCanonicalIds["did-guest-1"], res.haCanonicalIds["ha-ambig-1"]);
    assert.notEqual(res.miCanonicalIds["did-guest-1"], res.haCanonicalIds["ha-ambig-2"]);

    assert.equal(res.routes["did-cooker-only"]?.backend, "xiaomiCloud");
    const speakerCid = res.miCanonicalIds["did-xiaoai"]!;
    assert.equal(res.routes[speakerCid]?.backend, "xiaomiCloud", "XiaoAi TTS beats basic HA media_player");
    const camCid = res.miCanonicalIds["did-cam-p2p"]!;
    assert.equal(res.routes[camCid]?.backend, "homeAssistant", "Xiaomi camera no longer claims live view and never displaces HA (B3)");
  });

  it("supports write-through + localStorage per-card source pinning and automatic offline fallback (fallbackActive: true, 离线，临时兜底)", () => {
    const pinStore = new DeviceSourcePinStorage(localStorage);
    const canonical = new CanonicalDeviceRegistry();
    const rooms = new RoomIdentityRegistry();

    const buildSnapshots = (haOnline: boolean, miOnline: boolean) => {
      const haLamp = makeLightDevice({
        id: "ha-lamp-1",
        name: "主灯",
        roomId: "area-1",
        roomName: "客厅",
        entityId: "light.main_lamp",
        isOnline: haOnline,
      });
      const miLamp = makeLightDevice({
        id: "11223344",
        name: "主灯",
        roomId: "mi-1",
        roomName: "客厅",
        entityId: "miot:11223344:2:1",
        isOnline: miOnline,
      });
      const haSnap: SynthesizedHome = { devices: [haLamp], rooms: [], environmentReadings: [], scenes: [] };
      const miSnap: SynthesizedHome = { devices: [miLamp], rooms: [], environmentReadings: [], scenes: [] };
      return {
        ha: {
          home: haSnap,
          identities: extractHADeviceIdentities(
            {
              areas: [{ area_id: "area-1", name: "客厅" }],
              devices: [{ id: "ha-lamp-1", area_id: "area-1", name: "主灯", model: LIGHT_MODEL, identifiers: [["xiaomi_home", "11223344"]], connections: [] }],
              entities: [],
              states: [],
            },
            haSnap,
          ),
        },
        mi: {
          home: miSnap,
          identities: extractMiDeviceIdentities(
            [{ did: "11223344", name: "主灯", model: LIGHT_MODEL, specType: null, isOnline: miOnline }],
            miSnap,
          ),
        },
      };
    };

    const bothOnline = buildSnapshots(true, true);
    const m1 = DeviceDeduplicator.merge({
      homeAssistant: bothOnline.ha,
      xiaomiCloud: bothOnline.mi,
      canonical,
      rooms,
      pinnedBackends: pinStore.getAll(),
    });
    const cid = m1.home.devices[0]!.id;
    assert.equal(m1.routes[cid]?.backend, "homeAssistant");
    assert.equal(m1.routes[cid]?.fallbackActive, false);

    pinStore.pin(cid, "xiaomiCloud");
    assert.equal(DeviceSourcePinStorage.load(localStorage)[cid], "xiaomiCloud");
    assert.ok(localStorage.getItem(PINNED_DEVICE_SOURCES_STORAGE_KEY)?.includes("xiaomiCloud"));

    const m2 = DeviceDeduplicator.merge({
      homeAssistant: bothOnline.ha,
      xiaomiCloud: bothOnline.mi,
      canonical: m1.canonical,
      rooms: m1.rooms,
      pinnedBackends: pinStore.getAll(),
    });
    assert.equal(m2.routes[cid]?.backend, "xiaomiCloud");
    assert.equal(m2.routes[cid]?.pinnedBackend, "xiaomiCloud");
    assert.equal(m2.routes[cid]?.fallbackActive, false);
    assert.equal(m2.home.devices[0]?.kind.kind === "light" ? m2.home.devices[0].kind.entityId : "", "miot:11223344:2:1");

    const miOffline = buildSnapshots(true, false);
    const m3 = DeviceDeduplicator.merge({
      homeAssistant: miOffline.ha,
      xiaomiCloud: miOffline.mi,
      canonical: m2.canonical,
      rooms: m2.rooms,
      pinnedBackends: pinStore.getAll(),
      languagePreference: "zh-Hans",
    });
    const fallbackCard = m3.home.devices[0]!;
    assert.equal(m3.routes[cid]?.backend, "homeAssistant", "temporarily falls back to online HA");
    assert.equal(m3.routes[cid]?.pinnedBackend, "xiaomiCloud", "remembers user's pinned source");
    assert.equal(m3.routes[cid]?.fallbackActive, true);
    assert.equal(fallbackCard.fallbackActive, true);
    assert.equal(fallbackCard.fallbackLabel, "离线，临时兜底");
    assert.equal(offlineFallbackBadgeText("zh-Hant"), "離線，暫時兜底");
    assert.equal(offlineFallbackBadgeText("en"), "Offline, fallback");
    assert.match(currentSourceMenuTitle("homeAssistant", "xiaomiCloud", true, "zh-Hans"), /米家云端离线，临时兜底/);

    const m3OnlyHA = DeviceDeduplicator.merge({
      homeAssistant: miOffline.ha,
      xiaomiCloud: null,
      canonical: m3.canonical,
      rooms: m3.rooms,
      pinnedBackends: pinStore.getAll(),
    });
    assert.equal(m3OnlyHA.routes[cid]?.backend, "homeAssistant");
    assert.equal(m3OnlyHA.routes[cid]?.fallbackActive, true);
    assert.equal(m3OnlyHA.home.devices[0]?.fallbackActive, true);

    const m4 = DeviceDeduplicator.merge({
      homeAssistant: bothOnline.ha,
      xiaomiCloud: bothOnline.mi,
      canonical: m3.canonical,
      rooms: m3.rooms,
      pinnedBackends: pinStore.getAll(),
    });
    assert.equal(m4.routes[cid]?.backend, "xiaomiCloud");
    assert.equal(m4.routes[cid]?.fallbackActive, false);
    assert.equal(m4.home.devices[0]?.fallbackActive, false);
    assert.equal(m4.home.devices[0]?.fallbackLabel, undefined);
  });

  it("integrates DualSourceCoordinator with MenuMijiaWindowsApp refreshDevices and instant pin recomputation", async () => {
    const transport: HttpTransport = async (req: HttpRequest): Promise<HttpResponse> => {
      if (req.url.includes("miot-spec.org")) {
        return { status: 200, headers: {}, body: JSON.stringify(LIGHT_SPEC_RAW) };
      }
      const { path } = cookieHeaderAccount(req);
      const payload = req.body ? decryptMiPayload(req.body) : {};
      if (path === "v2/homeroom/gethome_merged" || path === "v2/homeroom/gethome") {
        return okMi({ homelist: [{ id: "h1", name: "家", roomlist: [{ id: "r1", name: "客厅", dids: ["55667788"] }] }] });
      }
      if (path === "v2/home/device_list_page" || path === "home/device_list") {
        return okMi({ list: [{ did: "55667788", name: "客厅灯", model: LIGHT_MODEL, isOnline: true }] });
      }
      if (path === "miotspec/prop/get") {
        const params = (payload["params"] as Array<{ did: string; siid: number; piid: number }>) ?? [];
        return okMi(params.map((p) => ({ ...p, code: 0, value: p.piid === 1 ? true : 60 })));
      }
      return okMi({});
    };

    const haInvoke = async <T>(cmd: string): Promise<T> => {
      assert.equal(cmd, "ha_snapshot");
      return {
        areas: [{ area_id: "a1", name: "客厅" }],
        devices: [
          {
            id: "ha-dev-5566",
            area_id: "a1",
            name: "客厅灯 HA",
            model: LIGHT_MODEL,
            identifiers: [["xiaomi_home", "cn_55667788"]],
            connections: [],
          },
        ],
        entities: [{ entity_id: "light.living_5566", device_id: "ha-dev-5566", area_id: null, disabled_by: null, hidden_by: null }],
        states: [{ entity_id: "light.living_5566", state: "on", attributes: { friendly_name: "客厅灯 HA", brightness: 200 } }],
      } as unknown as T;
    };

    const root = document.getElementById("app")!;
    const app = new MenuMijiaWindowsApp(root);
    (app as unknown as { transport: HttpTransport }).transport = transport;
    app.settings.connectionMode = "xiaomiCloud";
    app.settings.miSession = SESSION_CN_PRIMARY;
    app.settings.haBaseURL = "https://ha.example.test:8123";
    app.settings.haToken = "ha-test-secret-token";
    setHostHAInvokeOverride(app, haInvoke);

    await refreshDevices(app, false);
    assert.equal(app.devices.length, 1);
    assert.equal(app.devices[0]?.kind.kind === "light" ? app.devices[0].kind.entityId : "", "miot:55667788:2");
    assert.equal(getHostDualSourceState(app), null);

    setHostDualSourceEnabled(app, true, { persist: true });
    await refreshDevices(app, false);
    assert.equal(app.devices.length, 1);
    const mergedState = getHostDualSourceState(app);
    assert.ok(mergedState);
    const cid = app.devices[0]!.id;
    assert.equal(mergedState.routes[cid]?.backend, "homeAssistant");
    assert.equal(app.devices[0]?.kind.kind === "light" ? app.devices[0].kind.entityId : "", "light.living_5566");

    setHostDeviceSourcePin(app, cid, "xiaomiCloud");
    assert.equal(app.devices[0]?.kind.kind === "light" ? app.devices[0].kind.entityId : "", "miot:55667788:2");
    assert.equal(commandTargetBackend({ kind: "setLightPower", entityId: "miot:55667788:2", isOn: false }), "xiaomiCloud");
    assert.equal(commandTargetBackend({ kind: "setLightPower", entityId: "light.living_5566", isOn: false }), "homeAssistant");
    assert.equal(homeProviderFor(app) instanceof DualSourceHomeProvider, true);

    const coord = new DualSourceCoordinator(localStorage);
    const partial = await coord.refreshParallel({
      fetchHA: async () => {
        throw new Error("HA gateway unreachable");
      },
      fetchMi: async () => ({
        home: { devices: app.devices, rooms: [], environmentReadings: [], scenes: [] },
        identities: {},
      }),
    });
    assert.equal(partial.sourceStatuses.homeAssistant.kind, "disconnected");
    assert.equal(partial.sourceStatuses.xiaomiCloud.kind, "connected");
    assert.equal(partial.merged.home.devices.length, 1);
  });

  it("keeps a second HA entity sharing a DID when Xiaomi Cloud only has one device for that DID (#25)", () => {
    const ha1 = makeLightDevice({ id: "ha-sub-1", name: "一路灯", roomId: "r1", roomName: "客厅", entityId: "light.sub_1" });
    const ha2 = makeLightDevice({ id: "ha-sub-2", name: "二路灯", roomId: "r1", roomName: "客厅", entityId: "light.sub_2" });
    const mi1 = makeLightDevice({ id: "55009911", name: "一路灯", roomId: "mr1", roomName: "客厅", entityId: "miot:55009911:2:1" });
    const sharedIdentity = makeDeviceSourceIdentity({
      dids: ["55009911"],
      model: LIGHT_MODEL,
      name: "一路灯",
      roomName: "客厅",
      kindTag: "light",
    });
    const secondIdentity = makeDeviceSourceIdentity({
      dids: ["55009911"],
      model: LIGHT_MODEL,
      name: "二路灯",
      roomName: "客厅",
      kindTag: "light",
    });
    const merged = DeviceDeduplicator.merge({
      homeAssistant: {
        home: { devices: [ha1, ha2], rooms: [{ id: "r1", name: "客厅", deviceCount: 2 }], environmentReadings: [], scenes: [] },
        identities: {
          "ha-sub-1": sharedIdentity,
          "ha-sub-2": secondIdentity,
        },
      },
      xiaomiCloud: {
        home: { devices: [mi1], rooms: [{ id: "mr1", name: "客厅", deviceCount: 1 }], environmentReadings: [], scenes: [] },
        identities: {
          "55009911": sharedIdentity,
        },
      },
    });
    assert.equal(merged.home.devices.length, 2);
    assert.deepEqual(
      merged.home.devices.map((d) => d.name),
      ["一路灯", "二路灯"],
    );
  });

  it("prunes a removed Xiaomi account immediately via DualSourceCoordinator.removeXiaomiAccount without disturbing remaining Xiaomi accounts", async () => {
    const acc1Id = "cn:100200300";
    const acc2Id = "sg:550066007";
    const coord = new DualSourceCoordinator(localStorage);

    const haLamp1 = makeLightDevice({ id: "ha-lamp-1", name: "主灯1", roomId: "r1", roomName: "客厅", entityId: "light.main_1" });
    const haLamp2 = makeLightDevice({ id: "ha-lamp-2", name: "主灯2", roomId: "r2", roomName: "书房", entityId: "light.study_2" });

    const miLamp1 = {
      ...makeLightDevice({ id: `${acc1Id}/11112222`, name: "主灯1", roomId: `${acc1Id}/mr1`, roomName: "客厅", entityId: "miot:11112222:2" }),
      accountId: acc1Id,
      accountLabel: "100***00 · 中国大陆",
    };
    const miOnly1 = {
      ...makeLightDevice({ id: `${acc1Id}/33334444`, name: "纯米家1", roomId: `${acc1Id}/mr1`, roomName: "客厅", entityId: "miot:33334444:2" }),
      accountId: acc1Id,
      accountLabel: "100***00 · 中国大陆",
    };
    const miLamp2 = {
      ...makeLightDevice({ id: `${acc2Id}/55556666`, name: "主灯2", roomId: `${acc2Id}/mr2`, roomName: "书房", entityId: "miot:55556666:2" }),
      accountId: acc2Id,
      accountLabel: "550***07 · 新加坡",
    };

    const id1 = makeDeviceSourceIdentity({ dids: ["11112222"], model: LIGHT_MODEL, name: "主灯1", roomName: "客厅", kindTag: "light" });
    const idOnly1 = makeDeviceSourceIdentity({ dids: ["33334444"], model: LIGHT_MODEL, name: "纯米家1", roomName: "客厅", kindTag: "light" });
    const id2 = makeDeviceSourceIdentity({ dids: ["55556666"], model: LIGHT_MODEL, name: "主灯2", roomName: "书房", kindTag: "light" });

    const outcome = await coord.refreshParallel({
      fetchHA: async () => ({
        home: { devices: [haLamp1, haLamp2], rooms: [{ id: "r1", name: "客厅", deviceCount: 1 }, { id: "r2", name: "书房", deviceCount: 1 }], environmentReadings: [], scenes: [] },
        identities: { "ha-lamp-1": id1, "ha-lamp-2": id2 },
      }),
      fetchMi: async () => ({
        home: {
          devices: [miLamp1, miOnly1, miLamp2],
          rooms: [{ id: `${acc1Id}/mr1`, name: "客厅", deviceCount: 2 }, { id: `${acc2Id}/mr2`, name: "书房", deviceCount: 1 }],
          environmentReadings: [],
          scenes: [],
          deviceFacets: {
            [`${acc1Id}/11112222`]: [{
              id: "2.2",
              kind: "slider",
              name: "brightness",
              title: "亮度",
              serviceName: "light",
              unit: "%",
              scale: null,
              value: 80,
              options: [],
              range: { min: 1, max: 100, step: 1 },
              isWritable: true,
              writesByDefault: true,
              isHighValue: false,
              target: { kind: "property", entityId: "miot:11112222:2", piid: 2 },
            }],
            [`${acc2Id}/55556666`]: [{
              id: "2.2",
              kind: "slider",
              name: "brightness",
              title: "亮度",
              serviceName: "light",
              unit: "%",
              scale: null,
              value: 60,
              options: [],
              range: { min: 1, max: 100, step: 1 },
              isWritable: true,
              writesByDefault: true,
              isHighValue: false,
              target: { kind: "property", entityId: "miot:55556666:2", piid: 2 },
            }],
          },
        },
        identities: {
          [`${acc1Id}/11112222`]: id1,
          [`${acc1Id}/33334444`]: idOnly1,
          [`${acc2Id}/55556666`]: id2,
        },
        homes: [
          { id: `${acc1Id}/h1`, name: "北京家", deviceCount: 2, accountId: acc1Id },
          { id: `${acc2Id}/h2`, name: "SG Home", deviceCount: 1, accountId: acc2Id },
        ],
        accountStatuses: {
          [acc1Id]: { kind: "connected" },
          [acc2Id]: { kind: "connected" },
        },
      }),
    });

    coord.pinStorage.pin("ha-lamp-1", "xiaomiCloud");
    coord.pinStorage.pin("ha-lamp-2", "xiaomiCloud");
    assert.equal(coord.getLastMerged()?.routes["ha-lamp-1"]?.backend, "xiaomiCloud");
    assert.equal(coord.getLastMerged()?.routes["ha-lamp-2"]?.backend, "xiaomiCloud");
    assert.equal(outcome.merged.homes.length, 2);

    const afterRemoveAcc1 = coord.removeXiaomiAccount(acc1Id);
    assert.ok(afterRemoveAcc1);
    assert.equal(afterRemoveAcc1.routes["ha-lamp-1"]?.backend, "homeAssistant");
    assert.equal(afterRemoveAcc1.deviceBackends["ha-lamp-1"], "homeAssistant");
    assert.equal(afterRemoveAcc1.routes["ha-lamp-1"]?.alternateDevice, null);
    assert.equal(afterRemoveAcc1.home.deviceFacets?.["ha-lamp-1"], undefined);
    assert.equal(afterRemoveAcc1.routes[`${acc1Id}/33334444`], undefined);
    assert.equal(afterRemoveAcc1.routes["ha-lamp-2"]?.backend, "xiaomiCloud");
    assert.equal(afterRemoveAcc1.deviceBackends["ha-lamp-2"], "xiaomiCloud");
    assert.equal(afterRemoveAcc1.home.deviceFacets?.["ha-lamp-2"]?.[0]?.target?.entityId, "miot:55556666:2");
    assert.deepEqual(afterRemoveAcc1.homes.map((h) => h.id), [`${acc2Id}/h2`]);
    assert.deepEqual(Object.keys(afterRemoveAcc1.accountStatuses), [acc2Id]);

    const afterRemoveAcc2 = coord.removeXiaomiAccount(acc2Id);
    assert.ok(afterRemoveAcc2);
    assert.equal(afterRemoveAcc2.routes["ha-lamp-2"]?.backend, "homeAssistant");
    assert.equal(afterRemoveAcc2.activeBackends.has("xiaomiCloud"), false);
  });

  // MBH-01: Out-of-scope witnesses prevent cross-home fallback pairing
  const lampSnap = (
    devices: SmartDevice[],
    idMap: Record<string, ReturnType<typeof makeDeviceSourceIdentity>>,
    outOfScopeIdentities?: ReturnType<typeof makeDeviceSourceIdentity>[],
  ) => ({
    home: { devices, rooms: [], environmentReadings: [], scenes: [] } as SynthesizedHome,
    identities: idMap,
    ...(outOfScopeIdentities ? { outOfScopeIdentities } : {}),
  });

  it("MBH-01: two Mi homes never cross-home fallback-pair with HA lamp and never route Mi commands to HA", async () => {
    const haLamp = makeLightDevice({ id: "ha-living-lamp", name: "客厅灯", roomId: "living", roomName: "客厅", entityId: "light.living" });
    const haSnap = lampSnap([haLamp], { [haLamp.id]: makeDeviceSourceIdentity({ model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "light" }) });
    const lampA = makeLightDevice({ id: "1001001", name: "客厅灯", roomId: "mi-living", roomName: "客厅", entityId: "miot:1001001:2" });
    const lampB = makeLightDevice({ id: "2002002", name: "客厅灯", roomId: "mi-living", roomName: "客厅", entityId: "miot:2002002:2" });
    const witnessA = makeDeviceSourceIdentity({ dids: [lampA.id], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "sensor" });
    const witnessB = makeDeviceSourceIdentity({ dids: [lampB.id], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "sensor" });

    for (const [visible, witness] of [[lampA, witnessB], [lampB, witnessA]] as const) {
      const miSnap = lampSnap([visible], { [visible.id]: makeDeviceSourceIdentity({ dids: [visible.id], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "light" }) }, [witness]);
      const merged = DeviceDeduplicator.merge({ homeAssistant: haSnap, xiaomiCloud: miSnap });
      assert.equal(merged.home.devices.length, 2);
      assert.equal(merged.pairedDeviceIds.size, 0);
      assert.equal(merged.routes[haLamp.id]?.backend, "homeAssistant");
      assert.equal(merged.routes[haLamp.id]?.sourceDeviceId, haLamp.id);
      assert.equal(merged.routes[visible.id]?.backend, "xiaomiCloud");
      assert.equal(merged.routes[visible.id]?.sourceDeviceId, visible.id);

      const haCalls: string[] = [];
      const miCalls: string[] = [];
      const provider = new DualSourceHomeProvider({
        haProvider: { execute: async (cmd) => { haCalls.push(cmd.entityId); return true; } },
        miProvider: { execute: async (cmd) => { miCalls.push(cmd.entityId); return true; } },
        routes: merged.routes,
        deviceIdForEntity: (eid) => merged.home.devices.find((d) => d.kind.kind === "light" && d.kind.entityId === eid)?.id ?? null,
      });
      const miCard = merged.home.devices.find((d) => d.id === visible.id)!;
      const eid = miCard.kind.kind === "light" ? miCard.kind.entityId : "";
      await provider.execute({ kind: "setLightPower", entityId: eid, isOn: false });
      assert.deepEqual(haCalls, []);
      assert.deepEqual(miCalls, [`miot:${visible.id}:2`]);
    }
  });

  it("MBH-01: DID-matched witness blocks HA fallback, accounts for witness, preserves hardware/disjoint/single-home pairing, and heals poisoned registry", () => {
    const haA = makeLightDevice({ id: "ha-lamp-a", name: "客厅灯", roomId: "living", roomName: "客厅", entityId: "light.a" });
    const haB = makeLightDevice({ id: "ha-lamp-b", name: "客厅灯", roomId: "living", roomName: "客厅", entityId: "light.b" });
    const miB = makeLightDevice({ id: "2002002", name: "客厅灯", roomId: "mi-living", roomName: "客厅", entityId: "miot:2002002:2" });
    const miStudy = makeLightDevice({ id: "2002002", name: "书房灯", roomId: "mi-study", roomName: "书房", entityId: "miot:2002002:2" });

    // 2) HA shares DID with hidden home-A device (different room/model) but shares room/model with visible home-B → no pair.
    const blocked = DeviceDeduplicator.merge({
      homeAssistant: lampSnap([haA], { [haA.id]: makeDeviceSourceIdentity({ dids: ["1001001"], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "light" }) }),
      xiaomiCloud: lampSnap([miB], { [miB.id]: makeDeviceSourceIdentity({ dids: [miB.id], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "light" }) }, [
        makeDeviceSourceIdentity({ dids: ["1001001"], model: "xiaomi.light.other", name: "卧室灯", roomName: "卧室", kindTag: "sensor" }),
      ]),
    });
    assert.equal(blocked.home.devices.length, 2);
    assert.equal(blocked.pairedDeviceIds.size, 0);

    // Rule 4b: witness accounted for by HA-A lets unpaired HA-B fallback-pair with Mi-B.
    const accounted = DeviceDeduplicator.merge({
      homeAssistant: lampSnap([haA, haB], {
        [haA.id]: makeDeviceSourceIdentity({ dids: ["1001001"], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "light" }),
        [haB.id]: makeDeviceSourceIdentity({ model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "light" }),
      }),
      xiaomiCloud: lampSnap([miB], { [miB.id]: makeDeviceSourceIdentity({ dids: [miB.id], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "light" }) }, [
        makeDeviceSourceIdentity({ dids: ["1001001"], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "sensor" }),
      ]),
    });
    assert.equal(accounted.home.devices.length, 2);
    assert.deepEqual([...accounted.pairedDeviceIds], [haB.id]);

    // 3) Same DID, different room names, device visible in selected home → hardware pairing still succeeds.
    const hw = DeviceDeduplicator.merge({
      homeAssistant: lampSnap([haA], { [haA.id]: makeDeviceSourceIdentity({ dids: [miStudy.id], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "light" }) }),
      xiaomiCloud: lampSnap([miStudy], { [miStudy.id]: makeDeviceSourceIdentity({ dids: [miStudy.id], model: LIGHT_MODEL, name: "书房灯", roomName: "书房", kindTag: "light" }) }, [
        makeDeviceSourceIdentity({ dids: ["1001001"], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "sensor" }),
      ]),
    });
    assert.equal(hw.home.devices.length, 1);
    assert.equal(hw.pairedDeviceIds.size, 1);

    // 4) Disjoint hidden witness still allows fallback pairing; 5) empty witnesses pair as today.
    const haFallback = lampSnap([haB], { [haB.id]: makeDeviceSourceIdentity({ model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "light" }) });
    const miLivingId = { [miB.id]: makeDeviceSourceIdentity({ dids: [miB.id], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "light" }) };
    const disjoint = DeviceDeduplicator.merge({
      homeAssistant: haFallback,
      xiaomiCloud: lampSnap([miB], miLivingId, [makeDeviceSourceIdentity({ dids: ["1001001"], model: "xiaomi.light.bed", name: "卧室灯", roomName: "卧室", kindTag: "sensor" })]),
    });
    assert.equal(disjoint.home.devices.length, 1);
    assert.equal(disjoint.pairedDeviceIds.size, 1);
    const noWitness = DeviceDeduplicator.merge({ homeAssistant: haFallback, xiaomiCloud: lampSnap([miB], miLivingId) });
    assert.equal(noWitness.home.devices.length, 1);
    assert.equal(noWitness.pairedDeviceIds.size, 1);

    // 6) Poisoned registry separates both cards with distinct canonical IDs/routes and blocks fallback ID theft.
    const normModel = DeviceIdentityNormalizer.normalizedToken(LIGHT_MODEL);
    const miWithWitness = lampSnap([miB], miLivingId, [makeDeviceSourceIdentity({ dids: ["1001001"], model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "sensor" })]);
    const poisoned = new CanonicalDeviceRegistry({
      [`pair:${haB.id}|${miB.id}`]: haB.id,
      [`ha:${haB.id}`]: haB.id,
      [`mi:${miB.id}`]: haB.id,
      [`fallback-model:客厅|${normModel}|light`]: haB.id,
      "fallback-name:客厅|客厅灯|light": haB.id,
    });
    const healed = DeviceDeduplicator.merge({ homeAssistant: haFallback, xiaomiCloud: miWithWitness, canonical: poisoned });
    assert.equal(healed.home.devices.length, 2);
    assert.equal(healed.pairedDeviceIds.size, 0);
    assert.equal(healed.haCanonicalIds[haB.id], haB.id);
    assert.equal(healed.miCanonicalIds[miB.id], miB.id);
    assert.equal(healed.routes[haB.id]?.backend, "homeAssistant");
    assert.equal(healed.routes[miB.id]?.backend, "xiaomiCloud");
    const fallbackOnly = new CanonicalDeviceRegistry({ [`fallback-model:客厅|${normModel}|light`]: haB.id, "fallback-name:客厅|客厅灯|light": haB.id });
    const miOnly = DeviceDeduplicator.merge({ homeAssistant: null, xiaomiCloud: miWithWitness, canonical: fallbackOnly });
    assert.deepEqual(miOnly.home.devices.map((d) => d.id), [miB.id]);
  });

  it("MBH-01: refreshMiAccountsConcurrently emits witnesses on Stage-1/final snapshots and drops shared visible dids across accounts", async () => {
    const accA = makeMiAccount(SESSION_CN_PRIMARY);
    const accB = makeMiAccount(SESSION_SG_SECONDARY);
    const specResolver = new MiotSpecResolver(async () => ({ status: 200, headers: {}, body: JSON.stringify(LIGHT_SPEC_RAW) }));
    const twoHomeTransport: HttpTransport = async (req: HttpRequest): Promise<HttpResponse> => {
      if (req.url.includes("miot-spec.org")) return { status: 200, headers: {}, body: JSON.stringify(LIGHT_SPEC_RAW) };
      const { path } = cookieHeaderAccount(req);
      const payload = req.body ? decryptMiPayload(req.body) : {};
      if (path === "v2/homeroom/gethome_merged" || path === "v2/homeroom/gethome") {
        return okMi({ homelist: [
          { id: "home-a", name: "A 家", roomlist: [{ id: "ra", name: "客厅", dids: ["1001001"] }] },
          { id: "home-b", name: "B 家", roomlist: [{ id: "rb", name: "客厅", dids: ["2002002"] }] },
        ] });
      }
      if (path === "v2/home/device_list_page" || path === "home/device_list") {
        return okMi({ list: [
          { did: "1001001", name: "客厅灯", model: LIGHT_MODEL, isOnline: true, mac: "AA:BB:CC:DD:EE:01" },
          { did: "1001001.s2", name: "左键", model: LIGHT_MODEL, isOnline: true, extra: { split: { parentId: "1001001", moduleId: 2 } }, mac: "AA:BB:CC:DD:EE:01" },
          { did: "2002002", name: "客厅灯", model: LIGHT_MODEL, isOnline: true, mac: "AA:BB:CC:DD:EE:02" },
        ] });
      }
      if (path === "miotspec/prop/get") {
        const params = (payload["params"] as Array<{ did: string; siid: number; piid: number }>) ?? [];
        return okMi(params.map((p) => ({ ...p, code: 0, value: p.piid === 1 ? true : 70 })));
      }
      return okMi({});
    };

    const stage1WitnessDids: string[][] = [];
    const selectedB = await refreshMiAccountsConcurrently({
      accounts: [accA], transport: twoHomeTransport, specResolver, selectedHomeId: "home-b",
      onDeviceListReady: ({ merged }) => { stage1WitnessDids.push((merged.outOfScopeIdentities ?? []).flatMap((w) => w.dids)); },
    });
    assert.deepEqual(stage1WitnessDids, [["1001001", "1001001.s2"]]);
    assert.deepEqual(selectedB.merged.home.devices.map((d) => d.id), ["2002002"]);
    assert.deepEqual(selectedB.merged.outOfScopeIdentities?.[0]?.dids, ["1001001"]);
    assert.deepEqual(selectedB.merged.outOfScopeIdentities?.[0]?.macAddresses, ["aabbccddee01"]);
    const splitWitness = selectedB.merged.outOfScopeIdentities?.find((w) => w.dids.includes("1001001.s2"));
    assert.ok(splitWitness);
    assert.deepEqual(splitWitness.macAddresses, []);
    assert.equal(splitWitness.roomName, "客厅");
    const allHomes = await refreshMiAccountsConcurrently({ accounts: [accA], transport: twoHomeTransport, specResolver, selectedHomeId: null });
    assert.deepEqual(allHomes.merged.outOfScopeIdentities, []);

    // Two accounts: accA gets OTHER_ACCOUNT_HOME_SENTINEL; shared visible did 9000001 is dropped and dup 9000003 deduped.
    const twoAccTransport: HttpTransport = async (req: HttpRequest): Promise<HttpResponse> => {
      if (req.url.includes("miot-spec.org")) return { status: 200, headers: {}, body: JSON.stringify(LIGHT_SPEC_RAW) };
      const { userId, path } = cookieHeaderAccount(req);
      const payload = req.body ? decryptMiPayload(req.body) : {};
      const isA = userId === SESSION_CN_PRIMARY.userId;
      if (path === "v2/homeroom/gethome_merged" || path === "v2/homeroom/gethome") {
        return okMi({ homelist: isA
          ? [{ id: "home-1", name: "家1", roomlist: [{ id: "ra1", name: "客厅", dids: ["9000001", "9000002", "9000003"] }] }]
          : [
              { id: "home-2", name: "家2", roomlist: [{ id: "rb2", name: "客厅", dids: ["9000001", "9000004"] }] },
              { id: "home-3", name: "家3", roomlist: [{ id: "rb3", name: "次卧", dids: ["9000003"] }] },
            ] });
      }
      if (path === "v2/home/device_list_page" || path === "home/device_list") {
        return okMi({ list: isA
          ? [
              { did: "9000001", name: "共享灯", model: LIGHT_MODEL, isOnline: true },
              { did: "9000002", name: "客厅灯", model: LIGHT_MODEL, isOnline: true },
              { did: "9000003", name: "次卧灯", model: LIGHT_MODEL, isOnline: true },
            ]
          : [
              { did: "9000001", name: "共享灯", model: LIGHT_MODEL, isOnline: true },
              { did: "9000004", name: "书房灯", model: LIGHT_MODEL, isOnline: true },
              { did: "9000003", name: "次卧灯", model: LIGHT_MODEL, isOnline: true },
            ] });
      }
      if (path === "miotspec/prop/get") {
        const params = (payload["params"] as Array<{ did: string; siid: number; piid: number }>) ?? [];
        return okMi(params.map((p) => ({ ...p, code: 0, value: p.piid === 1 ? true : 80 })));
      }
      return okMi({});
    };
    const multi = await refreshMiAccountsConcurrently({ accounts: [accA, accB], transport: twoAccTransport, specResolver, selectedHomeId: MiAccountScope.id("home-2", accB.id) });
    const wDids = (multi.merged.outOfScopeIdentities ?? []).flatMap((w) => w.dids);
    assert.equal(wDids.includes("9000001"), false);
    assert.equal(wDids.includes("9000004"), false);
    assert.equal(wDids.includes("9000002"), true);
    assert.equal(wDids.filter((d) => d === "9000003").length, 1);

    // Stage-1 preview with witnesses blocks cross-home pairing and cached disconnected account retains witnesses.
    const coord = new DualSourceCoordinator(null);
    const haLiving = makeLightDevice({ id: "ha-living", name: "客厅灯", roomId: "living", roomName: "客厅", entityId: "light.living" });
    await coord.refreshParallel({
      fetchHA: async () => lampSnap([haLiving], { [haLiving.id]: makeDeviceSourceIdentity({ model: LIGHT_MODEL, name: "客厅灯", roomName: "客厅", kindTag: "light" }) }),
      fetchMi: async () => null,
    });
    const preview = coord.previewXiaomiSnapshot({
      home: selectedB.merged.home,
      identities: extractMiDeviceIdentities(selectedB.merged.rawDevicesByAccount[accA.id] ?? [], selectedB.merged.home),
      outOfScopeIdentities: selectedB.merged.outOfScopeIdentities,
      homes: selectedB.merged.homes,
      accountStatuses: selectedB.merged.accountStatuses,
    });
    assert.equal(preview.home.devices.length, 2);
    assert.equal(preview.pairedDeviceIds.size, 0);
    const cachedMerged = mergeMiAccountSnapshots([accA, accB], {
      [accA.id]: { ...multi.children[accA.id]!, status: { kind: "disconnected", reason: "timeout" } },
      [accB.id]: multi.children[accB.id]!,
    });
    const cachedDids = (cachedMerged.outOfScopeIdentities ?? []).flatMap((w) => w.dids);
    assert.equal(cachedDids.includes("9000002"), true);
    assert.equal(cachedDids.includes("9000001"), false);
  });
});

describe("B9: Compact local redacted diagnostics summary & dual-source sign-out cleanup", () => {
  it("redacts tokens, JWTs, private IPs, MACs, DIDs and forbidden literals in diagnosticsSummary with zero persistence", async () => {
    const fakeJwt = [
      "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
      "eyJzdWIiOiI5OTg4Nzc2NjU1IiwibmFtZSI6IlNlY3JldCJ9",
      "SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c",
    ].join(".");
    const fakeLan10 = ["10", "10", "1", "4"].join(".");
    const fakeLan192 = ["192", "168", "31", "205"].join(".");
    const fakeLan172 = ["172", "16", "12", "9"].join(".");
    const fakeMac = "AA:BB:CC:DD:EE:99";
    const fakeHomeName = "王五的私密庄园";

    const rawError = `POST https://${fakeLan192}:8123/api failed (ip=${fakeLan10}, gw=${fakeLan172}, mac=${fakeMac}, Authorization: Bearer ${fakeJwt}, serviceToken=tok_secret_1, did=miot:9988776655:2:1, home=${fakeHomeName})`;
    const redacted = redactSensitiveText(rawError, [fakeHomeName]);
    for (const secret of [fakeJwt, fakeLan10, fakeLan192, fakeLan172, fakeMac, fakeHomeName, "9988776655", "tok_secret_1"]) {
      assert.ok(!redacted.includes(secret), `redactSensitiveText must never leak ${secret}`);
    }

    const summaryZh = renderDiagnosticsSummary({
      appVersion: "1.5.0",
      osVersion: "Windows 10/11",
      connections: [
        { type: "米家云端 (cn)", state: "已连接" },
        { type: "Home Assistant", state: "已连接" },
      ],
      deviceCounts: [
        { source: "米家云端", total: 8, online: 7 },
        { source: "Home Assistant", total: 4, online: 4 },
      ],
      lastSyncErrors: [rawError],
      forbiddenLiterals: [fakeHomeName, SESSION_CN_PRIMARY.serviceToken],
      languagePreference: "zh-Hans",
    });

    for (const secret of [fakeJwt, fakeLan10, fakeLan192, fakeLan172, fakeMac, fakeHomeName, "9988776655", "tok_secret_1"]) {
      assert.ok(!summaryZh.includes(secret), `summaryZh must never leak ${secret}`);
    }
    assert.match(summaryZh, /MenuBarHome 诊断信息/);
    assert.match(summaryZh, /版本: 1\.5\.0/);
    assert.match(summaryZh, /系统: Windows 10\/11/);
    assert.match(summaryZh, /米家云端 \(cn\) \(已连接\), Home Assistant \(已连接\)/);
    assert.match(summaryZh, /米家云端: 8 \(在线 7\), Home Assistant: 4 \(在线 4\)/);

    const summaryEn = renderDiagnosticsSummary({
      appVersion: "1.5.0",
      osVersion: "Windows 10/11",
      connections: [{ type: "Xiaomi Cloud (cn)", state: "connected" }],
      deviceCounts: [{ source: "Xiaomi Cloud", total: 2, online: 2 }],
      lastSyncErrors: [],
      languagePreference: "en",
    });
    assert.match(summaryEn, /MenuBarHome Diagnostics/);
    assert.match(summaryEn, /Last sync errors: none/);

    const root = document.getElementById("app")!;
    const app = new MenuMijiaWindowsApp(root);
    app.settings.dualSourceEnabled = true;
    localStorage.setItem(MI_ACCOUNTS_INDEX_STORAGE_KEY, JSON.stringify([{ slotId: "s1", accountId: "mi:cn:1", region: "cn", label: null }]));
    localStorage.setItem(DUAL_SOURCE_ENABLED_STORAGE_KEY, "1");
    localStorage.setItem(PINNED_DEVICE_SOURCES_STORAGE_KEY, '{"dev1":"xiaomiCloud"}');
    localStorage.setItem(CANONICAL_DEVICE_REGISTRY_STORAGE_KEY, '{"entries":[]}');
    localStorage.setItem(ROOM_IDENTITY_REGISTRY_STORAGE_KEY, '{"entries":[]}');
    appDiagnosticsLog.record({ summary: "test-diag-entry", category: "network" });
    await clearHostSessionAndDualSourceState(app, { revokeAll: true });
    assert.equal(app.settings.dualSourceEnabled, false);
    assert.equal(localStorage.getItem(MI_ACCOUNTS_INDEX_STORAGE_KEY), null);
    assert.equal(localStorage.getItem(DUAL_SOURCE_ENABLED_STORAGE_KEY), null);
    assert.equal(localStorage.getItem(PINNED_DEVICE_SOURCES_STORAGE_KEY), null);
    assert.equal(localStorage.getItem(CANONICAL_DEVICE_REGISTRY_STORAGE_KEY), null);
    assert.equal(localStorage.getItem(ROOM_IDENTITY_REGISTRY_STORAGE_KEY), null);
    assert.equal(appDiagnosticsLog.count(), 0);

    const haLampOff: SmartDevice = {
      id: "ha:light.living",
      name: "客厅灯",
      roomId: "living",
      roomName: "客厅",
      model: "yeelink.light.lamp1",
      isOnline: true,
      kind: {
        kind: "light",
        entityId: "light.living",
        isOn: false,
        brightnessPercent: 50,
        colorTempKelvin: null,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      },
    };
    const cachedMiLampOn: SmartDevice = {
      id: "100200300",
      name: "客厅灯",
      roomId: "living",
      roomName: "客厅",
      model: "yeelink.light.lamp1",
      isOnline: true,
      accountId: "mi:cn:1",
      kind: {
        kind: "light",
        entityId: "100200300:2:1",
        isOn: true,
        brightnessPercent: 80,
        colorTempKelvin: 4000,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: "Reading",
        availableEffects: ["Reading", "Movie"],
      },
    };
    const mergedWhenMiDisconnected = DeviceDeduplicator.merge({
      homeAssistant: {
        home: { devices: [haLampOff], rooms: [], environmentReadings: [], scenes: [] },
        identities: {
          [haLampOff.id]: makeDeviceSourceIdentity({
            dids: ["100200300"],
            model: haLampOff.model,
            name: haLampOff.name,
            roomName: haLampOff.roomName,
            kindTag: "light",
          }),
        },
      },
      xiaomiCloud: {
        home: { devices: [cachedMiLampOn], rooms: [], environmentReadings: [], scenes: [] },
        accountStatuses: {
          "mi:cn:1": { kind: "disconnected", reason: "network timeout" },
        },
      },
      pinnedBackends: { [haLampOff.id]: "xiaomiCloud" },
    });
    assert.equal(mergedWhenMiDisconnected.home.devices.length, 1);
    const mergedLamp = mergedWhenMiDisconnected.home.devices[0]!;
    assert.equal(mergedLamp.sourceBackend, "homeAssistant");
    assert.equal(mergedLamp.kind.kind === "light" && mergedLamp.kind.isOn, false);
    assert.equal(mergedLamp.fallbackActive, true);
  });

  it("matches shared session_expiry_golden.json corpus for miSessionExpiryState and maskedMiUserId (#46)", () => {
    const golden = JSON.parse(readFileSync("../Tests/Fixtures/session_expiry_golden.json", "utf8"));
    assert.equal(MI_SESSION_WARNING_LEAD_MS, golden.warningLeadSeconds * 1000);
    const nowMs = golden.nowEpochSeconds * 1000;
    for (const item of golden.policyCases) {
      const expiresAt = item.expiresAtOffsetSeconds === null ? undefined : nowMs + item.expiresAtOffsetSeconds * 1000;
      const state = miSessionExpiryState({ ...SESSION_CN_PRIMARY, ...(expiresAt !== undefined ? { expiresAt } : {}) }, nowMs);
      assert.equal(state.kind, item.expectedState, item.id);
      if (state.kind === "expiringSoon") assert.equal(state.expiresAtMs, expiresAt, item.id);
    }
    for (const item of golden.maskedUserIdCases) assert.equal(maskedMiUserId(item.userId), item.expected);
  });
});
