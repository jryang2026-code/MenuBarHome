import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import type { Window } from "happy-dom";

import {
  adapterErrorCode,
  classifyControlFailure,
  controlFailureUserMessage,
} from "../src/core/controlFailure.js";
import { setLanguage } from "../src/core/i18n.js";
import {
  MiAccountsStore,
  MultiAccountMiCloudProvider,
  executeMultiAccountMiotCommand,
  makeMiAccount,
  refreshMiAccountsConcurrently,
} from "../src/core/miAccountsStore.js";
import {
  MiCloudClient,
  MiCloudError,
  MiotSpecResolver,
  formatHTTP426DiagnosticLog,
  type HttpRequest,
  type HttpResponse,
  type HttpTransport,
  type MiSession,
  type MiotDeviceSpec,
} from "../src/core/miCloudClient.js";
import { MiCloudRateLimiter, miCloudRateLimiter } from "../src/core/miCloud/rateLimiter.js";
import { MiCloudCrypto } from "../src/core/miCloudCrypto.js";
import {
  clearPersistedMiSessionExpired,
  isPersistedMiSessionExpired,
} from "../src/core/pollingPolicy.js";
import { CredentialVault, type SecureInvoke } from "../src/core/secureStore.js";
import type { SmartDevice } from "../src/core/models.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { refreshDevices } from "../src/ui/cloudRefresh.js";
import {
  DUAL_SOURCE_ENABLED_STORAGE_KEY,
  DualSourceCoordinator,
} from "../src/core/dualSourceProvider.js";
import { writeMiAccountSelectionMutation } from "../src/core/miAccountControl.js";
import { resolveConnectionStatus } from "../src/ui/connectionStatus.js";
import { renderConnectionsAndDiagSection, setMiAccountEnabledOnHost } from "../src/ui/connectionsAndDiagView.js";
import { closeTestWindow, installCssEscape, mountTestWindow } from "./uiHarness.js";

const SSECURITY = "AQIDBAUGBwgJCgsMDQ4PEA==";
const FUTURE_EXPIRES_MS = 2_000_000_000_000;

const SESSION_A: MiSession = {
  userId: "10010001",
  cUserId: "c-1001",
  ssecurity: SSECURITY,
  serviceToken: "synthetic-token-a",
  passToken: "",
  region: "cn",
  expiresAt: FUTURE_EXPIRES_MS,
};

const SESSION_B: MiSession = {
  userId: "20020002",
  cUserId: "c-2002",
  ssecurity: SSECURITY,
  serviceToken: "synthetic-token-b",
  passToken: "",
  region: "sg",
  expiresAt: FUTURE_EXPIRES_MS,
};

const LIGHT_SPEC: MiotDeviceSpec = {
  type: "urn:miot-spec-v2:device:light:0000A001:unit-light:1",
  services: [
    {
      iid: 2,
      type: "urn:miot-spec-v2:service:light:00007802:unit-light:1",
      properties: [
        {
          iid: 1,
          type: "urn:miot-spec-v2:property:on:00000006:unit-light:1",
          format: "bool",
          access: ["read", "write"],
        },
      ],
      actions: [],
    },
  ],
};

function apiPath(url: string): string {
  const pathname = new URL(url).pathname;
  return pathname.startsWith("/app") ? pathname.slice("/app".length) : pathname;
}

function encryptedOk(req: HttpRequest, result: unknown): HttpResponse {
  const fields = new URLSearchParams(req.body ?? "");
  const nonce = fields.get("_nonce") ?? "";
  const signed = MiCloudCrypto.signedNonce(SSECURITY, nonce);
  const cipher = MiCloudCrypto.encrypt(JSON.stringify({ code: 0, message: "ok", result }), signed);
  return { status: 200, headers: {}, body: cipher };
}

function makeVault(): { vault: CredentialVault; data: Map<string, string> } {
  const data = new Map<string, string>();
  const invoke: SecureInvoke = async <T>(cmd: string, args: Record<string, unknown>): Promise<T | null> => {
    const name = String(args["name"] ?? "");
    if (cmd === "secure_store_get") return (data.get(name) ?? null) as unknown as T | null;
    if (cmd === "secure_store_set") {
      data.set(name, String(args["value"] ?? ""));
      return null;
    }
    if (cmd === "secure_store_delete") {
      data.delete(name);
      return null;
    }
    if (cmd === "secure_store_list_mi_account_slots") {
      const slots = [...data.keys()]
        .filter((k) => k.startsWith("mi_session_"))
        .map((k) => k.slice("mi_session_".length));
      return slots as unknown as T;
    }
    return null;
  };
  return { vault: new CredentialVault(invoke), data };
}

function makeSpecResolver(): MiotSpecResolver {
  return new MiotSpecResolver(async (req) => {
    if (req.url.includes("/instances?")) {
      return {
        status: 200,
        headers: {},
        body: JSON.stringify({ instances: [{ model: "yeelink.light.ceiling22", type: LIGHT_SPEC.type }] }),
      };
    }
    if (req.url.includes("/instance?")) {
      return { status: 200, headers: {}, body: JSON.stringify(LIGHT_SPEC) };
    }
    return { status: 404, headers: {}, body: "" };
  });
}

let dom: Window;
let app: MenuMijiaWindowsApp | null = null;

beforeEach(async () => {
  dom = mountTestWindow({ stubInterval: true });
  installCssEscape();
  localStorage.clear();
  clearPersistedMiSessionExpired(localStorage);
  await miCloudRateLimiter.clear();
  setLanguage("zh-Hans");
});

function createTestApp(
  root: HTMLElement,
  options: {
    transport: HttpTransport;
    vault?: CredentialVault;
    store?: MiAccountsStore;
  },
): MenuMijiaWindowsApp {
  const instance = new MenuMijiaWindowsApp(root);
  (instance as unknown as { transport: HttpTransport }).transport = options.transport;
  (instance as unknown as { specResolver: MiotSpecResolver }).specResolver = makeSpecResolver();
  if (options.vault) {
    (instance as unknown as { credentialVault: CredentialVault }).credentialVault = options.vault;
  }
  if (options.store) {
    instance.miAccountsStore = options.store;
  }
  return instance;
}

afterEach(async () => {
  app?.dispose();
  app = null;
  setLanguage("zh-Hans");
  await closeTestWindow(dom);
});

describe("MiCloud HTTP 426 non-destructive handling (#625)", () => {
  it("a+b) 426 on reads surfaces re-login hint without rejecting session or stopping silent polls, and self-heals on 200", async () => {
    const { vault, data } = makeVault();
    const store = new MiAccountsStore(vault, localStorage);
    await store.upsertAccount(SESSION_A);
    const storedBefore = data.get("mi_session");
    assert.ok(storedBefore);

    let mode: 426 | 200 = 426;
    let pollCalls = 0;
    const transport: HttpTransport = async (req) => {
      pollCalls += 1;
      if (mode === 426) {
        return { status: 426, headers: {}, body: JSON.stringify({ code: 426, message: "secret gateway detail" }) };
      }
      const path = apiPath(req.url);
      if (path.includes("homeroom/")) {
        return encryptedOk(req, { homelist: [{ id: "h1", name: "测试家", roomlist: [{ id: "r1", name: "书房", dids: ["123"] }] }] });
      }
      if (path.includes("device_list")) {
        return encryptedOk(req, { list: [{ did: "123", name: "书房灯", model: "yeelink.light.ceiling22", isOnline: true }] });
      }
      if (path.includes("miotspec/prop/get")) {
        return encryptedOk(req, [{ did: "123", siid: 2, piid: 1, code: 0, value: true }]);
      }
      return encryptedOk(req, []);
    };

    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "xiaomiCloud",
        hasCompletedOnboarding: true,
        interfaceLanguage: "zh-Hans",
        miCloudRegion: "cn",
      }),
    );
    const root = document.querySelector<HTMLElement>("#app")!;
    app = createTestApp(root, { transport, vault, store });
    app.settings.miSession = { ...SESSION_A };
    app.activeSheet = "none";

    // Silent poll gets 426
    await refreshDevices(app, true);

    // Re-login hint & action present on panel status, empty-panel diagnosis, and settings row
    const statusAt426 = resolveConnectionStatus(app);
    assert.equal(statusAt426.action?.kind, "qr");
    assert.match(statusAt426.text, /HTTP 426/);
    assert.equal(app.emptyPanelDiagnosis(), "sessionReauthRequired");
    const settingsHtml = renderConnectionsAndDiagSection({
      settings: app.settings,
      devices: app.devices,
      host: app,
    });
    assert.match(settingsHtml, /HTTP 426/);
    assert.match(settingsHtml, /data-mi-account-rescan=/);
    assert.match(settingsHtml, /data-mi-account-status="reauthRequired"/);

    // Non-destructive: stored session byte-identical, no rejection persisted, no auto QR, no silent toast
    assert.equal(data.get("mi_session"), storedBefore);
    assert.equal(isPersistedMiSessionExpired(SESSION_A, localStorage), false);
    assert.equal(app.miSessionExpired, false);
    assert.equal(app.activeSheet, "none");
    assert.equal(app.replyBanner, null);

    // Polling still runs on silent refresh and self-heals on 200
    const callsBeforeHeal = pollCalls;
    mode = 200;
    await refreshDevices(app, true);
    assert.ok(pollCalls > callsBeforeHeal, "silent poll must still run after 426");
    assert.equal(app.devices.length, 1);
    const healedStatus = resolveConnectionStatus(app);
    assert.equal(healedStatus.tone, "online");
    assert.equal(healedStatus.action, null);
    assert.equal(app.emptyPanelDiagnosis(), null);
    assert.equal(data.get("mi_session"), storedBefore);

    // Cached devices stay visible if 426 returns after a healthy sync, and clear again on 200
    mode = 426;
    await refreshDevices(app, true);
    assert.equal(app.devices.length, 1, "cached devices must stay visible on 426");
    assert.equal(resolveConnectionStatus(app).action?.kind, "qr");
    assert.equal(app.miSessionExpired, false);
    assert.equal(app.replyBanner, null);
    mode = 200;
    await refreshDevices(app, true);
    assert.equal(resolveConnectionStatus(app).tone, "online");
    assert.equal(resolveConnectionStatus(app).action, null);
  });

  it("c) two accounts where only one gets 426 flags only that account and keeps the other account healthy", async () => {
    const accA = makeMiAccount(SESSION_A);
    const accB = makeMiAccount(SESSION_B);
    const transport: HttpTransport = async (req) => {
      const cookie = req.headers?.["Cookie"] ?? "";
      if (cookie.includes(`userId=${SESSION_A.userId}`)) {
        return { status: 426, headers: {}, body: JSON.stringify({ code: 426, message: "secret-a" }) };
      }
      const path = apiPath(req.url);
      if (path.includes("homeroom/")) {
        return encryptedOk(req, { homelist: [{ id: "h2", name: "海外家", roomlist: [{ id: "r2", name: "卧室", dids: ["456"] }] }] });
      }
      if (path.includes("device_list")) {
        return encryptedOk(req, { list: [{ did: "456", name: "卧室灯", model: "yeelink.light.ceiling22", isOnline: true }] });
      }
      if (path.includes("miotspec/prop/get")) {
        return encryptedOk(req, [{ did: "456", siid: 2, piid: 1, code: 0, value: true }]);
      }
      return encryptedOk(req, []);
    };

    const { merged, children } = await refreshMiAccountsConcurrently({
      accounts: [accA, accB],
      transport,
      specResolver: makeSpecResolver(),
      silent: true,
      storage: localStorage,
    });

    const statusA = children[accA.id]?.status;
    assert.equal(statusA?.kind, "disconnected");
    assert.match(statusA?.kind === "disconnected" ? statusA.reason : "", /HTTP 426/);
    assert.equal(children[accA.id]?.tokenStatus.kind, "valid");
    assert.equal(children[accB.id]?.status.kind, "connected");
    assert.equal(children[accB.id]?.tokenStatus.kind, "valid");
    assert.equal(merged.aggregateStatus.kind, "connected");
    assert.equal(isPersistedMiSessionExpired(SESSION_A, localStorage), false);
    assert.equal(isPersistedMiSessionExpired(SESSION_B, localStorage), false);

    // Settings UI flags only account A with rescan button, while account B stays valid
    const root = document.querySelector<HTMLElement>("#app")!;
    app = createTestApp(root, { transport });
    app.settings.connectionMode = "xiaomiCloud";
    app.settings.miSession = { ...SESSION_A };
    app.miAccountsOverride = [accA, accB];
    app.multiAccountState = { accounts: [accA, accB], merged, children };
    app.miLoginRefusedAccountIds.add(accA.id);

    const multiStatus = resolveConnectionStatus(app);
    assert.equal(multiStatus.tone, "degraded");
    assert.equal(multiStatus.action?.kind, "qr");
    assert.match(multiStatus.text, /HTTP 426/);

    const html = renderConnectionsAndDiagSection({
      settings: app.settings,
      devices: merged.home.devices,
      host: app,
    });
    const hostDiv = document.createElement("div");
    hostDiv.innerHTML = html;
    const cardA = hostDiv.querySelector(`[data-mi-account-card="${accA.id}"]`);
    const cardB = hostDiv.querySelector(`[data-mi-account-card="${accB.id}"]`);
    assert.ok(cardA?.querySelector(`[data-mi-account-rescan="${accA.id}"]`), "account A offers rescan");
    assert.match(cardA?.textContent ?? "", /HTTP 426/);
    assert.equal(cardB?.querySelector(`[data-mi-account-rescan="${accB.id}"]`), null, "healthy account B not flagged");
    assert.equal(cardB?.querySelector("[data-mi-account-status]")?.getAttribute("data-mi-account-status"), "valid");
  });

  it("d) write 426 fails with the re-login message in exactly one send and never triggers session rejection", async () => {
    let sends = 0;
    const transport: HttpTransport = async () => {
      sends += 1;
      return { status: 426, headers: {}, body: JSON.stringify({ code: 426, message: "secret-write" }) };
    };
    const client = new MiCloudClient(SESSION_A, transport, new MiCloudRateLimiter());

    let caught: unknown = null;
    try {
      await client.setProps([{ did: "123", siid: 2, piid: 1, value: true }]);
    } catch (error) {
      caught = error;
    }

    assert.equal(sends, 1, "must make exactly one write send");
    assert.ok(caught instanceof MiCloudError);
    assert.equal(caught.kind, "http");
    assert.equal(caught.code, 426);
    assert.equal(adapterErrorCode(caught), "unknown");
    assert.notEqual(classifyControlFailure(caught)?.kind, "sessionExpired");

    setLanguage("zh-Hans");
    const zhMsg = controlFailureUserMessage(caught, { deviceName: "台灯", isDeviceOnline: false }) ?? "";
    assert.match(zhMsg, /HTTP 426/);
    assert.match(zhMsg, /重新扫码/);

    setLanguage("en");
    const enMsg = controlFailureUserMessage(caught, { deviceName: "Desk Lamp", isDeviceOnline: false }) ?? "";
    assert.match(enMsg, /HTTP 426/);
    assert.match(enMsg, /scan again/i);
    setLanguage("zh-Hans");

    // Multi-account command paths also do not reject or convert 426 to sessionExpired via sawExpired
    let multiSends = 0;
    const accA = makeMiAccount(SESSION_A);
    const accB = makeMiAccount(SESSION_B);
    const device: SmartDevice = {
      id: "123",
      name: "台灯",
      roomId: "r1",
      roomName: "书房",
      model: "yeelink.light.ceiling22",
      isOnline: true,
      kind: {
        kind: "light",
        entityId: "miot:123:2",
        isOn: false,
        brightnessPercent: null,
        colorTempKelvin: null,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      },
    };
    const multiTransport: HttpTransport = async () => {
      multiSends += 1;
      return { status: 426, headers: {}, body: "" };
    };
    await assert.rejects(
      () =>
        executeMultiAccountMiotCommand(
          { kind: "setLightPower", entityId: "miot:123:2", isOn: true },
          {
            accounts: [accA, accB],
            deviceOwners: { "123": [accA.id, accB.id] },
            specsByModel: { "yeelink.light.ceiling22": LIGHT_SPEC },
            devices: [device],
            transport: multiTransport,
            storage: localStorage,
          },
        ),
      (err: unknown) => err instanceof MiCloudError && err.kind === "http" && err.code === 426,
    );
    assert.equal(multiSends, 1);
    assert.equal(isPersistedMiSessionExpired(SESSION_A, localStorage), false);

    let providerSends = 0;
    const multiProvider = new MultiAccountMiCloudProvider({
      accounts: [accA, accB],
      deviceOwners: { "123": [accA.id, accB.id] },
      specsByModel: { "yeelink.light.ceiling22": LIGHT_SPEC },
      devices: [device],
      specResolver: makeSpecResolver(),
      deviceForEntity: () => device,
      transport: async () => {
        providerSends += 1;
        return { status: 426, headers: {}, body: "" };
      },
      storage: localStorage,
    });
    await assert.rejects(
      () => multiProvider.execute({ kind: "setLightPower", entityId: "miot:123:2", isOn: true }),
      (err: unknown) => err instanceof MiCloudError && err.kind === "http" && err.code === 426,
    );
    assert.equal(providerSends, 1);
    assert.equal(isPersistedMiSessionExpired(SESSION_A, localStorage), false);
  });

  it("e) 401/403 still reject session, 429 still rate limits, and 400/404/500 get no re-login hint", async () => {
    assert.throws(
      () => MiCloudClient.decodeResponse("", 401, ""),
      (err: unknown) => err instanceof MiCloudError && err.kind === "sessionExpired",
    );
    assert.throws(
      () => MiCloudClient.decodeResponse("", 403, ""),
      (err: unknown) => err instanceof MiCloudError && err.kind === "sessionExpired",
    );

    const limiter = new MiCloudRateLimiter(() => 10_000, () => 1_800_000_000_000, () => 1);
    const client429 = new MiCloudClient(
      SESSION_A,
      async () => ({ status: 429, headers: { "Retry-After": "120" }, body: "" }),
      limiter,
    );
    await assert.rejects(
      () => client429.request("v2/home/device_list_page", {}),
      (err: unknown) => err instanceof MiCloudError && err.kind === "http" && err.code === 429,
    );
    assert.ok(client429.readCooldownMs >= 120_000);

    const accA = makeMiAccount(SESSION_A);
    const accB = makeMiAccount(SESSION_B);
    for (const code of [400, 404, 500]) {
      localStorage.clear();
      const transportErr: HttpTransport = async () => ({ status: code, headers: {}, body: "" });
      const root = document.querySelector<HTMLElement>("#app")!;
      const errApp = createTestApp(root, { transport: transportErr });
      errApp.settings.connectionMode = "xiaomiCloud";
      errApp.settings.miSession = { ...SESSION_A };
      await refreshDevices(errApp, true);

      const status = resolveConnectionStatus(errApp);
      assert.notEqual(status.action?.kind, "qr", `HTTP ${code} must not offer qr action`);
      assert.doesNotMatch(status.text, /HTTP 426/, `HTTP ${code} must not show 426 footer copy`);
      assert.equal(errApp.emptyPanelDiagnosis(), "syncFailed", `HTTP ${code} stays syncFailed`);
      errApp.dispose();

      // Settings row keeps main's rescan button for any disconnected enabled account, absent for healthy ones,
      // while never showing 426 copy or reauthRequired status for 400/404/500.
      const multiTransport: HttpTransport = async (req) => {
        const cookie = req.headers?.["Cookie"] ?? "";
        if (cookie.includes(`userId=${SESSION_A.userId}`)) {
          return { status: code, headers: {}, body: "" };
        }
        const path = apiPath(req.url);
        if (path.includes("homeroom/")) {
          return encryptedOk(req, { homelist: [{ id: "h2", name: "海外家", roomlist: [{ id: "r2", name: "卧室", dids: ["456"] }] }] });
        }
        if (path.includes("device_list")) {
          return encryptedOk(req, { list: [{ did: "456", name: "卧室灯", model: "yeelink.light.ceiling22", isOnline: true }] });
        }
        if (path.includes("miotspec/prop/get")) {
          return encryptedOk(req, [{ did: "456", siid: 2, piid: 1, code: 0, value: true }]);
        }
        return encryptedOk(req, []);
      };
      const multiApp = createTestApp(root, { transport: multiTransport });
      multiApp.settings.connectionMode = "xiaomiCloud";
      multiApp.settings.miSession = { ...SESSION_A };
      multiApp.miAccountsOverride = [accA, accB];
      await refreshDevices(multiApp, true);

      const multiStatus = resolveConnectionStatus(multiApp);
      assert.notEqual(multiStatus.action?.kind, "qr", `multi HTTP ${code} must not offer qr action`);
      assert.doesNotMatch(multiStatus.text, /HTTP 426/, `multi HTTP ${code} must not show 426 footer copy`);
      const settingsHtml = renderConnectionsAndDiagSection({
        settings: multiApp.settings,
        devices: multiApp.devices,
        host: multiApp,
      });
      const hostDiv = document.createElement("div");
      hostDiv.innerHTML = settingsHtml;
      const cardA = hostDiv.querySelector(`[data-mi-account-card="${accA.id}"]`);
      const cardB = hostDiv.querySelector(`[data-mi-account-card="${accB.id}"]`);
      assert.ok(
        cardA?.querySelector(`[data-mi-account-rescan="${accA.id}"]`),
        `HTTP ${code} on enabled account must show rescan button`,
      );
      assert.equal(
        cardA?.querySelector("[data-mi-account-status]")?.getAttribute("data-mi-account-status"),
        "disconnected",
        `HTTP ${code} must stay disconnected, not reauthRequired`,
      );
      assert.equal(
        cardB?.querySelector(`[data-mi-account-rescan="${accB.id}"]`),
        null,
        `healthy account must not show rescan button alongside HTTP ${code}`,
      );
      assert.doesNotMatch(settingsHtml, /HTTP 426|reauthRequired/, `HTTP ${code} must not emit 426 copy or reauthRequired`);
      multiApp.dispose();
    }
  });

  it("f) fallback endpoints are still tried after HTTP 426 (including JSON body with non-zero code)", async () => {
    const roomPaths: string[] = [];
    const roomClient = new MiCloudClient(
      SESSION_A,
      async (req) => {
        const path = apiPath(req.url);
        roomPaths.push(path);
        if (path === "/v2/homeroom/gethome_merged") {
          return { status: 426, headers: {}, body: JSON.stringify({ code: -1, message: "upgrade required" }) };
        }
        return encryptedOk(req, { homelist: [{ id: "h1", name: "测试家", roomlist: [{ id: "r1", name: "书房", dids: ["123"] }] }] });
      },
      new MiCloudRateLimiter(),
    );
    const rooms = await roomClient.homeRooms();
    assert.equal(rooms.length, 1);
    assert.deepEqual(roomPaths, ["/v2/homeroom/gethome_merged", "/v2/homeroom/gethome"]);

    const devPaths: string[] = [];
    const devClient = new MiCloudClient(
      SESSION_A,
      async (req) => {
        const path = apiPath(req.url);
        devPaths.push(path);
        if (path === "/v2/home/device_list_page") {
          return { status: 426, headers: {}, body: JSON.stringify({ code: 3, message: "auth err" }) };
        }
        return encryptedOk(req, { list: [{ did: "123", name: "书房灯", model: "yeelink.light.ceiling22", isOnline: true }] });
      },
      new MiCloudRateLimiter(),
    );
    const devs = await devClient.deviceList();
    assert.deepEqual(devs.map((d) => d.did), ["123"]);
    assert.deepEqual(devPaths, ["/v2/home/device_list_page", "/home/device_list"]);
  });

  it("g) HTTP 426 diagnostic log records only status + numeric code or byte length and fires once per transition", async () => {
    const secret = "SUPER_SECRET_TOKEN_AND_BODY_10010001";
    const jsonNumeric = JSON.stringify({ code: -426, message: secret });
    const numericLine = formatHTTP426DiagnosticLog(426, jsonNumeric);
    assert.equal(numericLine, "Mi cloud HTTP 426 (code=-426)");
    assert.ok(!numericLine.includes(secret));

    const jsonStringCode = JSON.stringify({ code: "426", message: secret });
    const stringLine = formatHTTP426DiagnosticLog(426, jsonStringCode);
    assert.equal(stringLine, `Mi cloud HTTP 426 (bytes=${new TextEncoder().encode(jsonStringCode).byteLength})`);
    assert.ok(!stringLine.includes(secret));

    const jsonBoolCode = JSON.stringify({ code: true, message: secret });
    assert.equal(
      formatHTTP426DiagnosticLog(426, jsonBoolCode),
      `Mi cloud HTTP 426 (bytes=${new TextEncoder().encode(jsonBoolCode).byteLength})`,
    );

    const jsonArray = JSON.stringify([426, secret]);
    assert.equal(
      formatHTTP426DiagnosticLog(426, jsonArray),
      `Mi cloud HTTP 426 (bytes=${new TextEncoder().encode(jsonArray).byteLength})`,
    );

    const utf8Body = `<html>中文:${secret}</html>`;
    const utf8Line = formatHTTP426DiagnosticLog(426, utf8Body);
    assert.equal(utf8Line, `Mi cloud HTTP 426 (bytes=${new TextEncoder().encode(utf8Body).byteLength})`);
    assert.ok(!utf8Line.includes(secret));
    assert.ok(!utf8Line.includes("中文"));

    assert.equal(formatHTTP426DiagnosticLog(426, ""), "Mi cloud HTTP 426 (bytes=0)");

    // Live transition check: 4 endpoints + repeated polls log ONCE; 200 resets the latch.
    let mode: 426 | 200 = 426;
    const logged: string[] = [];
    const limiter = new MiCloudRateLimiter();
    const transport: HttpTransport = async (req) => {
      if (mode === 426) {
        return { status: 426, headers: {}, body: JSON.stringify({ code: 99, message: secret }) };
      }
      return encryptedOk(req, { list: [] });
    };
    const makeClient = () => new MiCloudClient(SESSION_A, transport, limiter, (line) => logged.push(line));

    for (const endpoint of [
      "v2/homeroom/gethome_merged",
      "v2/homeroom/gethome",
      "v2/home/device_list_page",
      "home/device_list",
    ]) {
      await assert.rejects(
        () => makeClient().request(endpoint, {}),
        (err: unknown) => err instanceof MiCloudError && err.kind === "http" && err.code === 426,
      );
    }
    assert.deepEqual(logged, ["Mi cloud HTTP 426 (code=99)"]);
    assert.ok(!logged[0]!.includes(secret));
    assert.ok(!logged[0]!.includes(SESSION_A.userId));
    assert.ok(!logged[0]!.includes(SESSION_A.serviceToken));
    assert.ok(!logged[0]!.includes("gethome"));

    // First 200 clears the latch; a subsequent outage logs once again.
    mode = 200;
    await makeClient().request("v2/home/device_list_page", {});
    mode = 426;
    await assert.rejects(() => makeClient().request("v2/home/device_list_page", {}));
    await assert.rejects(() => makeClient().request("home/device_list", {}));
    assert.deepEqual(logged, [
      "Mi cloud HTTP 426 (code=99)",
      "Mi cloud HTTP 426 (code=99)",
    ]);
  });

  it("dual-source keeps Home Assistant online while Xiaomi Cloud reports HTTP 426 with qr action", async () => {
    const accA = makeMiAccount(SESSION_A);
    const root = document.querySelector<HTMLElement>("#app")!;
    localStorage.setItem(DUAL_SOURCE_ENABLED_STORAGE_KEY, "1");
    app = createTestApp(root, {
      transport: async () => ({ status: 426, headers: {}, body: "" }),
    });
    app.settings.connectionMode = "xiaomiCloud";
    app.settings.haBaseURL = "http://192.168.1.50:8123";
    app.settings.haToken = "synthetic-ha-token";
    app.settings.miSession = { ...SESSION_A };
    app.settings.dualSourceEnabled = true;
    app.dualSourceEnabledOverride = true;
    app.miAccountsOverride = [accA];

    const coordinator = new DualSourceCoordinator();
    await coordinator.refreshParallel({
      fetchHA: async () => ({
        home: { rooms: [], devices: [], environmentReadings: [], scenes: [] },
        identities: {},
      }),
      fetchMi: async () => {
        throw new Error("米家云拒绝了当前登录 (HTTP 426)，请重新扫码登录");
      },
    });
    app.dualSourceCoordinator = coordinator;
    app.miLoginRefusedAccountIds.add(accA.id);

    const status = resolveConnectionStatus(app);
    assert.equal(status.tone, "degraded");
    assert.equal(status.action?.kind, "qr");
    assert.match(status.text, /HTTP 426/);
    assert.equal(status.sources.find((s) => s.id === "ha")?.badge, "online");
    assert.equal(status.sources.find((s) => s.id === "mi")?.badge, "reauth");
    assert.equal(app.miSessionExpired, false);
  });

  it("dual-source catch preserves prior multiAccountState and checks enabled accounts before syncing 426", async () => {
    const accA = makeMiAccount(SESSION_A);
    const root = document.querySelector<HTMLElement>("#app")!;
    localStorage.setItem(DUAL_SOURCE_ENABLED_STORAGE_KEY, "1");
    app = createTestApp(root, {
      transport: async () => ({ status: 426, headers: {}, body: "" }),
    });
    app.settings.connectionMode = "xiaomiCloud";
    app.settings.haBaseURL = "http://192.168.1.50:8123";
    app.settings.haToken = "synthetic-ha-token";
    app.settings.miSession = { ...SESSION_A };
    app.settings.dualSourceEnabled = true;
    app.dualSourceEnabledOverride = true;
    app.miAccountsOverride = [accA];
    app.haInvokeOverride = (async () => {
      throw new Error("HA offline");
    }) as typeof app.haInvokeOverride;

    const priorMultiState: NonNullable<typeof app.multiAccountState> = {
      accounts: [accA],
      children: {},
      merged: {
        home: {
          rooms: [],
          devices: [],
          environmentReadings: [],
          scenes: [{ id: "scene-1", name: "晚安", entityId: "scene.goodnight", accountId: accA.id }],
        },
        homes: [],
        lightGroupOwners: new Map(),
        deviceOwners: { "123": [accA.id] },
        specsByModel: {},
        rawDevicesByAccount: {},
        allDevicesByAccount: {},
        allRoomsByAccount: {},
        staleDeviceIds: new Set(),
        accountStatuses: { [accA.id]: { kind: "connected" } },
        accountTokenStatuses: { [accA.id]: { kind: "valid" } },
        aggregateStatus: { kind: "connected" },
        resetSelectedHome: false,
      },
    };
    app.multiAccountState = priorMultiState;

    await refreshDevices(app, true);

    assert.equal(app.multiAccountState, priorMultiState, "catch must not overwrite multiAccountState");
    assert.equal(app.miLoginRefusedAccountIds.has(accA.id), true, "catch syncs 426 flag when enabled accounts match");

    // If the enabled account set changed before catch runs, do not sync stale 426 flags.
    app.miLoginRefusedAccountIds.clear();
    const coordinator = new DualSourceCoordinator();
    coordinator.refreshParallel = async (options) => {
      await options.fetchMi().catch(() => {});
      writeMiAccountSelectionMutation({
        mutate: (prev) => ({ ...prev, disabledAccountIds: [accA.id] }),
      });
      throw new Error("Both Home Assistant and Xiaomi Cloud failed");
    };
    app.dualSourceCoordinator = coordinator;
    await refreshDevices(app, true);

    assert.equal(app.multiAccountState, priorMultiState, "catch still preserves multiAccountState");
    assert.equal(app.miLoginRefusedAccountIds.has(accA.id), false, "catch skips 426 sync when enabled accounts changed");
  });

  it("disabling a 426 account while a sibling account is healthy clears 426 from footer before next refresh", async () => {
    const accA = makeMiAccount(SESSION_A);
    const accB = makeMiAccount(SESSION_B);
    const transport: HttpTransport = async (req) => {
      const cookie = req.headers?.["Cookie"] ?? "";
      if (cookie.includes(`userId=${SESSION_A.userId}`)) {
        return { status: 426, headers: {}, body: "" };
      }
      const path = apiPath(req.url);
      if (path.includes("homeroom/")) {
        return encryptedOk(req, { homelist: [{ id: "h2", name: "海外家", roomlist: [{ id: "r2", name: "卧室", dids: ["456"] }] }] });
      }
      if (path.includes("device_list")) {
        return encryptedOk(req, { list: [{ did: "456", name: "卧室灯", model: "yeelink.light.ceiling22", isOnline: true }] });
      }
      if (path.includes("miotspec/prop/get")) {
        return encryptedOk(req, [{ did: "456", siid: 2, piid: 1, code: 0, value: true }]);
      }
      return encryptedOk(req, []);
    };

    const root = document.querySelector<HTMLElement>("#app")!;
    app = createTestApp(root, { transport });
    app.settings.connectionMode = "xiaomiCloud";
    app.settings.miSession = { ...SESSION_A };
    app.miAccountsOverride = [accA, accB];

    await refreshDevices(app, true);
    const beforeDisable = resolveConnectionStatus(app);
    assert.equal(beforeDisable.tone, "degraded");
    assert.equal(beforeDisable.action?.kind, "qr");
    assert.match(beforeDisable.text, /HTTP 426/);

    // Disable A without triggering a subsequent refresh; in-memory 426 set still contains accA.id.
    const outcome = await setMiAccountEnabledOnHost(app, accA.id, false);
    assert.equal(outcome.status, "applied");
    assert.equal(app.miLoginRefusedAccountIds.has(accA.id), true);

    const afterDisable = resolveConnectionStatus(app);
    assert.equal(afterDisable.tone, "online");
    assert.equal(afterDisable.action, null);
    assert.doesNotMatch(afterDisable.text, /HTTP 426/);

    // Even with a stale merged status and stale dual-source cloud 426 status, disabling A leaves no 426 in footer.
    const staleMerged = app.multiAccountState!.merged!;
    app.multiAccountState = {
      ...app.multiAccountState!,
      merged: {
        ...staleMerged,
        accountStatuses: {
          [accA.id]: { kind: "disconnected", reason: "米家云拒绝了当前登录 (HTTP 426)，请重新扫码登录" },
          [accB.id]: { kind: "connected" },
        },
      },
    };
    const withStaleMerged = resolveConnectionStatus(app);
    assert.notEqual(withStaleMerged.action?.kind, "qr");
    assert.doesNotMatch(withStaleMerged.text, /HTTP 426/);

    localStorage.setItem(DUAL_SOURCE_ENABLED_STORAGE_KEY, "1");
    app.settings.haBaseURL = "http://192.168.1.50:8123";
    app.settings.haToken = "synthetic-ha-token";
    app.settings.dualSourceEnabled = true;
    app.dualSourceEnabledOverride = true;
    const coordinator = new DualSourceCoordinator();
    await coordinator.refreshParallel({
      fetchHA: async () => ({
        home: { rooms: [], devices: [], environmentReadings: [], scenes: [] },
        identities: {},
      }),
      fetchMi: async () => {
        throw new Error("米家云拒绝了当前登录 (HTTP 426)，请重新扫码登录");
      },
    });
    app.dualSourceCoordinator = coordinator;
    const dualAfterDisable = resolveConnectionStatus(app);
    assert.notEqual(dualAfterDisable.action?.kind, "qr");
    assert.doesNotMatch(dualAfterDisable.text, /HTTP 426/);
    assert.notEqual(dualAfterDisable.sources.find((s) => s.id === "mi")?.badge, "reauth");
  });
});
