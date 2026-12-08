import { HomeAssistantClient, HomeAssistantSynthesizer, haServiceCall, homeAssistantCommand, homeAssistantIdentity, parseCachedHAHome } from "../src/core/homeAssistant.js";
import { SIMP_CHARS, TRAD_CHARS } from "../src/core/assistant/chineseIntentTables.js";
import { deviceCategory, isSwitchedLightDevice } from "../src/core/assistant/deviceCategory.js";
import {
  SWITCH_LIGHT_MARKS_STORAGE_KEY,
  isSwitchMarkedAsLight,
  markSwitchAsLight,
  setSwitchLightMarkStorage,
  switchLightMarkIds,
  unmarkSwitchAsLight,
} from "../src/core/switchLightMarks.js";
import { setLanguage } from "../src/core/i18n.js";
import {
  CLOUD_REFRESH_HIDDEN_MS,
  CLOUD_REFRESH_VISIBLE_MS,
  cloudRefreshDue,
} from "../src/core/pollingPolicy.js";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { describe, it } from "node:test";
import {
  LocalIntentParser,
  ManualControlPolicy,
  ModelActionPolicy,
  UserHabitMemory,
  assistantDeviceCategory,
  endpointAllowsSendingSecrets,
  isLocalNetworkEndpoint,
  isLocalNetworkURL,
  IntentValidator,
  matchFanSpeed,
  parseAssistantEndpoint,
  partitionHabitReceipt,
} from "../src/core/assistant.js";
import {
  MI_CLOUD_REGIONS,
  MiAccountLogin,
  MiCloudClient,
  MiotCommandMapper,
  MiotSpecResolver,
  MiotSynthesizer,
  isMainsBreaker,
  inferFallbackSpec,
  maskedMiUserId,
  miApiBaseURL,
  miCloudRegionLabel,
  normalizeMiCloudRegion,
  parseMiotDeviceSpec,
  parseMiotInstanceIndex,
  type MiotDeviceSpec,
} from "../src/core/miCloudClient.js";
import type { FacetControl, FacetKind } from "../src/core/models.js";
import { isFallbackSpec, miotShortName } from "../src/core/miCloud/spec.js";
import { inverseCommands } from "../src/core/commandEffects.js";
import {
  checkForUpdate,
  compareVersions,
  isNewerVersion,
  parseLatestRelease,
  parseUpdateState,
  serializeUpdateState,
  updateCheckDayKey,
} from "../src/core/updateChecker.js";
import { MiCloudCrypto } from "../src/core/miCloudCrypto.js";
import {
  CredentialVault,
  credentialsFromSettings,
  parseMiSession,
  sanitizeSettingsForStorage,
  serializeMiSession,
  sessionWithoutPassToken,
} from "../src/core/secureStore.js";
import {
  allOffTargets,
  canConfigureAllOff,
  joinsAllOff,
  joinsAllOffByDefault,
  type DeviceCommand,
  type DeviceIntent,
  deviceReadout,
  hasDetailDrawer,
  isActiveDevice,
  isDeviceActiveOn,
  readMiotPower,
  deviceStatusSummary,
  type CoverSpec,
  type SmartDevice,
} from "../src/core/models.js";
import { applyCommand } from "../src/ui/commandDispatch.js";
import { executeSingleCommand } from "../src/ui/intentExecution.js";
import { SourceEpoch } from "../src/ui/sourceEpoch.js";
import type { MenuMijiaWindowsApp } from "../src/ui/app.js";

const Vectors = {
  ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
  nonce: "oLHC0+T1BhcBuoFA",
  signedNonce: "stUjEBQF1H9IaiRGtgWr8jmxbmJs3Xg11OVxJJfJqUI=",
  path: "/home/device_list",
  data: '{"getVirtualModel":true,"getHuamiDevices":1}',
  rc4HashPlain: "+wnR7pbXbANBJTdJEKPTx32/8jc=",
  encData: "zQrgJvr34Xp4b97kO7lmB2GNcU1GhZGWLZUbXNz8fHxrLnNVOUaIiX1/Sl4=",
  encRc4Hash: "nV/pEbnR6lBuW/HKPIJmKEjkG21Mw8aVN5gdFQ==",
  signature: "p4PJO1KloBVLQOZqU31Nl4ZPq4s=",
  respPlain:
    '{"code":0,"message":"ok","result":{"list":[{"did":"123","name":"灯","model":"yeelink.light.ceiling22","isOnline":true}]}}',
  respCipher:
    "zQrkLOrEqjI8Np3lE6VxA2rKaQMWn5+YI9AMTef8cWUgUG0BPEyejn1/IFij2TGz+h6YR3qdIdDNGAZ38HVVeV7I/xFX7t70RZzHM/zsDtMelQgGK0XRgzlsFk4++2JAP/M/aXlqdpyZpKwhzYQ/MJ7bXSF2VIsJkgg=",
};

describe("MiCloudCrypto", () => {
  it("packs 8 random bytes + big-endian minute counter into nonce", () => {
    const nonce = MiCloudCrypto.makeNonce(
      29_000_000 * 60_000,
      [0xa0, 0xb1, 0xc2, 0xd3, 0xe4, 0xf5, 0x06, 0x17]
    );
    assert.equal(nonce, Vectors.nonce);
  });

  it("matches Python reference signed_nonce, rc4_hash__, encrypted fields and signature", () => {
    assert.equal(
      MiCloudCrypto.signedNonce(Vectors.ssecurity, Vectors.nonce),
      Vectors.signedNonce
    );
    assert.equal(
      MiCloudCrypto.sha1Signature(Vectors.path, [["data", Vectors.data]], Vectors.signedNonce),
      Vectors.rc4HashPlain
    );

    const fields = MiCloudCrypto.encryptParams(
      Vectors.path,
      Vectors.data,
      Vectors.ssecurity,
      Vectors.nonce
    );
    assert.deepEqual(
      fields.map(([k]) => k),
      ["data", "rc4_hash__", "signature", "ssecurity", "_nonce"]
    );
    assert.equal(fields[0]?.[1], Vectors.encData);
    assert.equal(fields[1]?.[1], Vectors.encRc4Hash);
    assert.equal(fields[2]?.[1], Vectors.signature);
    assert.equal(fields[3]?.[1], Vectors.ssecurity);
    assert.equal(fields[4]?.[1], Vectors.nonce);
  });

  it("decrypts RC4 response and parses device list", () => {
    const plain = MiCloudCrypto.decryptResponse(Vectors.respCipher, Vectors.signedNonce);
    assert.equal(plain, Vectors.respPlain);

    const result = MiCloudClient.decodeResponse(Vectors.respCipher, 200, Vectors.signedNonce);
    const devices = MiCloudClient.parseDeviceList(result);
    assert.deepEqual(devices, [
      {
        did: "123",
        name: "灯",
        model: "yeelink.light.ceiling22",
        isOnline: true,
        specType: null,
      },
    ]);
  });
});

describe("Secure credential storage (#28 / #27 / #49)", () => {
  const session = {
    userId: "100",
    cUserId: "abc",
    ssecurity: "ssecurity-value",
    serviceToken: "service-token-value",
    passToken: "account-level-pass-token",
    region: "cn",
  };

  function recordingVault(initial: Record<string, string> = {}) {
    const store = new Map(Object.entries(initial));
    const calls: Array<{ cmd: string; name: string; value?: string }> = [];
    async function invoke<T>(cmd: string, args: Record<string, unknown>): Promise<T | null> {
      const name = String(args["name"]);
      if (cmd === "secure_store_get") {
        calls.push({ cmd, name });
        return (store.get(name) ?? null) as T | null;
      }
      if (cmd === "secure_store_set") {
        const value = String(args["value"]);
        calls.push({ cmd, name, value });
        store.set(name, value);
        return null;
      }
      calls.push({ cmd, name });
      store.delete(name);
      return null;
    }
    return { vault: new CredentialVault(invoke), calls, store };
  }

  it("strips every credential field before localStorage is written", () => {
    const stored = sanitizeSettingsForStorage({
      connectionMode: "xiaomiCloud",
      miSession: session,
      haToken: "ha-token",
      openRouterApiKey: "sk-live",
      haBaseURL: "http://homeassistant.local:8123",
    });
    assert.equal(stored["connectionMode"], "xiaomiCloud");
    assert.equal(stored["haBaseURL"], "http://homeassistant.local:8123");
    assert.equal("miSession" in stored, false);
    assert.equal("haToken" in stored, false);
    assert.equal("openRouterApiKey" in stored, false);
    const json = JSON.stringify(stored);
    assert.equal(json.includes("pass-token"), false);
    assert.equal(json.includes("sk-live"), false);
  });

  it("parses old sessions but never writes passToken back (#27)", () => {
    const old = JSON.stringify(session);
    const parsed = parseMiSession(old);
    assert.equal(parsed?.userId, "100");
    assert.equal(parsed?.passToken, "");
    const storedSession = serializeMiSession(parsed!);
    assert.equal(storedSession.includes("passToken"), false);
    assert.equal(storedSession.includes("account-level-pass-token"), false);
    assert.equal(sessionWithoutPassToken(session).passToken, "");
    assert.equal(credentialsFromSettings({ miSession: session }).miSession?.passToken, "");
  });

  it("writes fixed credential names and deletes cleared ones", async () => {
    const { vault, calls, store } = recordingVault();
    await vault.persist({ miSession: session, haToken: "ha-token" });
    assert.deepEqual(
      calls.filter((call) => call.cmd === "secure_store_set").map((call) => call.name).sort(),
      ["ha_token", "mi_session"]
    );
    assert.equal(store.get("mi_session")?.includes("passToken"), false);

    await vault.persist({ miSession: session, haToken: "" });
    assert.deepEqual(
      calls.filter((call) => call.cmd === "secure_store_delete").map((call) => call.name).sort(),
      ["ha_token"]
    );
    assert.equal(store.has("ha_token"), false);
  });

  it("hydrates credentials from the store without rewriting them", async () => {
    const { vault, calls } = recordingVault({
      mi_session: serializeMiSession(session),
      ha_token: "ha-token",
    });
    const loaded = await vault.load();
    assert.equal(loaded.miSession?.userId, "100");
    assert.equal(loaded.miSession?.passToken, "");
    assert.equal(loaded.haToken, "ha-token");

    await vault.persist(loaded);
    assert.equal(calls.some((call) => call.cmd === "secure_store_set"), false);
  });

  it("uses Web Crypto, not Math.random, for the MIoT nonce (#49)", () => {
    const original = Math.random;
    Math.random = () => {
      throw new Error("Math.random must not be used for security values");
    };
    try {
      const nonce = MiCloudCrypto.makeNonce(29_000_000 * 60_000);
      assert.equal(Buffer.from(nonce, "base64").length, 12);
    } finally {
      Math.random = original;
    }
  });
});

describe("Windows WebView hardening (#29)", () => {
  it("ships a restrictive CSP instead of null", () => {
    const conf = JSON.parse(readFileSync(resolve("src-tauri/tauri.conf.json"), "utf8")) as {
      app: { security: { csp: string | null } };
    };
    const csp = conf.app.security.csp;
    assert.equal(typeof csp, "string");
    assert.match(csp!, /default-src 'self'/);
    assert.match(csp!, /script-src 'self'/);
    assert.doesNotMatch(csp!, /unsafe-eval/);
  });
});

describe("MiAccountLogin", () => {
  it("parses ticket and completes scan flow with Set-Cookie serviceToken", async () => {
    const body =
      '&&&START&&&{"loginUrl":"https://account.xiaomi.com/longPolling/login?ticket=abc","qr":"https://account.xiaomi.com/longPolling/qr?ticket=abc","lp":"https://lp.example/poll","timeout":"30","code":0}';
    const ticket = MiAccountLogin.parseTicket(body);
    assert.equal(ticket.loginURL, "https://account.xiaomi.com/longPolling/login?ticket=abc");
    assert.equal(ticket.timeout, 30);

    let polls = 0;
    const login = new MiAccountLogin(async (req) => {
      if (req.url.startsWith("https://lp.example")) {
        polls += 1;
        if (polls === 1) throw new Error("Request timed out");
        // `format_reqwest_error` appends the `source()` chain / timeout marker to reqwest's bare Display (#256).
        if (polls === 2) throw new Error(`error sending request for url (${req.url}): operation timed out`);
        return {
          status: 200,
          headers: {} as Record<string, string>,
          body: '&&&START&&&{"userId":1234567890,"ssecurity":"c3M=","cUserId":"cu","passToken":"pt","location":"https://sts.api.io.mi.com/sts?x=1"}',
        };
      }
      if (req.url.startsWith("https://sts.api.io.mi.com")) {
        return {
          status: 200,
          headers: { "Set-Cookie": "serviceToken=tok123; path=/; domain=.mi.com" } as Record<string, string>,
          body: "ok",
        };
      }
      return { status: 404, headers: {} as Record<string, string>, body: "" };
    });

    const session = await login.waitForScan(ticket);
    assert.equal(polls, 3);
    assert.equal(session.userId, "1234567890");
    assert.equal(maskedMiUserId(session.userId), "12****90");
    assert.equal(session.serviceToken, "tok123");
  });

  it("surfaces non-timeout reqwest transport errors immediately instead of looping (#256)", async () => {
    const ticket = MiAccountLogin.parseTicket(
      '&&&START&&&{"loginUrl":"https://account.xiaomi.com/longPolling/login?ticket=abc","qr":"https://account.xiaomi.com/longPolling/qr?ticket=abc","lp":"https://lp.example/poll","timeout":"30","code":0}',
    );
    let polls = 0;
    const login = new MiAccountLogin(async (req) => {
      polls += 1;
      throw new Error(
        `error sending request for url (${req.url}): client error (Connect): dns error: No such host is known.`,
      );
    });
    await assert.rejects(
      () => login.waitForScan(ticket),
      /dns error: No such host is known/i,
    );
    assert.equal(polls, 1);
  });
});

describe("Xiaomi light-group membership (#214)", () => {
  const session = {
    userId: "100",
    cUserId: "c100",
    ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
    serviceToken: "token",
    passToken: "",
    region: "cn",
  };

  function fakeCloud(resultFor: (payload: unknown) => unknown) {
    const urls: string[] = [];
    const bodies: unknown[] = [];
    const client = new MiCloudClient(session, async (req) => {
      urls.push(req.url);
      const fields = new URLSearchParams(req.body ?? "");
      const nonce = fields.get("_nonce") ?? "";
      const encrypted = fields.get("data") ?? "";
      assert.ok(nonce && encrypted);
      const payload: unknown = JSON.parse(
        MiCloudCrypto.decryptResponse(encrypted, MiCloudCrypto.signedNonce(session.ssecurity, nonce)),
      );
      bodies.push(payload);
      return { status: 200, headers: {}, body: JSON.stringify({ code: 0, result: resultFor(payload) }) };
    });
    return { client, urls, bodies };
  }

  it("merges repeated groups, dedupes members, and ignores malformed records", () => {
    const members = MiCloudClient.parseLightGroupMembers([
      { group_did: "group.a", member_ship: { "1": "1", "2": "1" } },
      { group_did: "group.b", member_ship: { "2": "1", "3": "1" } },
      { group_did: "group.a", member_ship: { "2": "1", "4": "1" } },
      null,
      "group.c",
      { group_did: "", member_ship: { "5": "1" } },
      { group_did: "group.c" },
      { group_did: "group.d", member_ship: [] },
      { group_did: "group.e", member_ship: { "": "1", "6": "1" } },
    ]);
    assert.deepEqual([...members], [
      ["group.a", ["1", "2", "4"]],
      ["group.b", ["2", "3"]],
      ["group.e", ["6"]],
    ]);
    assert.deepEqual(MiCloudClient.parseLightGroupMembers({ code: 0 }), new Map());
    assert.deepEqual(MiCloudClient.parseLightGroupMembers(null), new Map());
  });

  it("sends one signed request with the filtered group_did array", async () => {
    const { client, urls, bodies } = fakeCloud(() => [
      { group_did: "group.a", status: "1", member_ship: { "11": "1" } },
      { group_did: "group.b", status: "1", membership: { "12": "1" } },
    ]);
    const members = await client.lightGroupMembers(["group.a", "group.b", "group.a", "", "device.1"]);
    assert.equal(urls.length, 1);
    assert.ok(urls[0]?.endsWith("/app/v2/groupv2/query_status"));
    assert.deepEqual(bodies, [{ group_did: ["group.a", "group.b"] }]);
    assert.deepEqual([...members], [
      ["group.a", ["11"]],
      ["group.b", ["12"]],
    ]);
  });

  it("skips the request entirely for an empty group list", async () => {
    let calls = 0;
    const client = new MiCloudClient(session, async () => {
      calls += 1;
      return { status: 200, headers: {}, body: JSON.stringify({ code: 0, result: [] }) };
    });
    const members = await client.lightGroupMembers([]);
    assert.equal(calls, 0);
    assert.equal(members.size, 0);
  });

  it("batches group dids in chunks of 100", async () => {
    const { client, bodies } = fakeCloud(() => []);
    const dids = Array.from({ length: 101 }, (_, index) => `group.${index}`);
    const members = await client.lightGroupMembers(dids);
    assert.deepEqual(
      bodies.map((body) => (body as { group_did?: readonly string[] }).group_did?.length),
      [100, 1],
    );
    assert.equal(members.size, 0);
  });
});

describe("MiotSynthesizer & MiotCommandMapper", () => {
  it("does not let a secondary light service claim hood/gateway cards; video-doorbell maps to camera (#98 survey)", () => {
    const hoodSpec: MiotDeviceSpec = {
      type: "urn:miot-spec-v2:device:hood:0000A01B:viomi-c4:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:hood:00007825:viomi-c4:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:viomi-c4:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
        {
          iid: 6,
          type: "urn:miot-spec-v2:service:light:00007802:viomi-c4:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:viomi-c4:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
      ],
    };
    // The hood service owns the card; its lamp is a secondary switch (#4).
    const hoodKind = MiotSynthesizer.buildDeviceKind("did_hood", hoodSpec, new Map());
    assert.equal(hoodKind?.kind, "appliance");
    if (hoodKind?.kind === "appliance") {
      assert.equal(hoodKind.entityId, "miot:did_hood:2");
      assert.equal(hoodKind.powerEntityId, "miot:did_hood:2");
      assert.deepEqual(hoodKind.light, { entityId: "miot:did_hood:6", isOn: false, writable: true });
    }

    const ceilingFanSpec: MiotDeviceSpec = {
      type: "urn:miot-spec-v2:device:ceiling-fan:0000A02C:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:fan:00007808:test:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test:1", format: "bool", access: ["read", "write"] },
            { iid: 2, type: "urn:miot-spec-v2:property:fan-level:00000016:test:1", format: "uint8", access: ["read", "write"], valueRange: [1, 100, 1] },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:light:00007802:test:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
      ],
    };
    const fanKind = MiotSynthesizer.buildDeviceKind("did_cfan", ceilingFanSpec, new Map());
    assert.equal(fanKind?.kind, "fan");

    const doorbellSpec: MiotDeviceSpec = {
      type: "urn:miot-spec-v2:device:video-doorbell:0000A03A:xiaomi-4pro:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:video-doorbell:00007848:xiaomi-4pro:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:xiaomi-4pro:1", format: "bool", access: ["read", "write"] },
            { iid: 3, type: "urn:miot-spec-v2:property:night-shot:00000057:xiaomi-4pro:1", format: "uint8", access: ["read", "write"], valueList: [{ value: 0, description: "Off" }, { value: 2, description: "Auto" }] },
          ],
          actions: [],
        },
      ],
    };
    const doorbellKind = MiotSynthesizer.buildDeviceKind("did_db", doorbellSpec, new Map([["did_db.2.3", 2]]));
    assert.equal(doorbellKind?.kind, "camera");
    if (doorbellKind?.kind === "camera") {
      assert.equal(doorbellKind.nightShot, "Auto");
    }
  });

  it("guards the writable-on fallback against bath-heater lamp services and covers offline fallback specs (#98 survey)", () => {
    // bath-heater has no same-name service, so the same-name guard cannot help; the
    // generic writable-on fallback must still refuse the lamp service.
    const bathHeaterSpec: MiotDeviceSpec = {
      type: "urn:miot-spec-v2:device:bath-heater:0000A028:viomi-v3:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:light:00007802:viomi-v3:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:viomi-v3:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
        {
          iid: 4,
          type: "urn:miot-spec-v2:service:ptc-bath-heater:00007836:viomi-v3:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:viomi-v3:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
      ],
    };
    // The bat heater's PTC service owns the card even though a lamp service carries `on` (#4).
    const bathHeaterKind = MiotSynthesizer.buildDeviceKind("did_bh", bathHeaterSpec, new Map());
    assert.equal(bathHeaterKind?.kind, "appliance");
    if (bathHeaterKind?.kind === "appliance") {
      assert.equal(bathHeaterKind.entityId, "miot:did_bh:4");
      assert.equal(bathHeaterKind.light?.entityId, "miot:did_bh:2");
      assert.equal(bathHeaterKind.heats, true);
    }

    // Offline fallback specs (miot-spec.org unreachable) still synthesize the two
    // categories added in #98.
    const purifierFallback = inferFallbackSpec({ model: "zhimi.airp.rma3", name: "空气净化器" });
    const purifierKind = MiotSynthesizer.buildDeviceKind(
      "did_fb_airp",
      purifierFallback,
      new Map<string, unknown>([["did_fb_airp.2.1", true], ["did_fb_airp.3.4", 18]]),
    );
    assert.equal(purifierKind?.kind, "fan");
    if (purifierKind?.kind === "fan") {
      assert.equal(purifierKind.pm25Density, 18);
      assert.deepEqual(purifierKind.availablePresetModes, []);
      assert.equal(purifierKind.powerWritable, false);
      assert.equal(purifierKind.availablePresetModes.length, 0);
    }

    const cameraFallback = inferFallbackSpec({ model: "chuangmi.camera.061a01", name: "摄像机" });
    const cameraKind = MiotSynthesizer.buildDeviceKind(
      "did_fb_cam",
      cameraFallback,
      new Map<string, unknown>([["did_fb_cam.2.1", true]]),
    );
    assert.equal(cameraKind?.kind, "camera");
    if (cameraKind?.kind === "camera") {
      assert.equal(cameraKind.powerWritable, false);
      assert.deepEqual(cameraKind.availableNightShots, []);
    }
    assert.throws(() =>
      MiotCommandMapper.map({ kind: "setFanPower", entityId: "miot:did_fb_airp:2", isOn: false }, purifierFallback),
    );

    const vacuumFallback = inferFallbackSpec({ model: "roborock.vacuum.fallback", name: "扫地机" });
    assert.equal(vacuumFallback.services.every((service) => service.actions.length === 0), true);
    const vacuumKind = MiotSynthesizer.buildDeviceKind("fb_vac", vacuumFallback, new Map([["fb_vac.2.1", 2]]));
    assert.equal(vacuumKind?.kind, "vacuum");
    if (vacuumKind?.kind === "vacuum") assert.equal(vacuumKind.actionsWritable, false);
    assert.throws(() =>
      MiotCommandMapper.map({ kind: "vacuumAction", entityId: "miot:fb_vac:2", action: "start" }, vacuumFallback),
    );

    const secondaryStart: MiotDeviceSpec = {
      type: "urn:miot-spec-v2:device:vacuum:0000A006:roborock-s5:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:vacuum:00007810:roborock-s5:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:status:00000007:roborock-s5:1",
              format: "uint8",
              access: ["read", "notify"],
              valueList: [{ value: 1, description: "Idle" }],
            },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:vacuum-extend:00007810:roborock-s5:1",
          properties: [],
          actions: [
            { iid: 1, type: "urn:miot-spec-v2:action:start-sweep:00002804:roborock-s5:1" },
          ],
        },
      ],
    };
    const secondaryKind = MiotSynthesizer.buildDeviceKind("vac-ext", secondaryStart, new Map([["vac-ext.2.1", 1]]));
    assert.equal(secondaryKind?.kind, "vacuum");
    if (secondaryKind?.kind === "vacuum") assert.notEqual(secondaryKind.actionsWritable, false);
    assert.deepEqual(
      MiotCommandMapper.map({ kind: "vacuumAction", entityId: "miot:vac-ext:2", action: "start" }, secondaryStart),
      { kind: "action", call: { did: "vac-ext", siid: 3, aiid: 1, inputs: [] } },
    );

    const partialLight: MiotDeviceSpec = {
      type: "urn:miot-spec-v2:device:light:0000A001:trusted:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:light:00007802:trusted:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:trusted:1", format: "bool", access: ["read"] },
            { iid: 2, type: "urn:miot-spec-v2:property:brightness:0000000D:trusted:1", format: "uint8", access: ["read", "write"], valueRange: [1, 100, 1] },
          ],
          actions: [],
        },
      ],
    };
    const partialKind = MiotSynthesizer.buildDeviceKind("trusted_light", partialLight, new Map([["trusted_light.2.2", 40]]));
    assert.equal(partialKind?.kind, "light");
    if (partialKind?.kind === "light") {
      assert.equal(partialKind.powerWritable, false);
      assert.equal(partialKind.brightnessWritable, undefined);
    }
    assert.throws(() =>
      MiotCommandMapper.map({ kind: "setLightPower", entityId: "miot:trusted_light:2", isOn: false }, partialLight),
    );
    assert.deepEqual(
      MiotCommandMapper.map({ kind: "setLightBrightness", entityId: "miot:trusted_light:2", percent: 30 }, partialLight),
      { kind: "setProps", writes: [{ did: "trusted_light", siid: 2, piid: 2, value: 30 }] },
    );

    const partialFan: MiotDeviceSpec = {
      type: "urn:miot-spec-v2:device:fan:0000A005:trusted:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:fan:00007808:trusted:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:trusted:1", format: "bool", access: ["read"] },
            {
              iid: 2,
              type: "urn:miot-spec-v2:property:mode:00000008:trusted:1",
              format: "uint8",
              access: ["read", "write"],
              valueList: [{ value: 1, description: "Natural" }],
            },
          ],
          actions: [],
        },
      ],
    };
    const partialFanKind = MiotSynthesizer.buildDeviceKind("trusted_fan", partialFan, new Map([["trusted_fan.2.2", 1]]));
    assert.equal(partialFanKind?.kind, "fan");
    if (partialFanKind?.kind === "fan") {
      assert.equal(partialFanKind.powerWritable, false);
      assert.deepEqual(partialFanKind.availablePresetModes, ["Natural"]);
    }
    assert.throws(() =>
      MiotCommandMapper.map({ kind: "setFanPower", entityId: "miot:trusted_fan:2", isOn: true }, partialFan),
    );
    assert.deepEqual(
      MiotCommandMapper.map({ kind: "setFanPresetMode", entityId: "miot:trusted_fan:2", presetMode: "Natural" }, partialFan),
      { kind: "setProps", writes: [{ did: "trusted_fan", siid: 2, piid: 2, value: 1 }] },
    );
  });

  it("keeps the new fridge/kettle/motion/lock fallbacks read-only until a real spec confirms them (#148)", () => {
    // #142 added these categories by guess. A guessed property id can target the
    // wrong attribute, so only verified model-specific specs may expose writes.
    const cases = [
      { model: "fixture.fridge.unknown", name: "未知冰箱", type: "fridge" },
      { model: "midjd6.kettle.v1", name: "电水壶", type: "kettle" },
      { model: "miaomiaoce.sensor_motion.t1", name: "人体传感器", type: "motion-sensor" },
      { model: "lumi.lock.aq1", name: "门锁", type: "lock" },
    ];
    for (const item of cases) {
      const spec = inferFallbackSpec(item);
      assert.ok(
        spec.type.includes(`:device:${item.type}:`),
        `${item.model} should use the ${item.type} fallback`,
      );
      for (const service of spec.services) {
        for (const prop of service.properties) {
          assert.ok(
            !prop.access.includes("write"),
            `${item.model} fallback must not write guessed ${prop.type}`,
          );
        }
      }
    }

    // Cached 1.1.5 fridge cards may still carry the old writable entity ids; commands
    // re-resolve the read-only fallback and must reject the write instead of sending it.
    const fridgeFallback = inferFallbackSpec({ model: "fixture.fridge.unknown", name: "未知冰箱" });
    assert.throws(
      () => MiotCommandMapper.map(
        { kind: "setSelectOption", entityId: "miot:fb_fridge:2", option: "Holiday" },
        fridgeFallback,
      ),
      /Unsupported select option: Holiday/,
    );
    assert.throws(
      () => MiotCommandMapper.map(
        { kind: "setNumberValue", entityId: "miot:fb_fridge:3", value: 5 },
        fridgeFallback,
      ),
      /Unsupported property: target-temperature/,
    );
  });

  const lightSpec: MiotDeviceSpec = {
    type: "urn:miot-spec-v2:device:light:0000A001:yeelink-ceiling22:1",
    services: [
      {
        iid: 2,
        type: "urn:miot-spec-v2:service:light:00007802:yeelink-ceiling22:1",
        properties: [
          { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:yeelink-ceiling22:1", format: "bool", access: ["read", "write"] },
          { iid: 2, type: "urn:miot-spec-v2:property:brightness:0000000D:yeelink-ceiling22:1", format: "uint8", access: ["read", "write"], valueRange: [1, 100, 1] },
          {
            iid: 3,
            type: "urn:miot-spec-v2:property:mode:00000008:yeelink-ceiling22:1",
            format: "uint8",
            access: ["read", "write"],
            valueList: [
              { value: 0, description: "Day" },
              { value: 1, description: "Night" },
            ],
          },
        ],
        actions: [],
      },
    ],
  };

  it("synthesizes a light and maps Moonlight effect to MiotPropWrite", () => {
    const home = MiotSynthesizer.synthesize(
      [{ did: "did1", name: "书房吸顶灯", model: "yeelink.light.ceiling22", isOnline: true, specType: null }],
      [{ id: "r1", name: "书房", dids: ["did1"] }],
      { "yeelink.light.ceiling22": lightSpec },
      new Map<string, unknown>([
        ["did1.2.1", true],
        ["did1.2.2", 80],
        ["did1.2.3", 0],
      ])
    );
    assert.equal(home.devices.length, 1);
    const dev = home.devices[0]!;
    assert.equal(dev.kind.kind, "light");
    assert.deepEqual(dev.kind.availableEffects, ["Day", "Night"]);

    const write = MiotCommandMapper.map(
      { kind: "setLightEffect", entityId: "miot:did1:2", effect: "Night" },
      lightSpec
    );
    assert.deepEqual(write, {
      kind: "setProps",
      writes: [
        { did: "did1", siid: 2, piid: 1, value: true },
        { did: "did1", siid: 2, piid: 3, value: 1 },
      ],
    });
  });

  it("resolves Xiaomi devices with null specType via instances index and normalizes kebab-case value-range/value-list", async () => {
    const rawMiotSpecJson = {
      type: "urn:miot-spec-v2:device:air-conditioner:0000A004:xiaomi-mc5:2",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:air-conditioner:0000780F:xiaomi-mc5:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:xiaomi-mc5:1", format: "bool", access: ["read", "write"] },
            {
              iid: 2,
              type: "urn:miot-spec-v2:property:mode:00000008:xiaomi-mc5:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [
                { value: 2, description: "Cool" },
                { value: 5, description: "Heat" },
              ],
            },
            {
              iid: 4,
              type: "urn:miot-spec-v2:property:target-temperature:00000021:xiaomi-mc5:1",
              format: "float",
              access: ["read", "write"],
              "value-range": [16, 31, 0.5],
            },
          ],
        },
      ],
    };

    const parsedSpec = parseMiotDeviceSpec(rawMiotSpecJson);
    assert.ok(parsedSpec);
    assert.deepEqual(parsedSpec.services[0]?.properties[2]?.valueRange, [16, 31, 0.5]);
    assert.equal(parsedSpec.services[0]?.properties[1]?.valueList?.[0]?.description, "Cool");

    const idx = parseMiotInstanceIndex({
      instances: [
        { model: "xiaomi.aircondition.mc5", version: 1, type: "urn:old" },
        { model: "xiaomi.aircondition.mc5", version: 2, type: rawMiotSpecJson.type },
      ],
    });
    assert.equal(idx["xiaomi.aircondition.mc5"], rawMiotSpecJson.type);

    const resolver = new MiotSpecResolver(async (req) => {
      if (req.url.includes("/instances?status=released")) {
        return {
          status: 200,
          headers: {},
          body: JSON.stringify({
            instances: [{ model: "xiaomi.aircondition.mc5", version: 2, type: rawMiotSpecJson.type }],
          }),
        };
      }
      if (req.url.includes("/instance?type=")) {
        return {
          status: 200,
          headers: {},
          body: JSON.stringify(rawMiotSpecJson),
        };
      }
      return { status: 404, headers: {}, body: "" };
    });

    const rawDevices = [
      { did: "ac1", name: "主卧空调", model: "xiaomi.aircondition.mc5", isOnline: true, specType: null },
      { did: "plug1", name: "书房插座", model: "unknown.brand.socket1", isOnline: true, specType: null },
    ];
    const resolvedSpecs = await resolver.resolveForDevices(rawDevices);
    const home = MiotSynthesizer.synthesize(
      rawDevices,
      [{ id: "r_bed", name: "主卧", dids: ["ac1"] }],
      resolvedSpecs,
      new Map<string, unknown>([
        ["ac1.2.1", true],
        ["ac1.2.2", 2],
        ["ac1.2.4", 24.5],
        ["plug1.2.1", true],
      ])
    );

    assert.equal(home.devices.length, 2);
    assert.equal(home.devices[0]?.kind.kind, "climate");
    assert.equal(home.devices[0]?.kind.targetTemperature, 24.5);
    assert.equal(home.devices[1]?.kind.kind, "plug");
    assert.equal(home.devices[1]?.kind.isOn, true);
  });

  it("retries a released spec after the first fetch fell back to the read-only table (#30)", async () => {
    const urn = "urn:miot-spec-v2:device:air-conditioner:0000A004:viomi-v25:1";
    const released = {
      type: urn,
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:air-conditioner:0000780F:viomi-v25:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:viomi-v25:1", format: "bool", access: ["read", "write"] },
            { iid: 2, type: "urn:miot-spec-v2:property:mode:00000008:viomi-v25:1", format: "uint8", access: ["read", "write"] },
          ],
          actions: [],
        },
      ],
    };
    let networkUp = false;
    let fetches = 0;
    const resolver = new MiotSpecResolver(async (req) => {
      // Official multiLanguage is fetched alongside a successful spec; count spec fetches only.
      if (req.url.includes("/instance?type=")) fetches += 1;
      if (!networkUp) throw new Error("network down");
      return { status: 200, headers: {}, body: JSON.stringify(released) };
    });
    const device = { did: "ac1", name: "客厅新风空调", model: "viomi.aircondition.v25", isOnline: true, specType: urn };

    const guess = await resolver.resolve(device);
    assert.ok(isFallbackSpec(guess), "a failed fetch keeps the guessed table");
    assert.equal(guess.services[0]?.properties[0]?.access.includes("write"), false);

    const stale = await resolver.resolve(device);
    assert.equal(stale, guess, "an offline retry returns the same fallback instead of refetching nothing");
    assert.equal(fetches, 2, "the second resolve tries the network again");

    networkUp = true;
    const real = await resolver.resolve(device);
    assert.equal(real.type, urn);
    assert.equal(real.services[0]?.properties[0]?.access.includes("write"), true);

    const cached = await resolver.resolve(device);
    assert.equal(cached, real, "a released spec is cached and never refetched");
    assert.equal(fetches, 3);
  });

  it("retries a fallback spec restored from the cloud cache (#30)", async () => {
    const urn = "urn:miot-spec-v2:device:air-conditioner:0000A004:restored:1";
    const cachedFallback = inferFallbackSpec({ model: "viomi.aircondition.v25", name: "客厅新风空调" });
    const resolver = new MiotSpecResolver(
      async () => ({
        status: 200,
        headers: {},
        body: JSON.stringify({
          type: urn,
          services: [
            {
              iid: 2,
              type: "urn:miot-spec-v2:service:air-conditioner:0000780F:restored:1",
              properties: [{ iid: 1, type: "urn:miot-spec-v2:property:on:00000006:restored:1", format: "bool", access: ["read", "write"] }],
              actions: [],
            },
          ],
        }),
      }),
      { "viomi.aircondition.v25": cachedFallback },
    );

    const spec = await resolver.resolve({
      did: "ac1",
      name: "客厅新风空调",
      model: "viomi.aircondition.v25",
      isOnline: true,
      specType: urn,
    });
    assert.equal(spec.type, urn, "a persisted guess does not suppress the first real fetch");
  });

  it("retries the model index after a failed request, so a specType-less device still gets its spec (#30)", async () => {
    const urn = "urn:miot-spec-v2:device:air-conditioner:0000A004:viomi-v25:1";
    const released = {
      type: urn,
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:air-conditioner:0000780F:viomi-v25:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:viomi-v25:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
      ],
    };
    let networkUp = false;
    let indexFetches = 0;
    const resolver = new MiotSpecResolver(async (req) => {
      if (req.url.includes("/instances?status=released")) {
        indexFetches += 1;
        if (!networkUp) throw new Error("network down");
        return {
          status: 200,
          headers: {},
          body: JSON.stringify({ instances: [{ model: "viomi.aircondition.v25", version: 1, type: urn }] }),
        };
      }
      if (req.url.includes("/instance?type=")) {
        return { status: 200, headers: {}, body: JSON.stringify(released) };
      }
      return { status: 404, headers: {}, body: "" };
    });

    const guess = await resolver.resolve({
      did: "ac1",
      name: "客厅新风空调",
      model: "viomi.aircondition.v25",
      isOnline: true,
      specType: null,
    });
    assert.ok(isFallbackSpec(guess), "a failed index lookup still shows the read-only fallback");

    networkUp = true;
    const real = await resolver.resolve({
      did: "ac1",
      name: "客厅新风空调",
      model: "viomi.aircondition.v25",
      isOnline: true,
      specType: null,
    });
    assert.equal(real.type, urn);
    assert.equal(real.services[0]?.properties[0]?.access.includes("write"), true);
    assert.equal(indexFetches, 2, "the second resolve retries the index instead of reusing the failure");
  });

  it("maps MIoT plug power-consumption with explicit scale in unit or comment into energyKwh", () => {
    const spec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:outlet:0000A002:unit-plug:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:switch:0000780C:unit-plug:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:unit-plug:1", format: "bool", access: ["read", "write"] },
          ],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:power-consumption:0000780E:unit-plug:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:power-consumption:0000002F:unit-plug:1",
              format: "uint32",
              access: ["read"],
              unit: "0.01kWh",
            },
          ],
        },
      ],
    });
    assert.ok(spec);
    const home = MiotSynthesizer.synthesize(
      [{ did: "p_unit", name: "插座", model: "unit.plug", isOnline: true, specType: null }],
      [],
      { "unit.plug": spec },
      new Map<string, unknown>([
        ["p_unit.2.1", true],
        ["p_unit.3.1", 512],
      ])
    );
    assert.equal(home.devices[0]?.kind.kind, "plug");
    if (home.devices[0]?.kind.kind === "plug") {
      assert.equal(home.devices[0].kind.energyKwh, 5.12);
    }

    const unsupportedDeciSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:outlet:0000A002:deci-plug:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:switch:0000780C:deci-plug:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:deci-plug:1", format: "bool", access: ["read", "write"] },
          ],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:power-consumption:0000780E:deci-plug:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:power-consumption:0000002F:deci-plug:1",
              format: "uint32",
              access: ["read"],
              unit: "0.1kWh",
              comment: "单位:0.1kWh",
            },
          ],
        },
      ],
    });
    assert.ok(unsupportedDeciSpec);
    const deciHome = MiotSynthesizer.synthesize(
      [{ did: "p_deci", name: "插座", model: "deci.plug", isOnline: true, specType: null }],
      [],
      { "deci.plug": unsupportedDeciSpec },
      new Map<string, unknown>([
        ["p_deci.2.1", true],
        ["p_deci.3.1", 512],
      ])
    );
    assert.equal(deciHome.devices[0]?.kind.kind, "plug");
    if (deciHome.devices[0]?.kind.kind === "plug") {
      assert.equal(deciHome.devices[0].kind.energyKwh, undefined);
    }
  });

  /** The 更多设置 row a drawer lists, in the shape the shared golden pins (#5, #6). */
  const facetSummary = (control: FacetControl) => ({
    id: control.id,
    kind: control.kind,
    name: control.name,
    serviceName: control.serviceName,
    isWritable: control.isWritable,
    writesByDefault: control.writesByDefault,
    isHighValue: control.isHighValue,
  });

  it("matches the cross-platform MIoT golden JSON corpus shared with MijiaCoreTests", () => {
    const raw = readFileSync(resolve(process.cwd(), "../Tests/Fixtures/miot_golden.json"), "utf8");
    const corpus = JSON.parse(raw) as {
      specs: Record<string, unknown>;
      devices: Array<{
        did: string;
        name: string;
        model: string;
        isOnline: boolean;
        splitParentDid?: string | null;
        splitSiid?: number | null;
      }>;
      rooms: Array<{ id: string; name: string; dids: string[] }>;
      values: Array<{ did: string; siid: number; piid: number; value: unknown }>;
      selectionCases: Array<{ utterance: string; isOn: boolean; ids: string[] }>;
      expectedKinds: Record<string, unknown>;
      expectedNames?: Record<string, string>;
      expectedEnvironmentReadings: Array<unknown>;
      expectedRequiredProps: Record<string, Array<{ did: string; siid: number; piid: number }>>;
      commandCases: Array<{
        model: string;
        command: Parameters<typeof MiotCommandMapper.map>[0];
        expected: ReturnType<typeof MiotCommandMapper.map>;
      }>;
      fallbackSpecs: Array<{
        did: string;
        model: string;
        name: string;
        spec: unknown;
        values: Array<{ siid: number; piid: number; value: unknown }>;
        expectedKind: unknown;
      }>;
      facetCases?: Array<{
        did: string;
        model: string;
        expected: ReturnType<typeof facetSummary>[];
      }>;
      genericCases?: Array<{
        did: string;
        model: string;
        values: Array<{ siid: number; piid: number; value: unknown }>;
        expected: {
          deviceType: string;
          typeTitle: string;
          isOn: boolean;
          isReadOnly: boolean;
          readouts: string[];
          alerts?: string[];
          symbolName: string | null;
          powerFacet: ReturnType<typeof facetSummary> | null;
          facets: ReturnType<typeof facetSummary>[];
        };
      }>;
    };

    const parsedSpecs: Record<string, MiotDeviceSpec> = {};
    for (const [model, rawSpec] of Object.entries(corpus.specs)) {
      const parsed = parseMiotDeviceSpec(rawSpec);
      assert.ok(parsed, `Failed to parse MIoT spec for ${model}`);
      parsedSpecs[model] = parsed;
    }

    const records = corpus.devices.map((d) => ({
      ...d,
      specType: null,
    }));
    const values = new Map<string, unknown>();
    for (const v of corpus.values) {
      values.set(`${v.did}.${v.siid}.${v.piid}`, v.value);
    }

    const home = MiotSynthesizer.synthesize(records, corpus.rooms, parsedSpecs, values);
    assert.equal(home.devices.length, Object.keys(corpus.expectedKinds).length);
    for (const [did, expectedKind] of Object.entries(corpus.expectedKinds)) {
      const dev = home.devices.find((d) => d.id === did);
      assert.ok(dev, `Missing synthesized device ${did}`);
      const expObj = expectedKind && typeof expectedKind === "object" ? (expectedKind as Record<string, unknown>) : null;
      const expected =
        expObj?.["kind"] === "camera" && !("supportsLiveView" in expObj)
          ? { ...expObj, supportsLiveView: false }
          : expectedKind;
      assert.deepEqual(dev.kind, expected, `DeviceKind mismatch on ${did}`);
    }
    for (const [did, name] of Object.entries(corpus.expectedNames ?? {})) {
      const dev = home.devices.find((d) => d.id === did);
      assert.ok(dev, `Missing synthesized device ${did}`);
      assert.equal(dev.name, name, `Device name mismatch on ${did}`);
    }
    assert.deepEqual(home.environmentReadings, corpus.expectedEnvironmentReadings);
    for (const item of corpus.selectionCases) {
      const plan = LocalIntentParser.parse(item.utterance, home.devices, []);
      assert.ok(plan, item.utterance);
      assert.deepEqual(plan.intents.map((intent) => intent.targetId).sort(), [...item.ids].sort(), item.utterance);
      for (const intent of plan.intents) assert.deepEqual(intent.operation, { kind: "power", isOn: item.isOn });
    }

    // Offline climate/fan/sensor devices must not enter environmentReadings (#103).
    const offlineHome = MiotSynthesizer.synthesize(
      records.map((r) => ({ ...r, isOnline: false })),
      corpus.rooms,
      parsedSpecs,
      values,
    );
    assert.deepEqual(offlineHome.environmentReadings, []);

    for (const record of records) {
      const spec = parsedSpecs[record.model];
      assert.ok(spec, `Missing spec for ${record.model}`);
      const actualProps = MiotSynthesizer.requiredProps(record, spec);
      assert.deepEqual(actualProps, corpus.expectedRequiredProps[record.did], `requiredProps mismatch on ${record.did}`);
    }

    for (const item of corpus.commandCases) {
      const spec = parsedSpecs[item.model];
      assert.ok(spec, `Missing spec for ${item.model}`);
      const actualWrite = MiotCommandMapper.map(item.command, spec);
      assert.deepEqual(actualWrite, item.expected, `${item.model} ${item.command.kind}`);
    }

    // 更多设置 rows come from the same shared rules on both platforms (#5).
    for (const item of corpus.facetCases ?? []) {
      const actual = (home.deviceFacets?.[item.did] ?? []).map(facetSummary);
      assert.deepEqual(actual, item.expected, `facet drawer drift on ${item.model}`);
    }

    // A spec with no dedicated builder still shows its generic card (#6).
    for (const item of corpus.genericCases ?? []) {
      const spec = parsedSpecs[item.model];
      assert.ok(spec, `Missing spec for ${item.model}`);
      const genericHome = MiotSynthesizer.synthesize(
        [{ did: item.did, name: item.did, model: item.model, isOnline: true, specType: null }],
        [],
        { [item.model]: spec },
        new Map(item.values.map((v) => [`${item.did}.${v.siid}.${v.piid}`, v.value])),
      );
      const kind = genericHome.devices[0]?.kind;
      assert.equal(kind?.kind, "generic", `${item.model} must fall back to a generic card`);
      if (kind?.kind !== "generic") continue;
      assert.equal(kind.deviceType, item.expected.deviceType, `${item.model} type`);
      assert.equal(kind.typeTitle, item.expected.typeTitle, `${item.model} title`);
      assert.equal(kind.isOn, item.expected.isOn, `${item.model} power`);
      assert.equal(kind.isReadOnly, item.expected.isReadOnly, `${item.model} read-only`);
      assert.deepEqual(kind.readouts, item.expected.readouts, `${item.model} readouts`);
      assert.deepEqual(kind.alerts ?? [], item.expected.alerts ?? [], `${item.model} alerts`);
      assert.equal(kind.symbolName, item.expected.symbolName, `${item.model} symbol`);
      assert.deepEqual(
        kind.powerControl === null ? null : facetSummary(kind.powerControl),
        item.expected.powerFacet,
        `${item.model} power facet`,
      );
      assert.deepEqual(
        (genericHome.deviceFacets?.[item.did] ?? []).map(facetSummary),
        item.expected.facets,
        `${item.model} drawer`,
      );
    }
    const dev2 = home.devices.find((d) => d.id === "did_panel.s2");
    assert.equal(dev2?.roomName, "客厅");
    const lockState = home.devices.find((d) => d.id === "did_lock_state");
    const lockBattery = home.devices.find((d) => d.id === "did_lock_battery");
    assert.equal(lockState?.kind.kind === "sensor" ? lockState.kind.statusText : null, "已上锁");
    assert.equal(lockBattery?.kind.kind === "sensor" ? lockBattery.kind.statusText : null, "锁状态未知");

    // Offline fallback specs are shared synthesis rules: the corpus pins the exact
    // spec inferFallbackSpec must produce, and both platforms assert synthesis (#98).
    for (const entry of corpus.fallbackSpecs) {
      const parsedFallback = parseMiotDeviceSpec(entry.spec);
      assert.ok(parsedFallback, `Failed to parse fallback spec for ${entry.model}`);
      assert.deepEqual(
        inferFallbackSpec({ model: entry.model, name: entry.name }),
        parsedFallback,
        `fallback spec drift for ${entry.model}`,
      );
      const fallbackHome = MiotSynthesizer.synthesize(
        [{ did: entry.did, name: entry.name, model: entry.model, isOnline: true, specType: null }],
        [],
        { [entry.model]: parsedFallback },
        new Map(entry.values.map((v) => [`${entry.did}.${v.siid}.${v.piid}`, v.value])),
      );
      const fallbackDev = fallbackHome.devices.find((d) => d.id === entry.did);
      assert.ok(fallbackDev, `Missing fallback device ${entry.model}`);
      const fallbackExpObj =
        entry.expectedKind && typeof entry.expectedKind === "object"
          ? (entry.expectedKind as Record<string, unknown>)
          : null;
      const fallbackExpected =
        fallbackExpObj?.["kind"] === "camera" && !("supportsLiveView" in fallbackExpObj)
          ? { ...fallbackExpObj, supportsLiveView: false }
          : entry.expectedKind;
      assert.deepEqual(fallbackDev.kind, fallbackExpected, `fallback kind mismatch on ${entry.model}`);
      const rejected = (entry as { rejectedCommands?: Array<Parameters<typeof MiotCommandMapper.map>[0]> }).rejectedCommands ?? [];
      for (const command of rejected) {
        assert.throws(
          () => MiotCommandMapper.map(command, parsedFallback),
          `${entry.model} ${command.kind} must not write through a fallback spec`,
        );
      }
    }
  });

  it("drives curtain cards through motor-control (#279)", () => {
    const corpus = JSON.parse(readFileSync(resolve(process.cwd(), "../Tests/Fixtures/miot_golden.json"), "utf8")) as {
      specs: Record<string, unknown>;
    };
    const spec = parseMiotDeviceSpec(corpus.specs["fixture.curtain.single"]);
    assert.ok(spec);
    const base: SmartDevice = {
      id: "did_curtain",
      name: "客厅窗帘",
      roomId: "room_living",
      roomName: "客厅",
      model: "fixture.curtain.single",
      isOnline: true,
      kind: {
        kind: "cover",
        entityId: "miot:did_curtain:2",
        subtype: "curtain",
        positionPercent: 0,
        positionWritable: true,
        openDescription: "Open",
        closeDescription: "Close",
        pauseDescription: "Pause",
        batteryPercent: null,
        faultText: null,
        motion: "stopped",
      },
    };
    const commands = (isOn: boolean, device: SmartDevice = base) =>
      IntentValidator.commandsForIntent({ targetId: device.id, operation: { kind: "power", isOn } }, device);

    assert.deepEqual(commands(true), [{ kind: "setSelectOption", entityId: "miot:did_curtain:2", option: "Open" }]);
    assert.deepEqual(MiotCommandMapper.map(commands(true)[0]!, spec), {
      kind: "setProps",
      writes: [{ did: "did_curtain", siid: 2, piid: 1, value: 1 }],
    });
    assert.deepEqual(commands(false), [{ kind: "setSelectOption", entityId: "miot:did_curtain:2", option: "Close" }]);
    assert.deepEqual(MiotCommandMapper.map(commands(false)[0]!, spec), {
      kind: "setProps",
      writes: [{ did: "did_curtain", siid: 2, piid: 1, value: 2 }],
    });

    const moving: SmartDevice = {
      ...base,
      kind: { ...(base.kind as CoverSpec), motion: "opening" },
    };
    assert.deepEqual(commands(false, moving), [
      { kind: "setSelectOption", entityId: "miot:did_curtain:2", option: "Pause" },
    ]);
    assert.deepEqual(MiotCommandMapper.map(commands(false, moving)[0]!, spec), {
      kind: "setProps",
      writes: [{ did: "did_curtain", siid: 2, piid: 1, value: 0 }],
    });
  });

  it("parses split Mesh switch keys and multi-home rooms with room-less home dids", () => {
    const parsedDevices = MiCloudClient.parseDeviceList({
      list: [
        { did: "1109223163", name: "Mesh双键", model: "lemesh.switch.sw2f12", isOnline: true },
        {
          did: "1109223163.s2",
          name: "筒灯",
          model: "lemesh.switch.sw2f12",
          isOnline: true,
          extra: { split: { parentId: 1109223163, moduleId: 2 } },
        },
      ],
    });
    assert.equal(parsedDevices.length, 2);
    assert.equal(parsedDevices[1]?.splitParentDid, "1109223163");
    assert.equal(parsedDevices[1]?.splitSiid, 2);

    const parsedRooms = MiCloudClient.parseRooms({
      homelist: [
        {
          id: 9001,
          name: "我的家",
          dids: ["unassigned_did"],
          roomlist: [{ id: 101, name: "客厅", dids: ["1109223163"] }],
        },
      ],
    });
    assert.deepEqual(parsedRooms, [
      { id: "101", name: "客厅", dids: ["1109223163"], homeId: "9001", homeName: "我的家" },
      { id: "home_9001", name: "", dids: ["unassigned_did"], homeId: "9001", homeName: "我的家" },
    ]);

    // Homes shared with this account arrive under share_home_list (#134); duplicates are dropped.
    const withShared = MiCloudClient.parseRooms({
      homelist: [{ id: 1, name: "我的家", roomlist: [{ id: 11, name: "客厅", dids: ["a"] }] }],
      share_home_list: [
        { id: 2, name: "爸妈家", roomlist: [{ id: 21, name: "卧室", dids: ["b"] }] },
        { id: 1, name: "我的家", roomlist: [{ id: 12, name: "重复", dids: [] }] },
      ],
    });
    assert.deepEqual(withShared.map((r) => [r.id, r.homeId, r.homeName, r.isSharedHome === true]), [
      ["11", "1", "我的家", false],
      ["21", "2", "爸妈家", true],
    ]);
    const sharedHome = MiotSynthesizer.synthesize(
      [
        { did: "a", name: "客厅灯", model: "yeelink.light.ceiling22", isOnline: true, specType: null },
        { did: "b", name: "卧室灯", model: "yeelink.light.ceiling22", isOnline: true, specType: null },
      ],
      withShared,
      { "yeelink.light.ceiling22": lightSpec },
      new Map(),
    );
    assert.equal(sharedHome.devices.find((device) => device.id === "a")?.isSharedHome, undefined);
    assert.equal(sharedHome.devices.find((device) => device.id === "b")?.isSharedHome, true);
  });

  it("maps explicit MIoT kWh, 0.01kWh, and Wh cumulative counters while ignoring untagged integers (#62)", () => {
    const makeSpec = (energyProp: Record<string, unknown>): MiotDeviceSpec => {
      const parsed = parseMiotDeviceSpec({
        type: "urn:miot-spec-v2:device:outlet:0000A002:test-plug:1",
        services: [
          {
            iid: 2,
            type: "urn:miot-spec-v2:service:switch:0000780C:test-plug:1",
            properties: [{ iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test-plug:1", format: "bool", access: ["read", "write"] }],
            actions: [],
          },
          {
            iid: 3,
            type: "urn:miot-spec-v2:service:power-consumption:0000780E:test-plug:1",
            properties: [
              { iid: 1, type: "urn:miot-spec-v2:property:electric-power:00000066:test-plug:1", format: "float", access: ["read"] },
              energyProp,
            ],
            actions: [],
          },
        ],
      });
      assert.ok(parsed);
      return parsed;
    };

    const specs: Record<string, MiotDeviceSpec> = {
      "test.plug.kwh": makeSpec({
        iid: 2,
        type: "urn:miot-spec-v2:property:power-consumption:0000002F:test-plug:1",
        format: "float",
        access: ["read"],
        unit: "kWh",
      }),
      "test.plug.centi": makeSpec({
        iid: 2,
        type: "urn:miot-spec-v2:property:power-consumption:0000002F:test-plug:1",
        format: "uint16",
        access: ["read"],
        comment: "耗电量（单位:0,01Kwh）",
      }),
      "test.plug.wh": makeSpec({
        iid: 2,
        type: "urn:miot-spec-v2:property:power-consumption:0000002F:test-plug:1",
        format: "uint32",
        access: ["read"],
        unit: "Wh",
      }),
      "test.plug.untagged": makeSpec({
        iid: 2,
        type: "urn:miot-spec-v2:property:power-consumption:0000002F:test-plug:1",
        format: "uint32",
        access: ["read"],
        unit: "none",
      }),
    };

    const records = [
      { did: "p_kwh", name: "直读插座", model: "test.plug.kwh", isOnline: true, specType: null },
      { did: "p_centi", name: "百分度插座", model: "test.plug.centi", isOnline: true, specType: null },
      { did: "p_wh", name: "瓦时插座", model: "test.plug.wh", isOnline: true, specType: null },
      { did: "p_untagged", name: "无单位插座", model: "test.plug.untagged", isOnline: true, specType: null },
    ];
    const values = new Map<string, unknown>([
      ["p_kwh.2.1", true],
      ["p_kwh.3.1", 40],
      ["p_kwh.3.2", 12.34],
      ["p_centi.2.1", true],
      ["p_centi.3.1", 55],
      ["p_centi.3.2", 250],
      ["p_wh.2.1", true],
      ["p_wh.3.1", 10],
      ["p_wh.3.2", 1500],
      ["p_untagged.2.1", true],
      ["p_untagged.3.1", 20],
      ["p_untagged.3.2", 500],
    ]);

    const home = MiotSynthesizer.synthesize(records, [], specs, values);
    const byId = new Map(home.devices.map((d) => [d.id, d.kind]));
    const plugEnergy = (id: string) => {
      const k = byId.get(id);
      return k?.kind === "plug" ? k.energyKwh : undefined;
    };
    assert.equal(plugEnergy("p_kwh"), 12.34);
    assert.equal(plugEnergy("p_centi"), 2.5);
    assert.equal(plugEnergy("p_wh"), 1.5);
    assert.equal(plugEnergy("p_untagged"), undefined);

    const untaggedProps = MiotSynthesizer.requiredProps(records[3]!, specs["test.plug.untagged"]!);
    assert.equal(untaggedProps.some((p) => p.siid === 3 && p.piid === 2), false);
  });
});

describe("LocalIntentParser and DelayPhrase", () => {
  it("keeps a category word a category command when devices are named room + word", () => {
    const climate = (id: string, name: string, roomName: string, isOn: boolean): SmartDevice => ({
      id,
      name,
      roomId: roomName,
      roomName,
      model: "xiaomi.aircondition.mt0",
      isOnline: true,
      kind: {
        kind: "climate",
        entityId: `climate.${id}`,
        isOn,
        hvacMode: isOn ? "cool" : "off",
        availableModes: ["off", "cool", "heat"],
        targetTemperature: 24,
        currentTemperature: null,
        minTemp: 16,
        maxTemp: 30,
        step: 1,
        fanMode: null,
        availableFanModes: [],
      },
    });
    const bothOn = LocalIntentParser.parse(
      "关空调",
      [climate("ac_living", "客厅空调", "客厅", true), climate("ac_bed", "主卧空调", "主卧", true)],
      [],
    );
    assert.ok(bothOn);
    assert.deepEqual(bothOn.intents, []);
    assert.deepEqual(
      bothOn.suggestions.map((suggestion) => suggestion.title),
      ["关闭客厅空调", "关闭主卧空调", "全部关掉"],
    );

    const onlyBedroomOn = LocalIntentParser.parse(
      "关空调",
      [climate("ac_living", "客厅空调", "客厅", false), climate("ac_bed", "主卧挂机", "主卧", true)],
      [],
    );
    assert.ok(onlyBedroomOn);
    assert.deepEqual(onlyBedroomOn.intents, [
      { targetId: "ac_bed", operation: { kind: "power", isOn: false } },
    ]);

    const fan = (id: string, name: string, roomName: string): SmartDevice => ({
      id,
      name,
      roomId: roomName,
      roomName,
      model: "dmaker.fan.p5",
      isOnline: true,
      kind: {
        kind: "fan",
        entityId: `fan.${id}`,
        isOn: true,
        percentage: null,
        presetMode: "Level1",
        availablePresetModes: ["Level1", "Level2", "Level3"],
        isOscillating: false,
      },
    });
    const fans = LocalIntentParser.parse(
      "关风扇",
      [fan("fan_living", "客厅风扇", "客厅"), fan("fan_bed", "主卧风扇", "主卧")],
      [],
    );
    assert.ok(fans);
    assert.deepEqual(fans.intents, []);
    assert.equal(fans.suggestions.length, 3);
  });

  it("scopes a bare category close by room id, not a shared room name", () => {
    const light = (id: string, name: string, roomId: string, roomName: string): SmartDevice => ({
      id,
      name,
      roomId,
      roomName,
      model: "yeelink.light.lamp4",
      isOnline: true,
      kind: {
        kind: "light",
        entityId: `light.${id}`,
        isOn: true,
        brightnessPercent: null,
        colorTempKelvin: null,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      },
    });
    const devices = [
      light("dev_cn", "客厅吸顶灯", "account-cn/ke_ting", "客厅"),
      light("dev_de", "客厅吊灯", "account-de/ke_ting", "客厅"),
    ];
    const withoutRoom = LocalIntentParser.parse("关灯", devices, []);
    assert.ok(withoutRoom);
    assert.deepEqual(withoutRoom.intents, []);

    const scoped = LocalIntentParser.parse("关灯", devices, [], {
      panelRoom: { id: "account-cn/ke_ting", name: "客厅" },
    });
    assert.ok(scoped);
    assert.deepEqual(scoped.intents, [
      { targetId: "dev_cn", operation: { kind: "power", isOn: false } },
    ]);
  });

  it("matches the cross-platform golden JSON corpus shared with MijiaCoreTests", () => {
    const raw = readFileSync(resolve(process.cwd(), "../Tests/Fixtures/intent_golden.json"), "utf8");
    type GoldenIntentCase = {
      utterance: string;
      expected: Array<{ targetId: string; kind: string; value: boolean | number | string }> | null;
      panelRoom?: { id: string; name: string };
      usageOrder?: string[];
      expectedReply?: string;
      candidates?: Array<{
        title: string;
        expected: Array<{ targetId: string; kind: string; value: boolean | number | string }>;
      }>;
    };
    const corpus = JSON.parse(raw) as {
      devices: SmartDevice[];
      intentCases: GoldenIntentCase[];
      catalogCases: Array<{ name: string; devices: SmartDevice[]; cases: GoldenIntentCase[] }>;
      fanSpeedMatchCases?: Array<{
        raw: string;
        options: string[];
        expected: string | null;
      }>;
      commandValidationCases: Array<{
        name: string;
        intent: { targetId: string; kind: string; value: boolean | number | string };
        expectedNormalized: { targetId: string; kind: string; value: boolean | number | string } | null;
        expectedExecutable: boolean;
        expectedEntityId: string | null;
        expectedFanPercent?: number;
      }>;
    };

    const encodeOp = (intent: { targetId: string; operation: Record<string, unknown> }) => {
      const k = String(intent.operation["kind"]);
      const val =
        intent.operation["isOn"] ??
        intent.operation["percent"] ??
        intent.operation["kelvin"] ??
        intent.operation["effect"] ??
        intent.operation["mode"] ??
        intent.operation["celsius"] ??
        intent.operation["speed"] ??
        intent.operation["enabled"] ??
        intent.operation["delta"] ??
        true;
      return { targetId: intent.targetId, kind: k, value: val };
    };

    const expectIntentCase = (item: GoldenIntentCase, devices: SmartDevice[], label: string): void => {
      const plan = LocalIntentParser.parse(item.utterance, devices, [], {
        panelRoom: item.panelRoom ?? null,
        usageOrder: item.usageOrder ?? [],
      });
      if (item.expected === null) {
        assert.equal(plan, null, label);
        return;
      }
      assert.ok(plan, `Expected plan for: ${label}`);
      assert.deepEqual(plan.intents.map(encodeOp as never), item.expected, label);
      if (item.expectedReply !== undefined) {
        assert.equal(plan.reply, item.expectedReply, label);
      }
      if (item.candidates !== undefined) {
        assert.deepEqual(
          plan.suggestions.map((suggestion) => suggestion.title),
          item.candidates.map((candidate) => candidate.title),
          label,
        );
        assert.deepEqual(
          plan.suggestions.map((suggestion) => suggestion.intents.map(encodeOp as never)),
          item.candidates.map((candidate) => candidate.expected),
          label,
        );
      }
    };

    for (const item of corpus.intentCases) {
      expectIntentCase(item, corpus.devices, item.utterance);
    }

    for (const catalog of corpus.catalogCases) {
      for (const item of catalog.cases) {
        expectIntentCase(item, catalog.devices, `${catalog.name}: ${item.utterance}`);
      }
    }

    const decodeOp = (item: { targetId: string; kind: string; value: boolean | number | string }): DeviceIntent => {
      switch (item.kind) {
        case "power": return { targetId: item.targetId, operation: { kind: "power", isOn: Boolean(item.value) } };
        case "brightness": return { targetId: item.targetId, operation: { kind: "brightness", percent: Number(item.value) } };
        case "colorTemperature": return { targetId: item.targetId, operation: { kind: "colorTemperature", kelvin: Number(item.value) } };
        case "lightEffect": return { targetId: item.targetId, operation: { kind: "lightEffect", effect: String(item.value) } };
        case "hvacMode": return { targetId: item.targetId, operation: { kind: "hvacMode", mode: String(item.value) } };
        case "targetTemperature": return { targetId: item.targetId, operation: { kind: "targetTemperature", celsius: Number(item.value) } };
        case "fanPercentage": return { targetId: item.targetId, operation: { kind: "fanPercentage", percent: Number(item.value) } };
        case "coverPosition": return { targetId: item.targetId, operation: { kind: "coverPosition", percent: Number(item.value) } };
        case "fanSpeed": return { targetId: item.targetId, operation: { kind: "fanSpeed", speed: String(item.value) } };
        case "oscillation": return { targetId: item.targetId, operation: { kind: "oscillation", enabled: Boolean(item.value) } };
        default: throw new Error(`Unknown kind: ${item.kind}`);
      }
    };

    for (const item of corpus.commandValidationCases) {
      const intent = decodeOp(item.intent);
      const dev = corpus.devices.find((d) => d.id === intent.targetId);
      assert.ok(dev, item.name);
      const normalized = IntentValidator.normalize(intent.operation, dev);
      assert.deepEqual(
        normalized ? encodeOp({ targetId: dev.id, operation: normalized as unknown as Record<string, unknown> }) : null,
        item.expectedNormalized,
        item.name,
      );
      const cmds = IntentValidator.commandsForIntent(intent, dev);
      assert.equal(cmds.length > 0, item.expectedExecutable, item.name);
      assert.equal(cmds[0]?.entityId ?? null, item.expectedEntityId, item.name);
      if (item.expectedFanPercent !== undefined) {
        assert.deepEqual(cmds, [{ kind: "setFanPercentage", entityId: item.expectedEntityId, percent: item.expectedFanPercent }], item.name);
      }
    }

    for (const item of corpus.fanSpeedMatchCases ?? []) {
      assert.equal(
        matchFanSpeed(item.raw, item.options),
        item.expected,
        `matchFanSpeed(${item.raw}, ${JSON.stringify(item.options)})`,
      );
    }
  });

  it("caps bare category candidates at four plus one 全部关掉 (#273)", () => {
    const lights: SmartDevice[] = Array.from({ length: 6 }, (_, index) => ({
      id: `light.${index}`,
      name: `测试灯${index}`,
      roomId: `room_${index}`,
      roomName: `房间${index}`,
      model: "yeelink.light.lamp4",
      isOnline: true,
      kind: {
        kind: "light",
        entityId: `light.${index}`,
        isOn: true,
        brightnessPercent: 60,
        colorTempKelvin: 4000,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      },
    }));
    const plan = LocalIntentParser.parse("关灯", lights, []);
    assert.ok(plan);
    assert.equal(plan.intents.length, 0);
    assert.equal(plan.suggestions.length, 5);
    assert.deepEqual(
      plan.suggestions.map((suggestion) => suggestion.title),
      ["关闭测试灯0", "关闭测试灯1", "关闭测试灯2", "关闭测试灯3", "全部关掉"],
    );
    assert.equal(plan.suggestions[4]?.intents.length, 6);
  });

  it("caps bare category open candidates at three plus one 全部打开 (#274)", () => {
    const dark = (index: number): SmartDevice => ({
      id: `light.${index}`,
      name: `测试灯${index}`,
      roomId: `room_${index}`,
      roomName: `房间${index}`,
      model: "yeelink.light.lamp4",
      isOnline: true,
      kind: {
        kind: "light",
        entityId: `light.${index}`,
        isOn: false,
        brightnessPercent: 60,
        colorTempKelvin: 4000,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      },
    });
    const plan = LocalIntentParser.parse("开灯", Array.from({ length: 5 }, (_, index) => dark(index)), []);
    assert.ok(plan);
    assert.equal(plan.intents.length, 0);
    assert.equal(plan.reply, "关着：测试灯0、测试灯1、测试灯2、测试灯3、测试灯4。请说出房间或设备名");
    assert.deepEqual(
      plan.suggestions.map((suggestion) => suggestion.id),
      ["bare:on:light.0", "bare:on:light.1", "bare:on:light.2", "bare:on:all"],
    );
    assert.deepEqual(
      plan.suggestions.map((suggestion) => suggestion.title),
      ["打开测试灯0", "打开测试灯1", "打开测试灯2", "全部打开"],
    );
    // 全部打开 changes every dark light, not just the three the chips could show.
    assert.deepEqual(
      plan.suggestions.at(-1)?.intents.map((intent) => intent.targetId),
      ["light.0", "light.1", "light.2", "light.3", "light.4"],
    );
  });

  it("runs the only dark light a bare 开灯 names and answers when every light is on (#274)", () => {
    const light = (id: string, isOn: boolean): SmartDevice => ({
      id,
      name: "书房台灯",
      roomId: "study",
      roomName: "书房",
      model: "yeelink.light.lamp4",
      isOnline: true,
      kind: {
        kind: "light",
        entityId: `light.${id}`,
        isOn,
        brightnessPercent: 60,
        colorTempKelvin: 4000,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      },
    });

    const single = LocalIntentParser.parse("开灯", [light("light.solo", false)], []);
    assert.ok(single);
    assert.deepEqual(single.intents, [{ targetId: "light.solo", operation: { kind: "power", isOn: true } }]);
    assert.equal(single.reply, "已打开书房台灯");
    assert.equal(single.suggestions.length, 0);

    const everyLit = LocalIntentParser.parse(
      "开灯",
      [light("light.a", true), light("light.b", true)],
      [],
    );
    assert.ok(everyLit);
    assert.deepEqual(everyLit.intents, []);
    assert.equal(everyLit.reply, "灯都开着");
    assert.equal(everyLit.suggestions.length, 0);
  });
});

type ConfirmationDeviceKind = "light" | "climate" | "fan" | "plug" | "vacuum" | "camera" | "sensor" | "cover" | "appliance";

interface ConfirmationFixtureDevice {
  readonly id: string;
  readonly name: string;
  readonly model: string;
  readonly kind: ConfirmationDeviceKind;
  readonly targetTemperature: number | null;
  readonly subtype: string | null;
  readonly heats: boolean | null;
}

interface ConfirmationFixtureRow {
  readonly id: string;
  readonly device: ConfirmationFixtureDevice | null;
  readonly operation: DeviceIntent["operation"];
  readonly confirm: boolean;
  /** #104: the row exercises `ManualControlPolicy` with this device marked as a light. */
  readonly markedAsLight: boolean;
}

interface ConfirmationFixtureDecisionRow {
  readonly id: string;
  readonly device: ConfirmationFixtureDevice | null;
  readonly operation: DeviceIntent["operation"];
  readonly confidence: number;
  readonly askWhenUnsure: boolean;
  readonly expectAutoRun: boolean;
}

interface ConfirmationFixtureFacet {
  readonly kind: FacetKind;
  readonly name: string;
  readonly serviceName: string;
  readonly value: unknown;
  readonly writesByDefault: boolean;
}

interface ConfirmationFixtureFacetRow {
  readonly id: string;
  readonly device: ConfirmationFixtureDevice;
  readonly facet: ConfirmationFixtureFacet;
  readonly value: unknown;
  readonly confirm: boolean;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isConfirmationDeviceKind(kind: string): kind is ConfirmationDeviceKind {
  return (
    kind === "light" ||
    kind === "climate" ||
    kind === "fan" ||
    kind === "plug" ||
    kind === "vacuum" ||
    kind === "camera" ||
    kind === "sensor" ||
    kind === "cover" ||
    kind === "appliance"
  );
}

function isFacetKind(kind: string): kind is FacetKind {
  return (
    kind === "toggle" ||
    kind === "select" ||
    kind === "slider" ||
    kind === "reading" ||
    kind === "button"
  );
}

function parseConfirmationOperation(raw: unknown, rowId: string): DeviceIntent["operation"] {
  if (!isRecord(raw) || typeof raw.kind !== "string") throw new Error(`${rowId} operation`);
  switch (raw.kind) {
    case "power":
      if (typeof raw.isOn !== "boolean") throw new Error(`${rowId} power`);
      return { kind: "power", isOn: raw.isOn };
    case "hvacMode":
      if (typeof raw.mode !== "string") throw new Error(`${rowId} hvacMode`);
      return { kind: "hvacMode", mode: raw.mode };
    case "targetTemperature":
      if (typeof raw.celsius !== "number") throw new Error(`${rowId} targetTemperature`);
      return { kind: "targetTemperature", celsius: raw.celsius };
    case "brightness":
      if (typeof raw.percent !== "number") throw new Error(`${rowId} brightness`);
      return { kind: "brightness", percent: raw.percent };
    case "coverPosition":
      if (typeof raw.percent !== "number") throw new Error(`${rowId} coverPosition`);
      return { kind: "coverPosition", percent: raw.percent };
    case "fanSpeed":
      if (typeof raw.speed !== "string") throw new Error(`${rowId} fanSpeed`);
      return { kind: "fanSpeed", speed: raw.speed };
    default:
      throw new Error(`${rowId} unknown operation ${raw.kind}`);
  }
}

function parseConfirmationDevice(raw: unknown, rowId: string): ConfirmationFixtureDevice {
  if (!isRecord(raw)) throw new Error(`${rowId} device`);
  const id = raw.id;
  const name = raw.name;
  const model = raw.model;
  const kind = raw.kind;
  if (typeof id !== "string" || typeof name !== "string" || typeof model !== "string" || typeof kind !== "string") {
    throw new Error(`${rowId} device fields`);
  }
  if (!isConfirmationDeviceKind(kind)) throw new Error(`${rowId} kind ${kind}`);
  const hasSetpoint = Object.prototype.hasOwnProperty.call(raw, "targetTemperature");
  const hasHeats = Object.prototype.hasOwnProperty.call(raw, "heats");
  if (kind === "climate") {
    if (!hasSetpoint || typeof raw.targetTemperature !== "number") {
      throw new Error(`${rowId} climate must include targetTemperature`);
    }
    if (hasHeats) throw new Error(`${rowId} climate must omit heats`);
    return { id, name, model, kind, targetTemperature: raw.targetTemperature, subtype: null, heats: null };
  }
  if (kind === "appliance") {
    if (!hasSetpoint || (raw.targetTemperature !== null && typeof raw.targetTemperature !== "number")) {
      throw new Error(`${rowId} appliance must include targetTemperature (or null)`);
    }
    if (!hasHeats || typeof raw.heats !== "boolean") {
      throw new Error(`${rowId} appliance must include heats`);
    }
    if (Object.prototype.hasOwnProperty.call(raw, "subtype")) throw new Error(`${rowId} appliance must omit subtype`);
    return { id, name, model, kind, targetTemperature: raw.targetTemperature, subtype: null, heats: raw.heats };
  }
  if (hasSetpoint) throw new Error(`${rowId} ${kind} must omit targetTemperature`);
  if (hasHeats) throw new Error(`${rowId} ${kind} must omit heats`);
  if (kind === "cover") {
    if (typeof raw.subtype !== "string" || raw.subtype === "") {
      throw new Error(`${rowId} cover must include subtype`);
    }
    return { id, name, model, kind, targetTemperature: null, subtype: raw.subtype, heats: null };
  }
  if (Object.prototype.hasOwnProperty.call(raw, "subtype")) throw new Error(`${rowId} ${kind} must omit subtype`);
  return { id, name, model, kind, targetTemperature: null, subtype: null, heats: null };
}

function parseConfirmationRowArray(entries: unknown, label: string): ConfirmationFixtureRow[] {
  if (!Array.isArray(entries)) throw new Error(label);
  return entries.map((entry, index) => {
    if (!isRecord(entry) || typeof entry.id !== "string") throw new Error(`${label}[${index}] id`);
    const id = entry.id;
    if (entry.role !== "pin" && entry.role !== "new") throw new Error(`${id} role`);
    if (!Object.prototype.hasOwnProperty.call(entry, "device")) throw new Error(`${id} device`);
    if (typeof entry.confirm !== "boolean") throw new Error(`${id} confirm`);
    if (entry.markedAsLight !== undefined && typeof entry.markedAsLight !== "boolean") {
      throw new Error(`${id} markedAsLight`);
    }
    return {
      id,
      device: entry.device === null ? null : parseConfirmationDevice(entry.device, id),
      operation: parseConfirmationOperation(entry.operation, id),
      confirm: entry.confirm,
      markedAsLight: entry.markedAsLight === true,
    };
  });
}

function parseConfirmationRows(raw: string): ConfirmationFixtureRow[] {
  const parsed: unknown = JSON.parse(raw);
  if (!isRecord(parsed)) throw new Error("confirmation rows");
  return parseConfirmationRowArray(parsed.rows, "confirmation rows");
}

function parseConfirmationManualRows(raw: string): ConfirmationFixtureRow[] {
  const parsed: unknown = JSON.parse(raw);
  if (!isRecord(parsed)) throw new Error("confirmation manualRows");
  return parseConfirmationRowArray(parsed.manualRows, "confirmation manualRows");
}

function parseConfirmationDecisionRows(raw: string): ConfirmationFixtureDecisionRow[] {
  const parsed: unknown = JSON.parse(raw);
  if (!isRecord(parsed) || !Array.isArray(parsed.decisionRows)) throw new Error("confirmation decisionRows");
  return parsed.decisionRows.map((entry, index) => {
    if (!isRecord(entry) || typeof entry.id !== "string") throw new Error(`decision row ${index} id`);
    const id = entry.id;
    if (!Object.prototype.hasOwnProperty.call(entry, "device")) throw new Error(`${id} device`);
    if (typeof entry.confidence !== "number") throw new Error(`${id} confidence`);
    if (typeof entry.askWhenUnsure !== "boolean") throw new Error(`${id} askWhenUnsure`);
    if (typeof entry.expectAutoRun !== "boolean") throw new Error(`${id} expectAutoRun`);
    return {
      id,
      device: entry.device === null ? null : parseConfirmationDevice(entry.device, id),
      operation: parseConfirmationOperation(entry.operation, id),
      confidence: entry.confidence,
      askWhenUnsure: entry.askWhenUnsure,
      expectAutoRun: entry.expectAutoRun,
    };
  });
}

function parseConfirmationFacet(raw: unknown, rowId: string): ConfirmationFixtureFacet {
  if (!isRecord(raw)) throw new Error(`${rowId} facet`);
  if (typeof raw.kind !== "string" || !isFacetKind(raw.kind)) throw new Error(`${rowId} facet kind`);
  if (typeof raw.name !== "string") throw new Error(`${rowId} facet name`);
  if (typeof raw.serviceName !== "string") throw new Error(`${rowId} facet serviceName`);
  if (typeof raw.writesByDefault !== "boolean") throw new Error(`${rowId} facet writesByDefault`);
  return {
    kind: raw.kind,
    name: raw.name,
    serviceName: raw.serviceName,
    value: Object.prototype.hasOwnProperty.call(raw, "value") ? raw.value : null,
    writesByDefault: raw.writesByDefault,
  };
}

function parseConfirmationFacetRows(raw: string): ConfirmationFixtureFacetRow[] {
  const parsed: unknown = JSON.parse(raw);
  if (!isRecord(parsed) || !Array.isArray(parsed.facetRows)) throw new Error("confirmation facetRows");
  return parsed.facetRows.map((entry, index) => {
    if (!isRecord(entry) || typeof entry.id !== "string") throw new Error(`facet row ${index} id`);
    const id = entry.id;
    if (!Object.prototype.hasOwnProperty.call(entry, "device") || entry.device === null) {
      throw new Error(`${id} device`);
    }
    if (typeof entry.confirm !== "boolean") throw new Error(`${id} confirm`);
    return {
      id,
      device: parseConfirmationDevice(entry.device, id),
      facet: parseConfirmationFacet(entry.facet, id),
      value: Object.prototype.hasOwnProperty.call(entry, "value") ? entry.value : null,
      confirm: entry.confirm,
    };
  });
}

function facetControlFromConfirmation(facet: ConfirmationFixtureFacet, deviceId: string): FacetControl {
  return {
    id: "2.5",
    kind: facet.kind,
    name: facet.name,
    title: null,
    serviceName: facet.serviceName,
    unit: null,
    scale: null,
    value: facet.value,
    options: [],
    range: null,
    isWritable: true,
    writesByDefault: facet.writesByDefault,
    isHighValue: true,
    target:
      facet.kind === "button"
        ? { kind: "action", entityId: `miot:${deviceId}:a2` }
        : { kind: "property", entityId: `miot:${deviceId}:2`, piid: 5 },
  };
}

function smartDeviceFromConfirmation(device: ConfirmationFixtureDevice): SmartDevice {
  const common = {
    id: device.id,
    name: device.name,
    roomId: "room",
    roomName: "房间",
    model: device.model,
    isOnline: true,
  };
  switch (device.kind) {
    case "light":
      return {
        ...common,
        kind: {
          kind: "light",
          entityId: "e",
          isOn: false,
          brightnessPercent: null,
          colorTempKelvin: null,
          minKelvin: 2700,
          maxKelvin: 6500,
          currentEffect: null,
          availableEffects: [],
        },
      };
    case "climate": {
      if (device.targetTemperature === null) throw new Error(`${device.id} climate setpoint`);
      return {
        ...common,
        kind: {
          kind: "climate",
          entityId: "e",
          isOn: false,
          hvacMode: "off",
          availableModes: ["off", "heat", "cool", "auto"],
          targetTemperature: device.targetTemperature,
          currentTemperature: null,
          minTemp: 16,
          maxTemp: 80,
          step: 1,
          fanMode: null,
          availableFanModes: [],
        },
      };
    }
    case "fan":
      return {
        ...common,
        kind: {
          kind: "fan",
          entityId: "e",
          isOn: false,
          percentage: null,
          presetMode: null,
          availablePresetModes: [],
          isOscillating: null,
          pm25Density: null,
          airQuality: null,
          temperature: null,
          humidity: null,
          filterLifePercent: null,
        },
      };
    case "plug":
      return {
        ...common,
        kind: {
          kind: "plug",
          switchEntityId: "e",
          isOn: false,
          powerWatts: null,
          childLockEntityId: null,
          isChildLocked: false,
        },
      };
    case "vacuum":
      return {
        ...common,
        kind: {
          kind: "vacuum",
          entityId: "e",
          status: "idle",
          battery: null,
          modeEntityId: null,
          currentMode: null,
          availableModes: [],
        },
      };
    case "camera":
      return {
        ...common,
        kind: {
          kind: "camera",
          entityId: "e",
          isOn: false,
          nightShot: null,
          availableNightShots: [],
          motionDetectionEntityId: null,
          isMotionDetectionOn: null,
          streamEntityId: null,
        },
      };
    case "sensor":
      return {
        ...common,
        kind: {
          kind: "sensor",
          temperature: null,
          humidity: null,
          battery: null,
          statusText: null,
        },
      };
    case "cover": {
      const subtype = device.subtype;
      if (subtype === null) throw new Error(`${device.id} cover subtype`);
      const coverSubtype: "curtain" | "window-opener" | "garage-door" | "clothes-airer" =
        subtype === "curtain" || subtype === "window-opener" || subtype === "garage-door" || subtype === "clothes-airer"
          ? subtype
          : "window-opener";
      return {
        ...common,
        kind: {
          kind: "cover",
          entityId: "e",
          subtype: coverSubtype,
          positionPercent: 0,
          positionWritable: true,
          openDescription: "Open",
          closeDescription: "Close",
          pauseDescription: "Pause",
          batteryPercent: null,
          faultText: null,
          motion: "stopped",
        },
      };
    }
    case "appliance": {
      if (device.heats === null) throw new Error(`${device.id} appliance heats`);
      return {
        ...common,
        kind: {
          kind: "appliance",
          entityId: `miot:${device.id}:2`,
          isOn: true,
          powerPresent: true,
          powerWritable: true,
          currentMode: null,
          availableModes: [],
          modeWritable: false,
          targetTemperature: device.targetTemperature,
          currentTemperature: null,
          minTemp: 0,
          maxTemp: 80,
          step: 1,
          temperatureWritable: device.targetTemperature !== null,
          statusText: null,
          faultText: null,
          remainingMinutes: null,
          startAction: null,
          pauseAction: null,
          stopAction: null,
          powerEntityId: `miot:${device.id}:2`,
          modeEntityId: `miot:${device.id}:2`,
          temperatureEntityId: `miot:${device.id}:2`,
          light: null,
          fanLevel: null,
          currentHumidity: null,
          symbolName: null,
          roomReading: false,
          heats: device.heats,
        },
      };
    }
    default: {
      const unreachable: never = device.kind;
      return unreachable;
    }
  }
}

it("matches the shared confirmation table in confirmation_golden.json", () => {
  const raw = readFileSync(resolve(process.cwd(), "../Tests/Fixtures/confirmation_golden.json"), "utf8");
  const rows = parseConfirmationRows(raw);
  assert.equal(rows.length, 103);
  assert.equal(new Set(rows.map((row) => row.id)).size, rows.length);
  for (const row of rows) {
    if (row.device) assert.equal(row.device.id, row.id, row.id);
    const devices = row.device ? [smartDeviceFromConfirmation(row.device)] : [];
    const intent: DeviceIntent = { targetId: row.device?.id ?? "missing", operation: row.operation };
    if (row.markedAsLight) {
      // #104: `markedAsLight` rows exercise the manual policy's single decision point with the
      // device marked as an ordinary light; the model hazard table is deliberately not asserted.
      const marks = new Set(row.device ? [row.device.id] : []);
      assert.equal(
        ManualControlPolicy.requiresConfirmation(intent, devices, marks),
        row.confirm,
        row.id,
      );
      continue;
    }
    assert.equal(ModelActionPolicy.needsConfirmation(intent, devices), row.confirm, row.id);
    if (row.device?.kind === "sensor") {
      assert.deepEqual(IntentValidator.sanitize([intent], devices, []), [], row.id);
    }
  }

  // #180: the plain-language "ask me when unsure" policy shares the same fixture. Windows keeps
  // the preference on by default; this asserts both the opt-out branch and that hazard rules win.
  const decisionRows = parseConfirmationDecisionRows(raw);
  assert.equal(decisionRows.length, 4);
  assert.equal(new Set(decisionRows.map((row) => row.id)).size, decisionRows.length);
  for (const row of decisionRows) {
    const devices = row.device ? [smartDeviceFromConfirmation(row.device)] : [];
    const intent: DeviceIntent = { targetId: row.device?.id ?? "missing", operation: row.operation };
    const decision = ModelActionPolicy.decide(
      devices,
      [],
      { actions: [{ intent, confidence: row.confidence, primaryChoice: true }] },
      { askWhenUnsure: row.askWhenUnsure }
    );
    assert.deepEqual(decision.intents, row.expectAutoRun ? [intent] : [], row.id);
    if (!row.expectAutoRun) assert.ok(decision.suggestions.length > 0, row.id);
  }

  const facetRows = parseConfirmationFacetRows(raw);
  assert.equal(facetRows.length, 12);
  assert.equal(new Set(facetRows.map((row) => row.id)).size, facetRows.length);
  for (const row of facetRows) {
    assert.equal(row.device.id, row.id, row.id);
    const device = smartDeviceFromConfirmation(row.device);
    const facet = facetControlFromConfirmation(row.facet, device.id);
    assert.equal(ManualControlPolicy.facetRequiresConfirmation(facet, row.value, device), row.confirm, row.id);
  }

  const manualRows = parseConfirmationManualRows(raw);
  assert.equal(manualRows.length, 4);
  assert.equal(new Set(manualRows.map((row) => row.id)).size, manualRows.length);
  for (const row of manualRows) {
    if (row.device) assert.equal(row.device.id, row.id, row.id);
    const devices = row.device ? [smartDeviceFromConfirmation(row.device)] : [];
    const intent: DeviceIntent = { targetId: row.device?.id ?? "missing", operation: row.operation };
    assert.equal(ManualControlPolicy.requiresConfirmation(intent, devices, new Set()), row.confirm, row.id);
  }
});

it("marks a wall switch as a light at the single confirmation decision point; stale marks never widen (#104)", () => {
  const wallPlugKind: Extract<SmartDevice["kind"], { kind: "plug" }> = {
    kind: "plug",
    switchEntityId: "switch.wall",
    isOn: false,
    powerWatts: null,
    childLockEntityId: null,
    isChildLocked: false,
  };
  const wall: SmartDevice = {
    id: "sw_wall_mark",
    name: "左键",
    roomId: "hall",
    roomName: "玄关",
    model: "lumi.switch.b1nacn02",
    isOnline: true,
    kind: wallPlugKind,
  };
  assert.equal(ManualControlPolicy.wallSwitchMayControlLight(wall), true);
  const marks = new Set([wall.id]);
  const confirm = (devices: readonly SmartDevice[], marked: ReadonlySet<string>): boolean =>
    ManualControlPolicy.requiresConfirmation(
      { targetId: devices[0]!.id, operation: { kind: "power", isOn: true } },
      devices,
      marked,
    );

  // Unmarked keeps the existing hazard; marked runs primary power directly, like a rename with 「灯」.
  assert.equal(confirm([wall], new Set()), true);
  assert.equal(confirm([wall], marks), false);

  // Marks only affect primary power: auxiliary switch facets and non-power operations stay gated.
  assert.equal(
    ManualControlPolicy.requiresConfirmation(
      { targetId: wall.id, operation: { kind: "brightness", percent: 50 } },
      [wall],
      marks,
    ),
    false,
  );
  const auxSwitchFacet: FacetControl = {
    id: "3.1",
    kind: "toggle",
    name: "on",
    title: "右键",
    serviceName: "switch",
    unit: null,
    scale: null,
    value: false,
    options: [],
    range: null,
    isWritable: true,
    writesByDefault: true,
    isHighValue: false,
    target: { kind: "property", entityId: "miot:sw_wall_mark:3", piid: 1 },
  };
  const backing = new Map<string, string>();
  setSwitchLightMarkStorage({
    length: 0,
    clear: () => void backing.clear(),
    getItem: (key: string) => (backing.has(key) ? backing.get(key)! : null),
    key: () => null,
    removeItem: (key: string) => void backing.delete(key),
    setItem: (key: string, value: string) => void backing.set(key, value),
  });
  try {
    markSwitchAsLight(wall.id);
    assert.equal(
      ManualControlPolicy.facetRequiresConfirmation(auxSwitchFacet, true, wall),
      true,
      "marked wall switch still confirms auxiliary switch facets",
    );
  } finally {
    setSwitchLightMarkStorage(undefined);
  }

  // Stale marks never widen: a real plug, a garage cover, a heater, a UV lamp and a momentary
  // button entity keep asking even when their id carries an old mark.
  const stale = new Set(["sw_plug_stale", "cover_garage_stale", "heater_stale", "sw_uv_stale", "sw_button_stale"]);
  const socket: SmartDevice = {
    ...wall,
    id: "sw_plug_stale",
    name: "书房插座",
    model: "cuco.plug.v3",
    kind: { ...wallPlugKind, switchEntityId: "switch.plug" },
  };
  const garage: SmartDevice = {
    ...wall,
    id: "cover_garage_stale",
    name: "地下车库门",
    model: "lumi.curtain.v1",
    kind: {
      kind: "cover",
      entityId: "cover.garage",
      subtype: "garage-door",
      positionPercent: 0,
      positionWritable: true,
      openDescription: "Open",
      closeDescription: "Close",
      pauseDescription: "Pause",
      batteryPercent: null,
      faultText: null,
      motion: "stopped",
    },
  };
  const heater: SmartDevice = {
    ...wall,
    id: "heater_stale",
    name: "次卧取暖器",
    model: "zhimi.heater.za2",
    kind: {
      kind: "climate",
      entityId: "climate.heater",
      isOn: false,
      hvacMode: "off",
      availableModes: ["off", "heat"],
      targetTemperature: 20,
      currentTemperature: null,
      minTemp: 16,
      maxTemp: 30,
      step: 1,
      fanMode: null,
      availableFanModes: [],
    },
  };
  const uv: SmartDevice = { ...wall, id: "sw_uv_stale", name: "杀菌灯" };
  const button: SmartDevice = {
    ...wall,
    id: "sw_button_stale",
    kind: { ...wallPlugKind, switchEntityId: "button.left" },
  };
  assert.equal(ManualControlPolicy.wallSwitchMayControlLight(socket), false);
  assert.equal(ManualControlPolicy.wallSwitchMayControlLight(uv), false);
  assert.equal(ManualControlPolicy.wallSwitchMayControlLight(button), false);
  for (const dev of [socket, garage, heater, uv, button]) {
    assert.equal(confirm([dev], stale), true, `${dev.id} still asks with a stale mark`);
  }
});

it("persists the switch-light mark per device id in an isolated storage (#104)", () => {
  const backing = new Map<string, string>();
  setSwitchLightMarkStorage({
    length: 0,
    clear: () => void backing.clear(),
    getItem: (key: string) => (backing.has(key) ? backing.get(key)! : null),
    key: () => null,
    removeItem: (key: string) => void backing.delete(key),
    setItem: (key: string, value: string) => void backing.set(key, value),
  });
  try {
    assert.equal(isSwitchMarkedAsLight("sw_persist"), false);
    markSwitchAsLight("sw_persist");
    assert.equal(isSwitchMarkedAsLight("sw_persist"), true);
    assert.equal(switchLightMarkIds().has("sw_persist"), true);

    unmarkSwitchAsLight("sw_persist");
    assert.equal(isSwitchMarkedAsLight("sw_persist"), false);
    // Unmarking a missing id keeps the storage valid JSON.
    unmarkSwitchAsLight("sw_persist");
    assert.equal(isSwitchMarkedAsLight("sw_persist"), false);

    // Corrupt storage degrades to "nothing is marked" instead of throwing.
    backing.set(SWITCH_LIGHT_MARKS_STORAGE_KEY, "{not json");
    assert.equal(isSwitchMarkedAsLight("sw_persist"), false);
    markSwitchAsLight("sw_persist");
    assert.equal(isSwitchMarkedAsLight("sw_persist"), true);
  } finally {
    setSwitchLightMarkStorage(undefined);
  }
});

it("manual controls stay direct when they end a hazard (#143, #274)", () => {
  const plug: SmartDevice = {
    id: "dev_plug",
    name: "书房插座",
    roomId: "study",
    roomName: "书房",
    model: "cuco.plug.v3",
    isOnline: true,
    kind: {
      kind: "plug",
      switchEntityId: "switch.plug",
      isOn: true,
      powerWatts: null,
      childLockEntityId: null,
      isChildLocked: false,
    },
  };
  const heater: SmartDevice = {
    id: "dev_heater",
    name: "书房电暖器",
    roomId: "study",
    roomName: "书房",
    model: "zhimi.heater.za2",
    isOnline: true,
    kind: {
      kind: "climate",
      entityId: "climate.heater",
      isOn: true,
      hvacMode: "heat",
      availableModes: ["off", "heat"],
      targetTemperature: 20,
      currentTemperature: null,
      minTemp: 18,
      maxTemp: 28,
      step: 1,
      fanMode: null,
      availableFanModes: [],
    },
  };
  const devices = [plug, heater];
  const confirm = (device: SmartDevice, operation: DeviceIntent["operation"]): boolean =>
    ManualControlPolicy.requiresConfirmation({ targetId: device.id, operation }, devices);

  assert.equal(confirm(plug, { kind: "power", isOn: true }), true);
  assert.equal(confirm(plug, { kind: "power", isOn: false }), false);
  assert.equal(confirm(heater, { kind: "power", isOn: true }), true);
  assert.equal(confirm(heater, { kind: "hvacMode", mode: "off" }), false);
  assert.equal(confirm(heater, { kind: "hvacMode", mode: "OFF" }), false);
  assert.equal(confirm(heater, { kind: "hvacMode", mode: "Off" }), false);
  assert.equal(confirm(heater, { kind: "hvacMode", mode: "Heat" }), true);
  assert.equal(confirm(heater, { kind: "hvacMode", mode: "Idle" }), true);
  assert.equal(confirm(heater, { kind: "hvacMode", mode: "Standby" }), true);
});

it("manual controls do not exempt covers from the off shortcut; unknown targets are low risk (#143)", () => {
  const base = { roomId: "door", roomName: "门口", isOnline: true };
  const garageKind: CoverSpec = {
    kind: "cover",
    entityId: "cover.garage",
    subtype: "garage-door",
    positionPercent: 100,
    positionWritable: true,
    openDescription: "Open",
    closeDescription: "Close",
    pauseDescription: "Pause",
    batteryPercent: null,
    faultText: null,
    motion: "stopped",
  };
  const garage: SmartDevice = {
    ...base,
    id: "garage",
    name: "车库门",
    model: "hmpace.wallswitch.v1",
    kind: garageKind,
  };
  const curtain: SmartDevice = {
    ...garage,
    id: "curtain",
    name: "客厅窗帘",
    kind: { ...garageKind, entityId: "cover.curtain", subtype: "curtain" },
  };
  const heater: SmartDevice = {
    ...base,
    id: "heater",
    name: "书房电暖器",
    model: "zhimi.heater.za2",
    kind: {
      kind: "climate",
      entityId: "climate.heater",
      isOn: false,
      hvacMode: "off",
      availableModes: ["off", "heat"],
      targetTemperature: 20,
      currentTemperature: null,
      minTemp: 18,
      maxTemp: 28,
      step: 1,
      fanMode: null,
      availableFanModes: [],
    },
  };
  const devices = [garage, curtain, heater];
  const confirm = (device: SmartDevice, operation: DeviceIntent["operation"]): boolean =>
    ManualControlPolicy.requiresConfirmation({ targetId: device.id, operation }, devices);

  // Closing a garage door is itself hazardous, so the cover exemption from "off is safe" holds.
  assert.equal(confirm(garage, { kind: "power", isOn: false }), true);
  assert.equal(confirm(garage, { kind: "power", isOn: true }), true);
  // A curtain has no hazard at all; an unknown target cannot be hazardous.
  assert.equal(confirm(curtain, { kind: "power", isOn: false }), false);
  assert.equal(
    ManualControlPolicy.requiresConfirmation({ targetId: "missing", operation: { kind: "power", isOn: true } }, devices),
    false,
  );
  // A heater temperature change always asks, in either direction.
  assert.equal(confirm(heater, { kind: "targetTemperature", celsius: 22 }), true);
  assert.equal(confirm(heater, { kind: "targetTemperature", celsius: 18 }), true);
});

it("classifies switched lights on plug cards as light while excluding hazardous plug names and models", () => {
  const makePlug = (
    id: string,
    name: string,
    model = "lumi.switch.b1nacn02",
    overrides: {
      roomId?: string;
      roomName?: string;
      isOn?: boolean;
      switchEntityId?: string;
      powerWritable?: boolean;
    } = {},
  ): SmartDevice => ({
    id,
    name,
    roomId: overrides.roomId ?? "kitchen",
    roomName: overrides.roomName ?? "厨房",
    model,
    isOnline: true,
    kind: {
      kind: "plug",
      switchEntityId: overrides.switchEntityId ?? `switch.${id}`,
      isOn: overrides.isOn ?? true,
      powerWatts: null,
      childLockEntityId: null,
      isChildLocked: false,
      ...(overrides.powerWritable !== undefined ? { powerWritable: overrides.powerWritable } : {}),
    },
  });

  // Positive switched lights
  const positives: SmartDevice[] = [
    makePlug("sw_kitchen", "厨房灯", "lumi.switch.b1nacn02"),
    makePlug("sw_downlight", "筒灯", "lemesh.switch.sw2f12"),
    makePlug("sw_en", "Kitchen Light", "switch.kitchen_light"),
    makePlug("sw_warm_strip", "暖光灯带", "cuco.plug.cp1"),
    makePlug("sw_illumination", "厨房照明", "090615.switch.09dh1"),
    makePlug("sw_kitchen_trad", "廚房燈", "lumi.switch.b1nacn02"),
    makePlug("sw_living_ceiling_trad", "客廳吸頂燈", "lumi.switch.b1nacn02"),
    makePlug("sw_hall_lighting_trad", "玄關照明燈", "090615.switch.09dh1"),
  ];
  assert.equal(TRAD_CHARS.length, SIMP_CHARS.length);
  assert.equal(new Set(Array.from(TRAD_CHARS)).size, Array.from(TRAD_CHARS).length);

  for (const dev of positives) {
    assert.equal(isSwitchedLightDevice(dev), true, `isSwitchedLightDevice(${dev.name})`);
    assert.equal(deviceCategory(dev), "light", `deviceCategory(${dev.name})`);
    assert.equal(assistantDeviceCategory(dev), "light", `assistantDeviceCategory(${dev.name})`);
    assert.equal(
      ManualControlPolicy.requiresConfirmation(
        { targetId: dev.id, operation: { kind: "power", isOn: true } },
        [dev],
      ),
      false,
      `ManualControlPolicy ON (${dev.name})`,
    );
    assert.equal(
      ManualControlPolicy.requiresConfirmation(
        { targetId: dev.id, operation: { kind: "power", isOn: false } },
        [dev],
      ),
      false,
      `ManualControlPolicy OFF (${dev.name})`,
    );
    const decisionOff = ModelActionPolicy.decide(
      [dev],
      [],
      { actions: [{ intent: { targetId: dev.id, operation: { kind: "power", isOn: false } }, confidence: 0.95, primaryChoice: true }] },
    );
    assert.equal(decisionOff.intents.length, 1, `ModelActionPolicy auto-runs OFF (${dev.name})`);
    assert.equal(decisionOff.suggestions.length, 0, `ModelActionPolicy no suggestion OFF (${dev.name})`);
    const decisionOn = ModelActionPolicy.decide(
      [dev],
      [],
      { actions: [{ intent: { targetId: dev.id, operation: { kind: "power", isOn: true } }, confidence: 0.95, primaryChoice: true }] },
    );
    assert.equal(decisionOn.intents.length, 1, `ModelActionPolicy auto-runs ON (${dev.name})`);
    assert.equal(decisionOn.suggestions.length, 0, `ModelActionPolicy no suggestion ON (${dev.name})`);
  }

  const kitchenLight = positives[0]!;

  // LocalIntentParser parses explicit, room-light, and bare-light commands on switched lights
  const directOff = LocalIntentParser.parse("关厨房灯", [kitchenLight], []);
  assert.deepEqual(directOff?.intents, [{ targetId: kitchenLight.id, operation: { kind: "power", isOn: false } }]);
  const roomOff = LocalIntentParser.parse("把厨房的灯关了", [kitchenLight], []);
  assert.deepEqual(roomOff?.intents, [{ targetId: kitchenLight.id, operation: { kind: "power", isOn: false } }]);
  const bareOff = LocalIntentParser.parse("关灯", [kitchenLight], []);
  assert.deepEqual(bareOff?.intents, [{ targetId: kitchenLight.id, operation: { kind: "power", isOn: false } }]);

  // HA auxiliary facets: switched light has isHighRiskHADevice === false so low-risk facet writesByDefault === true
  const haHome = HomeAssistantSynthesizer.synthesize({
    areas: [{ area_id: "kitchen", name: "厨房" }],
    devices: [
      { id: "ha_sw_light", name: "厨房灯", area_id: "kitchen", model: "lumi.switch.b1nacn02" },
      { id: "ha_real_plug", name: "厨房插座", area_id: "kitchen", model: "cuco.plug.cp1" },
    ],
    entities: [
      { entity_id: "switch.kitchen_light", device_id: "ha_sw_light" },
      { entity_id: "switch.kitchen_light_indicator", device_id: "ha_sw_light" },
      { entity_id: "switch.kitchen_plug", device_id: "ha_real_plug" },
      { entity_id: "switch.kitchen_plug_indicator", device_id: "ha_real_plug" },
    ],
    states: [
      { entity_id: "switch.kitchen_light", state: "on", attributes: { friendly_name: "厨房灯" } },
      { entity_id: "switch.kitchen_light_indicator", state: "on", attributes: { friendly_name: "指示灯" } },
      { entity_id: "switch.kitchen_plug", state: "on", attributes: { friendly_name: "厨房插座" } },
      { entity_id: "switch.kitchen_plug_indicator", state: "on", attributes: { friendly_name: "指示灯" } },
    ],
  });
  const haLightFacet = haHome.deviceFacets?.["ha_sw_light"]?.find((f) => f.id === "switch.kitchen_light_indicator");
  const haPlugFacet = haHome.deviceFacets?.["ha_real_plug"]?.find((f) => f.id === "switch.kitchen_plug_indicator");
  assert.equal(haLightFacet?.writesByDefault, true, "HA switched light low-risk auxiliary facet writesByDefault");
  assert.equal(haPlugFacet?.writesByDefault, false, "HA real plug auxiliary facet remains guarded");

  // Negatives on plug: must remain "plug" and high-risk
  const negatives: SmartDevice[] = [
    makePlug("neg_uv_zh", "紫外线杀菌灯"),
    makePlug("neg_uv_en", "UV灯"),
    makePlug("neg_bath", "浴霸取暖灯"),
    makePlug("neg_ir", "红外烤灯"),
    makePlug("neg_mosquito", "灭蚊灯"),
    makePlug("neg_indicator", "路由器指示灯"),
    makePlug("neg_outlet_zh", "台灯插座"),
    makePlug("neg_outlet_en", "Desk Lamp Outlet"),
    makePlug("neg_uv_trad", "紫外線殺菌燈"),
    makePlug("neg_bath_trad", "浴霸取暖燈"),
    makePlug("neg_ir_trad", "紅外烤燈"),
    makePlug("neg_mosquito_trad", "滅蚊燈"),
    makePlug("neg_mosquito_repel_trad", "驅蚊燈"),
    makePlug("neg_indicator_trad", "路由器指示燈"),
    makePlug("neg_signal_trad", "信號燈"),
    makePlug("neg_xunhao_trad", "訊號燈"),
    makePlug("neg_outlet_trad", "檯燈插座"),
    makePlug("neg_ext_cord_trad", "延長線燈"),
    makePlug("neg_electric_heat_trad", "電暖燈"),
    makePlug("neg_healthpot_trad", "養生壺燈"),
    makePlug("neg_rice_cooker_trad", "電飯鍋燈"),
    makePlug("neg_stove_heater_trad", "暖爐燈"),
    makePlug("neg_bath_hot_air_trad", "浴室熱風燈"),
    makePlug("neg_dryer_trad", "烘乾機燈"),
    makePlug("neg_bug_zapper_trad", "滅蟲燈"),
    makePlug("neg_warning_trad", "警示燈"),
    makePlug("neg_alarm_trad", "警報燈"),
    makePlug("neg_smart_plug_trad", "智能插頭燈"),
    makePlug("neg_adapter_trad", "轉接頭燈"),
    makePlug("neg_rolling_door_trad", "鐵捲門燈"),
    makePlug("neg_uvc_trad", "UVC燈"),
    makePlug("neg_button", "厨房灯", "lumi.switch.b1nacn02", { switchEntityId: "button.kitchen_light" }),
    makePlug("neg_ro", "厨房灯", "lumi.switch.b1nacn02", { powerWritable: false }),
    makePlug("neg_oven_model", "厨房灯", "chunmi.oven.s1"),
  ];

  for (const dev of negatives) {
    assert.equal(isSwitchedLightDevice(dev), false, `negative isSwitchedLightDevice(${dev.id}:${dev.name})`);
    assert.equal(deviceCategory(dev), "plug", `negative deviceCategory(${dev.id}:${dev.name})`);
    assert.equal(assistantDeviceCategory(dev), "plug", `negative assistantDeviceCategory(${dev.id}:${dev.name})`);
    if (dev.kind.kind === "plug" && dev.kind.powerWritable !== false) {
      assert.equal(
        ManualControlPolicy.requiresConfirmation(
          { targetId: dev.id, operation: { kind: "power", isOn: true } },
          [dev],
        ),
        true,
        `negative ManualControlPolicy ON (${dev.id}:${dev.name})`,
      );
      const decision = ModelActionPolicy.decide(
        [dev],
        [],
        { actions: [{ intent: { targetId: dev.id, operation: { kind: "power", isOn: false } }, confidence: 0.95, primaryChoice: true }] },
      );
      assert.equal(decision.intents.length, 0, `negative ModelActionPolicy holds OFF (${dev.id}:${dev.name})`);
    }
  }
});

it("shows a rename hint only for a default-named wall switch and does not change confirmation (#104)", () => {
  const plug = (
    id: string,
    name: string,
    model: string,
    overrides: { switchEntityId?: string; powerWritable?: boolean } = {},
  ): SmartDevice => ({
    id,
    name,
    roomId: "hall",
    roomName: "玄关",
    model,
    isOnline: true,
    kind: {
      kind: "plug",
      switchEntityId: overrides.switchEntityId ?? `switch.${id}`,
      isOn: false,
      powerWatts: null,
      childLockEntityId: null,
      isChildLocked: false,
      ...(overrides.powerWritable !== undefined ? { powerWritable: overrides.powerWritable } : {}),
    },
  });
  const confirms = (dev: SmartDevice, isOn: boolean) =>
    ManualControlPolicy.requiresConfirmation({ targetId: dev.id, operation: { kind: "power", isOn } }, [dev]);
  const hintOf = (dev: SmartDevice) => ManualControlPolicy.wallSwitchLightHint(dev);

  const walls = [
    plug("left", "左键", "lumi.switch.b1nacn02"),
    plug("middle", "中键", "lumi.switch.b2nacn02"),
    plug("right", "右键", "lemesh.switch.sw2f12"),
    plug("channel", "一路开关", "090615.switch.09dh1"),
  ];
  for (const dev of walls) {
    assert.equal(confirms(dev, true), true, `${dev.name} still confirms`);
    assert.equal(confirms(dev, false), false, `${dev.name} off stays direct`);
    assert.match(hintOf(dev) ?? "", /加上「灯」/);
    assert.doesNotMatch(hintOf(dev) ?? "", /这是灯，以后不再询问/);
    assert.match(ManualControlPolicy.wallSwitchMarkPromptHint(dev) ?? "", /这是灯，以后不再询问/);
  }

  const silent = [
    plug("socket", "书房插座", "cuco.plug.v3"),
    plug("heater-plug", "取暖器插座", "chuangmi.plug.212a01"),
    plug("named-switch", "一路开关", "cuco.plug.cp1"),
    plug("uv", "杀菌灯", "lumi.switch.b1nacn02"),
    plug("bath", "浴霸取暖灯", "lumi.switch.b1nacn02"),
    plug("button", "左键", "lumi.switch.b1nacn02", { switchEntityId: "button.left" }),
    plug("breaker", "左键", "lumi.switch.b1nacn02", { powerWritable: false }),
    plug("oven", "左键", "chunmi.oven.s1"),
    plug("already", "厨房灯", "lumi.switch.b1nacn02"),
  ];
  for (const dev of silent) {
    assert.equal(hintOf(dev), null, `${dev.name} (${dev.model}) has no rename hint`);
    assert.equal(ManualControlPolicy.wallSwitchMarkPromptHint(dev), null, `${dev.name} (${dev.model}) has no mark prompt hint`);
    assert.equal(confirms(dev, true), dev.name !== "厨房灯", `${dev.name} confirmation unchanged`);
  }

  const heater: SmartDevice = {
    id: "heater",
    name: "电暖器",
    roomId: "study",
    roomName: "书房",
    model: "xiaomi.heater.v1",
    isOnline: true,
    kind: {
      kind: "climate",
      entityId: "climate.heater",
      isOn: false,
      hvacMode: "off",
      availableModes: ["off", "heat"],
      targetTemperature: 22,
      currentTemperature: null,
      minTemp: 16,
      maxTemp: 30,
      step: 1,
      fanMode: null,
      availableFanModes: [],
    },
  };
  assert.equal(confirms(heater, true), true);
  assert.equal(hintOf(heater), null);
  assert.equal(ManualControlPolicy.wallSwitchMarkPromptHint(heater), null);
  assert.equal(
    ManualControlPolicy.wallSwitchLightHintForIntents(
      [
        { targetId: walls[0]!.id, operation: { kind: "power", isOn: true } },
        { targetId: heater.id, operation: { kind: "power", isOn: true } },
      ],
      [...walls, heater],
    ),
    null,
    "a heater in the same confirmation hides the switch hint",
  );

  const left = walls[0]!;
  try {
    for (const language of ["zh-Hans", "zh-Hant", "en"] as const) {
      setLanguage(language);
      const hint = hintOf(left) ?? "";
      const keywords = [...hint.matchAll(/[「“]([^」”]+)[」”]/g)].map((match) => match[1]!);
      assert.ok(keywords.length > 0, `${language} hint names a keyword: ${hint}`);
      for (const keyword of keywords) {
        const renamed = { ...left, name: `${left.name} ${keyword}` };
        assert.equal(isSwitchedLightDevice(renamed), true, `${language} keyword ${keyword} is a light name`);
        assert.equal(confirms(renamed, true), false, `${language} keyword ${keyword} stops the confirmation`);
      }
    }
  } finally {
    setLanguage("zh-Hans");
  }
});

it("hasDetailDrawer mirrors the macOS card table and never opens an empty drawer", () => {
  const device = (id: string, kind: SmartDevice["kind"]): SmartDevice => ({
    id,
    name: id,
    roomId: "study",
    roomName: "书房",
    model: `fixture.${id}`,
    isOnline: true,
    kind,
  });
  const facet = (): FacetControl => ({
    id: "2.1",
    kind: "toggle",
    name: "on",
    title: null,
    serviceName: "switch",
    unit: null,
    scale: null,
    value: true,
    options: [],
    range: null,
    isWritable: true,
    writesByDefault: true,
    isHighValue: false,
    target: { kind: "property", entityId: "miot:facet:2", piid: 1 },
  });
  const applianceKind = (
    overrides: Partial<Extract<SmartDevice["kind"], { kind: "appliance" }>> = {},
  ): Extract<SmartDevice["kind"], { kind: "appliance" }> => ({
    kind: "appliance",
    entityId: "a",
    isOn: false,
    powerPresent: true,
    powerWritable: true,
    currentMode: null,
    availableModes: [],
    modeWritable: false,
    targetTemperature: null,
    currentTemperature: null,
    minTemp: 0,
    maxTemp: 0,
    step: 1,
    temperatureWritable: false,
    statusText: null,
    faultText: null,
    remainingMinutes: null,
    startAction: null,
    pauseAction: null,
    stopAction: null,
    powerEntityId: "a",
    modeEntityId: "a",
    temperatureEntityId: "a",
    light: null,
    fanLevel: null,
    currentHumidity: null,
    symbolName: null,
    roomReading: false,
    heats: false,
    ...overrides,
  });
  const table: Array<[string, SmartDevice, boolean]> = [
    ["light with no writable control", device("light-off", { kind: "light", entityId: "l", isOn: false, brightnessPercent: 50, colorTempKelvin: 4000, minKelvin: 2700, maxKelvin: 6500, currentEffect: null, availableEffects: [], brightnessWritable: false, colorWritable: false }), false],
    ["light with effects", device("light-fx", { kind: "light", entityId: "l", isOn: false, brightnessPercent: null, colorTempKelvin: null, minKelvin: 2700, maxKelvin: 6500, currentEffect: null, availableEffects: ["Night"], brightnessWritable: false, colorWritable: false }), true],
    ["climate with fan speed only", device("climate-fan", { kind: "climate", entityId: "c", isOn: true, hvacMode: "fan_only", availableModes: [], targetTemperature: 25, currentTemperature: null, minTemp: 16, maxTemp: 30, step: 1, fanMode: "Low", availableFanModes: ["Low"], temperatureWritable: false }), true],
    ["climate with nothing writable", device("climate-ro", { kind: "climate", entityId: "miot:c", isOn: false, hvacMode: "off", availableModes: [], targetTemperature: 25, currentTemperature: null, minTemp: 16, maxTemp: 30, step: 1, fanMode: null, availableFanModes: [], temperatureWritable: false }), false],
    ["climate with only an off mode", device("climate-off", { kind: "climate", entityId: "miot:c", isOn: false, hvacMode: "off", availableModes: ["off"], targetTemperature: 25, currentTemperature: null, minTemp: 16, maxTemp: 30, step: 1, fanMode: null, availableFanModes: [], temperatureWritable: false, powerWritable: false }), false],
    ["climate with swing modes only", device("climate-swing", { kind: "climate", entityId: "miot:c", isOn: true, hvacMode: "off", availableModes: ["off"], targetTemperature: 25, currentTemperature: null, minTemp: 16, maxTemp: 30, step: 1, fanMode: null, availableFanModes: [], swingMode: "vertical", availableSwingModes: ["off", "vertical"], temperatureWritable: false, powerWritable: false }), true],
    ["fan with no controls", device("fan-bare", { kind: "fan", entityId: "f", isOn: false, percentage: null, presetMode: null, availablePresetModes: [], isOscillating: null, speedWritable: false, swingWritable: false }), false],
    ["fan with a preset", device("fan-preset", { kind: "fan", entityId: "f", isOn: false, percentage: null, presetMode: null, availablePresetModes: ["Auto"], isOscillating: null }), true],
    ["vacuum with actions", device("vac", { kind: "vacuum", entityId: "v", status: "docked", battery: 90, modeEntityId: null, currentMode: null, availableModes: [] }), true],
    ["vacuum with actions disabled", device("vac-ro", { kind: "vacuum", entityId: "v", status: "docked", battery: 90, modeEntityId: null, currentMode: null, availableModes: [], actionsWritable: false }), false],
    ["read-only camera", device("cam", { kind: "camera", entityId: "cam", isOn: true, nightShot: null, availableNightShots: [], motionDetectionEntityId: null, isMotionDetectionOn: null, streamEntityId: null, powerWritable: false }), false],
    ["speaker with nothing writable", device("spk", { kind: "speaker", mediaEntityId: "media", state: "idle", volumePercent: 30, isMuted: false, muteSwitchEntityId: null, sleepModeEntityId: null, isSleepMode: false, volumeWritable: false }), false],
    ["appliance with power only", device("app-power", applianceKind()), false],
    ["appliance with a programme", device("app-start", applianceKind({ startAction: { kind: "start", entityId: "a.start" } })), true],
    ["appliance with room humidity", device("app-hum", applianceKind({ currentHumidity: 40, roomReading: true })), true],
    ["appliance humidity without room reading", device("app-hum-room", applianceKind({ currentHumidity: 40, roomReading: false })), false],
    ["appliance with an empty mode list", device("app-mode", applianceKind({ modeWritable: true, availableModes: [] })), false],
    ["appliance with a writable empty fan level", device("app-fan", applianceKind({ fanLevel: { entityId: "a.fan", current: null, options: [], writable: true } })), false],
    ["fridge", device("fridge", { kind: "fridge", modeEntityId: null, currentMode: "auto", availableModes: [], fridgeCurrentTemp: 4, fridgeTargetTemp: 4, fridgeTargetEntityId: null, freezerCurrentTemp: -18, freezerTargetTemp: -18, freezerTargetEntityId: null }), true],
    ["sensor", device("sensor", { kind: "sensor", temperature: 20, humidity: 40, battery: 90 }), false],
    ["plug with power/energy metrics", device("plug-metrics", { kind: "plug", switchEntityId: "switch.p", isOn: true, powerWatts: 40, energyKwh: 1, childLockEntityId: null, isChildLocked: false }), true],
    ["bare plug without facets", device("plug", { kind: "plug", switchEntityId: "switch.p", isOn: true, powerWatts: null, energyKwh: null, childLockEntityId: null, isChildLocked: false }), false],
    ["cover with position/motor controls", device("cover-controls", { kind: "cover", entityId: "c", subtype: "curtain", positionPercent: 100, positionWritable: true, openDescription: "Open", closeDescription: "Close", pauseDescription: "Pause", batteryPercent: null, faultText: null, motion: "stopped" }), true],
    ["bare cover without facets", device("cover", { kind: "cover", entityId: "c", subtype: "curtain", positionPercent: 100, positionWritable: false, openDescription: null, closeDescription: null, pauseDescription: null, batteryPercent: null, faultText: null, motion: "stopped" }), false],
    ["generic with active alert", device("generic-alert", { kind: "generic", deviceType: "fish-tank", typeTitle: "鱼缸", isOn: false, powerControl: null, isReadOnly: true, readouts: [], alerts: ["水泵状态：堵塞"], symbolName: null }), true],
    ["generic without facets", device("generic", { kind: "generic", deviceType: "fish-tank", typeTitle: "鱼缸", isOn: false, powerControl: null, isReadOnly: true, readouts: [], symbolName: null }), false],
  ];
  for (const [label, dev, expected] of table) {
    assert.equal(hasDetailDrawer(dev), expected, label);
  }
  // Any 更多设置 row makes the drawer worth opening, whatever the card kind.
  const labeled = (label: string): SmartDevice => {
    const row = table.find(([name]) => name === label);
    assert.ok(row, `missing row ${label}`);
    return row[1];
  };
  assert.equal(hasDetailDrawer(labeled("light with no writable control"), [facet()]), true, "light with facets");
  assert.equal(hasDetailDrawer(labeled("bare plug without facets"), [facet()]), true, "plug with facets");
  assert.equal(hasDetailDrawer(labeled("bare cover without facets"), [facet()]), true, "cover with facets");
  assert.equal(hasDetailDrawer(labeled("generic without facets"), [facet()]), true, "generic with facets");
});

describe("Local network endpoint classification and secret transport (#19)", () => {
  it("matches the cross-platform local network corpus shared with MijiaCoreTests", () => {
    const raw = readFileSync(resolve(process.cwd(), "../Tests/Fixtures/local_network_endpoint_golden.json"), "utf8");
    const golden = JSON.parse(raw) as {
      cases: Array<{ host: string; isLocalNetwork: boolean }>;
    };
    assert.ok(golden.cases.length >= 50);
    for (const item of golden.cases) {
      const url = item.host.includes(":") ? `http://[${item.host}]` : `http://${item.host}`;
      const endpoint = parseAssistantEndpoint(url);
      assert.ok(endpoint, item.host);
      assert.equal(isLocalNetworkEndpoint(endpoint), item.isLocalNetwork, item.host);
      assert.equal(isLocalNetworkURL(url), item.isLocalNetwork, item.host);
    }
  });

  it("only allows sending secrets over https or local-network http", () => {
    assert.equal(endpointAllowsSendingSecrets("https://home.example.com:8123"), true);
    assert.equal(endpointAllowsSendingSecrets("http://192.168.1.50:8123"), true);
    assert.equal(endpointAllowsSendingSecrets("http://127.0.0.1:8123"), true);
    assert.equal(endpointAllowsSendingSecrets("http://homeassistant.local:8123"), true);
    assert.equal(endpointAllowsSendingSecrets("http://home.example.com:8123"), false);
  });
});

describe("Risky actions wait for a tap (#21)", () => {
  const light: SmartDevice = {
    id: "dev_light",
    name: "书房台灯",
    roomId: "study",
    roomName: "书房",
    model: "yeelink.light.lamp4",
    isOnline: true,
    kind: {
      kind: "light",
      entityId: "miot:dev_light:2",
      isOn: false,
      brightnessPercent: 50,
      colorTempKelvin: null,
      minKelvin: 2700,
      maxKelvin: 6500,
      currentEffect: null,
      availableEffects: [],
    },
  };
  const heater: SmartDevice = {
    id: "dev_heater",
    name: "次卧取暖器",
    roomId: "guest",
    roomName: "次卧",
    model: "zhimi.heater.za2",
    isOnline: true,
    kind: {
      kind: "climate",
      entityId: "miot:dev_heater:2",
      isOn: false,
      hvacMode: "off",
      availableModes: ["off", "heat"],
      targetTemperature: 20,
      currentTemperature: 16,
      minTemp: 16,
      maxTemp: 28,
      step: 1,
      fanMode: null,
      availableFanModes: [],
    },
  };
  const devices = [light, heater];

  it("flags heater on but not heater off", () => {
    const decisionFor = (targetId: string, isOn: boolean) =>
      ModelActionPolicy.decide(devices, [], {
        actions: [{ intent: { targetId, operation: { kind: "power", isOn } }, confidence: 1, primaryChoice: false }],
      });
    const heaterOn = decisionFor("dev_heater", true);
    assert.deepEqual(heaterOn.intents, []);
    assert.deepEqual(heaterOn.suggestions.flatMap((chip) => chip.intents.map((intent) => intent.targetId)), ["dev_heater"]);
    const heaterOff = decisionFor("dev_heater", false);
    assert.deepEqual(heaterOff.intents.map((intent) => intent.targetId), ["dev_heater"]);
    assert.deepEqual(heaterOff.suggestions, []);
    const lightOn = decisionFor("dev_light", true);
    assert.deepEqual(lightOn.intents.map((intent) => intent.targetId), ["dev_light"]);
    assert.deepEqual(lightOn.suggestions, []);
  });
});

describe("cloud refresh slows down while the panel is hidden (#26)", () => {
  it("refreshes every 6 s with the panel open (matches macOS) and every 60 s in the tray", () => {
    const last = 1_000_000;
    assert.equal(CLOUD_REFRESH_VISIBLE_MS, 6_000);
    assert.equal(CLOUD_REFRESH_HIDDEN_MS, 60_000);
    assert.equal(cloudRefreshDue(last + 5_999, last, true), false);
    assert.equal(cloudRefreshDue(last + 6_000, last, true), true);
    assert.equal(cloudRefreshDue(last + 30_000, last, false), false);
    assert.equal(cloudRefreshDue(last + 60_000, last, false), true);
  });

  it("opening the panel after a while refreshes at once; the first refresh never waits", () => {
    const last = 1_000_000;
    assert.equal(cloudRefreshDue(last + 40_000, last, false), false);
    assert.equal(cloudRefreshDue(last + 40_000, last, true), true);
    assert.equal(cloudRefreshDue(5, null, false), true);
  });
});

describe("全关 leaves plugs and vacuums alone unless asked (#23)", () => {
  const lamp: SmartDevice = {
    id: "lamp", name: "台灯", roomId: "study", roomName: "书房", model: "yeelink.light.lamp4", isOnline: true,
    kind: {
      kind: "light", entityId: "miot:lamp:2", isOn: true, brightnessPercent: 50, colorTempKelvin: null,
      minKelvin: 2700, maxKelvin: 6500, currentEffect: null, availableEffects: [],
    },
  };
  const router: SmartDevice = {
    id: "router", name: "路由器插座", roomId: "study", roomName: "书房", model: "cuco.plug.v3", isOnline: true,
    kind: { kind: "plug", switchEntityId: "miot:router:2", isOn: true, powerWatts: 9, childLockEntityId: null, isChildLocked: false },
  };

  it("skips plugs by default and follows the user's choice", () => {
    assert.equal(joinsAllOffByDefault(router), false);
    assert.equal(joinsAllOffByDefault(lamp), true);
    assert.deepEqual(allOffTargets([lamp, router], {}).map((d) => d.id), ["lamp"]);
    // Stale but online stays a target (a throttled account is still writable); a retained offline card does not.
    assert.deepEqual(allOffTargets([{ ...lamp, telemetryStale: true }], {}).map((d) => d.id), ["lamp"]);
    assert.deepEqual(allOffTargets([{ ...lamp, telemetryStale: true, isOnline: false }], {}), []);
    assert.deepEqual(allOffTargets([lamp, router], { router: true, lamp: false }).map((d) => d.id), ["router"]);
  });

  it("never includes cover devices in 全关 even when legacy allOffOverrides has true", () => {
    const coverDevices: SmartDevice[] = (["garage-door", "curtain", "window-opener", "clothes-airer"] as const).map(
      (subtype, index) => ({
        id: `cover_${subtype}_${index}`,
        name: subtype === "garage-door" ? "车库门" : subtype,
        roomId: "study",
        roomName: "书房",
        model: "fixture.cover.model",
        isOnline: true,
        kind: {
          kind: "cover",
          entityId: `cover.${subtype}`,
          subtype,
          positionPercent: 80,
          positionWritable: true,
          openDescription: "Open",
          closeDescription: "Close",
          pauseDescription: "Pause",
          batteryPercent: null,
          faultText: null,
          motion: "stopped",
        },
      }),
    );

    const overrides: Record<string, boolean> = Object.fromEntries(
      coverDevices.map((d) => [d.id, true]),
    );
    const snapshot = { ...overrides };

    for (const cover of coverDevices) {
      assert.equal(joinsAllOffByDefault(cover), false);
      assert.equal(joinsAllOff(cover, overrides), false, `${cover.id} must ignore legacy true override`);
    }
    assert.deepEqual(
      allOffTargets([lamp, ...coverDevices], overrides).map((d) => d.id),
      ["lamp"],
      "only the light enters allOffTargets while covers are ignored",
    );
    assert.deepEqual(overrides, snapshot, "legacy overrides are ignored without mutating/deleting them");
  });

  it("never includes HA or MIoT camera devices in 全关 even when legacy allOffOverrides has true", () => {
    const cameraDevices: SmartDevice[] = [
      {
        id: "camera.living",
        name: "客厅摄像头",
        roomId: "study",
        roomName: "书房",
        model: "chuangmi.camera.81ac1",
        isOnline: true,
        kind: {
          kind: "camera",
          entityId: "switch.camera_living_power",
          isOn: true,
          nightShot: null,
          availableNightShots: [],
          motionDetectionEntityId: null,
          isMotionDetectionOn: null,
          streamEntityId: "camera.living",
          snapshotPath: "/api/camera_proxy/camera.living",
          supportsLiveView: true,
          powerWritable: true,
        },
      },
      {
        id: "mi_cam_entry",
        name: "玄关摄像头",
        roomId: "study",
        roomName: "书房",
        model: "chuangmi.camera.069a01",
        isOnline: true,
        kind: {
          kind: "camera",
          entityId: "miot:mi_cam_entry:2",
          isOn: true,
          nightShot: null,
          availableNightShots: [],
          motionDetectionEntityId: null,
          isMotionDetectionOn: null,
          streamEntityId: null,
          supportsLiveView: false,
          powerWritable: true,
        },
      },
    ];

    const overrides: Record<string, boolean> = Object.fromEntries(
      cameraDevices.map((d) => [d.id, true]),
    );
    const snapshot = { ...overrides };

    for (const camera of cameraDevices) {
      assert.equal(joinsAllOffByDefault(camera), false);
      assert.equal(joinsAllOff(camera, overrides), false, `${camera.id} must ignore legacy true override`);
    }
    assert.deepEqual(
      allOffTargets([lamp, ...cameraDevices], overrides).map((d) => d.id),
      ["lamp"],
      "only the light enters allOffTargets while cameras are ignored",
    );
    assert.deepEqual(overrides, snapshot, "legacy camera overrides are ignored without mutating/deleting them");
  });

  it("excludes TV, speaker, fridge, sensor, and generic from 全关 even with override true, plus offline devices and hvacMode=off climates (MBH-05)", () => {
    const playingTv: SmartDevice = {
      id: "tv_living",
      name: "客厅电视",
      roomId: "living",
      roomName: "客厅",
      model: "xiaomi.tv.tv1",
      isOnline: true,
      kind: {
        kind: "tv",
        mediaEntityId: "miot:tv_living:2",
        state: "playing",
        volumePercent: 40,
        volumeWritable: true,
        isMuted: false,
        muteSwitchEntityId: null,
        currentSource: "HDMI 1",
        availableSources: ["HDMI 1"],
        turnOnButtonId: null,
        powerWritable: true,
      },
    };
    const playingSpeaker: SmartDevice = {
      id: "spk_living",
      name: "小爱音箱",
      roomId: "living",
      roomName: "客厅",
      model: "xiaomi.wifispeaker.lx06",
      isOnline: true,
      kind: {
        kind: "speaker",
        mediaEntityId: "miot:spk_living:2",
        state: "playing",
        volumePercent: 50,
        volumeWritable: true,
        isMuted: false,
        muteSwitchEntityId: null,
        sleepModeEntityId: null,
        isSleepMode: false,
      },
    };
    const fridge: SmartDevice = {
      id: "fridge_kitchen",
      name: "冰箱",
      roomId: "kitchen",
      roomName: "厨房",
      model: "viomi.fridge.u2",
      isOnline: true,
      kind: {
        kind: "fridge",
        modeEntityId: "miot:fridge_kitchen:2",
        currentMode: "Smart",
        availableModes: ["Smart"],
        fridgeCurrentTemp: 4,
        fridgeTargetTemp: 4,
        fridgeTargetEntityId: "miot:fridge_kitchen:3",
        freezerCurrentTemp: -18,
        freezerTargetTemp: -18,
        freezerTargetEntityId: "miot:fridge_kitchen:4",
      },
    };
    const sensor: SmartDevice = {
      id: "sensor_study",
      name: "温湿度计",
      roomId: "study",
      roomName: "书房",
      model: "miaomiaoce.sensor_ht.t2",
      isOnline: true,
      kind: { kind: "sensor", temperature: 24, humidity: 50, battery: 90 },
    };
    const genericDevice: SmartDevice = {
      id: "generic_1",
      name: "通用插座设备",
      roomId: "study",
      roomName: "书房",
      model: "test.generic.v1",
      isOnline: true,
      kind: {
        kind: "generic",
        deviceType: "fish-tank",
        typeTitle: "鱼缸",
        isOn: true,
        powerControl: {
          id: "2.1",
          serviceName: "fish-tank",
          name: "on",
          title: null,
          kind: "toggle",
          unit: null,
          scale: null,
          value: true,
          options: [],
          range: null,
          isWritable: true,
          writesByDefault: true,
          isHighValue: true,
          target: { kind: "property", entityId: "miot:generic_1:2", piid: 1 },
        },
        readouts: ["开"],
        isReadOnly: false,
        symbolName: "power",
      },
    };
    const offlineLamp: SmartDevice = { ...lamp, id: "lamp_offline", name: "离线台灯", isOnline: false };
    const climateModeOff: SmartDevice = {
      id: "ac_mode_off",
      name: "卧室空调",
      roomId: "bed",
      roomName: "卧室",
      model: "xiaomi.aircondition.mt0",
      isOnline: true,
      kind: {
        kind: "climate",
        entityId: "miot:ac_mode_off:2",
        isOn: true,
        hvacMode: "off",
        availableModes: ["off", "cool", "heat"],
        targetTemperature: 26,
        currentTemperature: 25,
        minTemp: 16,
        maxTemp: 30,
        step: 1,
        fanMode: null,
        availableFanModes: [],
      },
    };
    const climateCool: SmartDevice = {
      ...climateModeOff,
      id: "ac_cool",
      name: "客厅空调",
      kind: {
        kind: "climate",
        entityId: "miot:ac_cool:2",
        isOn: true,
        hvacMode: "cool",
        availableModes: ["off", "cool", "heat"],
        targetTemperature: 26,
        currentTemperature: 25,
        minTemp: 16,
        maxTemp: 30,
        step: 1,
        fanMode: null,
        availableFanModes: [],
      },
    };
    const fan: SmartDevice = {
      id: "fan_1",
      name: "电风扇",
      roomId: "living",
      roomName: "客厅",
      model: "zhimi.fan.za5",
      isOnline: true,
      kind: {
        kind: "fan",
        entityId: "miot:fan_1:2",
        isOn: true,
        percentage: 50,
        presetMode: null,
        availablePresetModes: [],
        isOscillating: false,
      },
    };
    const vacuum: SmartDevice = {
      id: "vac_1",
      name: "扫地机",
      roomId: "living",
      roomName: "客厅",
      model: "roborock.vacuum.a15",
      isOnline: true,
      kind: { kind: "vacuum", entityId: "miot:vac_1:2", status: "cleaning", battery: 80, modeEntityId: null, currentMode: null, availableModes: [] },
    };
    const humidifier: SmartDevice = {
      id: "hum_1",
      name: "加湿器",
      roomId: "bed",
      roomName: "卧室",
      model: "zhimi.humidifier.ca4",
      isOnline: true,
      kind: {
        kind: "humidifier",
        entityId: "miot:hum_1:2",
        isOn: true,
        currentMode: "Auto",
        availableModes: ["Auto"],
        modeWritable: true,
        targetHumidity: 55,
        minHumidity: 30,
        maxHumidity: 80,
        step: 1,
        humidityWritable: true,
        currentHumidity: 45,
        powerWritable: true,
      },
    };
    const appliance: SmartDevice = {
      id: "heater_app",
      name: "热水器",
      roomId: "bath",
      roomName: "浴室",
      model: "viomi.waterheater.e1",
      isOnline: true,
      kind: {
        kind: "appliance",
        entityId: "miot:heater_app:2",
        isOn: true,
        powerPresent: true,
        powerWritable: true,
        currentMode: null,
        availableModes: [],
        modeWritable: false,
        targetTemperature: 50,
        currentTemperature: 45,
        minTemp: 30,
        maxTemp: 75,
        step: 1,
        temperatureWritable: true,
        statusText: null,
        faultText: null,
        remainingMinutes: null,
        startAction: null,
        pauseAction: null,
        stopAction: null,
        powerEntityId: "miot:heater_app:2",
        modeEntityId: "miot:heater_app:2",
        temperatureEntityId: "miot:heater_app:2",
        light: null,
        fanLevel: null,
        currentHumidity: null,
        symbolName: null,
        roomReading: false,
        heats: true,
      },
    };

    const neverAllOff = [playingTv, playingSpeaker, fridge, sensor, genericDevice];
    const overrides: Record<string, boolean> = {
      ...Object.fromEntries(neverAllOff.map((d) => [d.id, true])),
      [offlineLamp.id]: true,
      [climateModeOff.id]: true,
      [router.id]: true,
      [vacuum.id]: true,
      [appliance.id]: true,
    };

    for (const d of neverAllOff) {
      assert.equal(canConfigureAllOff(d), false, `${d.id} must not be configurable for 全关`);
      assert.equal(joinsAllOffByDefault(d), false, `${d.id} must not join 全关 by default`);
      assert.equal(joinsAllOff(d, overrides), false, `${d.id} must ignore override true`);
    }

    // isDeviceActiveOn itself is intentionally preserved for other paths; allOffTargets applies the stricter predicate.
    assert.equal(isDeviceActiveOn(offlineLamp), true);
    assert.equal(isDeviceActiveOn(climateModeOff), true);

    const targets = allOffTargets(
      [lamp, offlineLamp, climateModeOff, climateCool, fan, router, vacuum, humidifier, appliance, ...neverAllOff],
      overrides,
    );
    assert.deepEqual(
      targets.map((d) => d.id),
      ["lamp", "ac_cool", "fan_1", "router", "vac_1", "hum_1", "heater_app"],
    );

    // Every included kind still produces a concrete off command on execution.
    for (const target of targets) {
      const cmds = IntentValidator.commandsForIntent(
        { targetId: target.id, operation: { kind: "power", isOn: false } },
        target,
      );
      assert.ok(cmds.length > 0, `expected off command for included kind ${target.kind.kind}`);
    }
  });
});

describe("Xiaomi cloud regions (#37)", () => {
  it("matches the shared region golden corpus used by both apps", () => {
    const raw = readFileSync(resolve(process.cwd(), "../Tests/Fixtures/region_golden.json"), "utf8");
    const golden = JSON.parse(raw) as { regions: string[] };
    assert.deepEqual(MI_CLOUD_REGIONS.map((region) => region.code), golden.regions);
    assert.deepEqual(golden.regions, ["cn", "de", "i2", "ru", "sg", "us"]);
    assert.equal(new Set(golden.regions).size, golden.regions.length);
  });

  it("normalizes unknown settings back to China Mainland and labels every option", () => {
    assert.equal(normalizeMiCloudRegion("US"), "us");
    assert.equal(normalizeMiCloudRegion(" de "), "de");
    assert.equal(normalizeMiCloudRegion("nope"), "cn");
    assert.equal(normalizeMiCloudRegion(undefined), "cn");
    assert.equal(miCloudRegionLabel("de"), "欧洲 (de)");
    assert.equal(miCloudRegionLabel("i2"), "印度 (i2)");
  });

  it("maps every region to its API host", () => {
    assert.equal(miApiBaseURL("cn"), "https://api.io.mi.com/app");
    assert.equal(miApiBaseURL("de"), "https://de.api.io.mi.com/app");
    assert.equal(miApiBaseURL("i2"), "https://i2.api.io.mi.com/app");
    assert.equal(miApiBaseURL("ru"), "https://ru.api.io.mi.com/app");
    assert.equal(miApiBaseURL("sg"), "https://sg.api.io.mi.com/app");
    assert.equal(miApiBaseURL("us"), "https://us.api.io.mi.com/app");
  });

  it("keeps the selected region in the session returned by QR login", async () => {
    const ticketBody =
      '&&&START&&&{"loginUrl":"https://account.xiaomi.com/longPolling/login?ticket=abc","qr":"https://account.xiaomi.com/longPolling/qr?ticket=abc","lp":"https://lp.example/poll","timeout":"30","code":0}';
    const login = new MiAccountLogin(async (req) => {
      if (req.url.startsWith("https://lp.example")) {
        return {
          status: 200,
          headers: {},
          body: '&&&START&&&{"userId":1234567890,"ssecurity":"c3M=","cUserId":"cu","passToken":"pt","location":"https://sts.api.io.mi.com/sts"}',
        };
      }
      if (req.url.startsWith("https://sts.api.io.mi.com")) {
        return { status: 200, headers: { "Set-Cookie": "serviceToken=tok-de; path=/" } as Record<string, string>, body: "ok" };
      }
      return { status: 200, headers: {} as Record<string, string>, body: ticketBody };
    }, "de");

    const ticket = await login.start();
    const session = await login.waitForScan(ticket);
    assert.equal(session.region, "de");
    assert.equal(miApiBaseURL(session.region), "https://de.api.io.mi.com/app");
    assert.equal(session.serviceToken, "tok-de");
  });
});

describe("Windows update check (#39)", () => {
  const releaseBody = JSON.stringify({
    tag_name: "v1.0.10",
    html_url: "https://github.com/jryang2026-code/MenuBarHome/releases/tag/v1.0.10",
  });

  it("compares dotted versions numerically, not as strings", () => {
    assert.ok(compareVersions("1.0.6", "1.0.10") < 0);
    assert.ok(compareVersions("1.0.10", "1.0.9") > 0);
    assert.equal(compareVersions("v1.0.6", "1.0.6"), 0);
    assert.equal(compareVersions("1.0", "1.0.0"), 0);
    assert.equal(isNewerVersion("v1.0.10", "1.0.6"), true);
    assert.equal(isNewerVersion("1.0.6", "1.0.6"), false);
    assert.equal(isNewerVersion("1.0.5", "1.0.6"), false);
  });

  it("parses GitHub's latest-release payload and rejects malformed bodies", () => {
    assert.deepEqual(parseLatestRelease(releaseBody), {
      version: "1.0.10",
      tag: "v1.0.10",
      htmlURL: "https://github.com/jryang2026-code/MenuBarHome/releases/tag/v1.0.10",
    });
    assert.equal(parseLatestRelease("{}"), null);
    assert.equal(parseLatestRelease("not json"), null);
    assert.equal(parseLatestRelease(JSON.stringify({ tag_name: "nightly" })), null);
    assert.deepEqual(
      parseLatestRelease(JSON.stringify({ tag_name: "v1.0.7", html_url: "https://evil.example/release" })),
      {
        version: "1.0.7",
        tag: "v1.0.7",
        htmlURL: "https://github.com/jryang2026-code/MenuBarHome/releases/latest",
      },
    );
  });

  it("requests at most once per local calendar day", async () => {
    let calls = 0;
    const requestLatest = async () => {
      calls += 1;
      return { status: 200, body: releaseBody };
    };
    const morning = new Date(2026, 9, 27, 9, 0).getTime();
    const evening = new Date(2026, 9, 27, 20, 0).getTime();
    const nextDay = new Date(2026, 9, 28, 0, 5).getTime();
    assert.equal(updateCheckDayKey(morning), updateCheckDayKey(evening));

    const skipped = await checkForUpdate({
      currentVersion: "1.0.6",
      enabled: true,
      lastCheckedAtMs: morning,
      nowMs: evening,
      requestLatest,
    });
    assert.equal(skipped.requested, false);
    assert.equal(calls, 0);

    const checked = await checkForUpdate({
      currentVersion: "1.0.6",
      enabled: true,
      lastCheckedAtMs: morning,
      nowMs: nextDay,
      requestLatest,
    });
    assert.equal(checked.requested, true);
    assert.equal(checked.updateAvailable, true);
    assert.equal(checked.checkedAtMs, nextDay);
    assert.equal(calls, 1);
  });

  it("never requests when the auto-check switch is off, even for a forced check", async () => {
    let calls = 0;
    const result = await checkForUpdate({
      currentVersion: "1.0.6",
      enabled: false,
      lastCheckedAtMs: null,
      nowMs: Date.now(),
      force: true,
      requestLatest: async () => {
        calls += 1;
        return { status: 200, body: releaseBody };
      },
    });
    assert.equal(result.requested, false);
    assert.equal(result.checkedAtMs, null);
    assert.equal(calls, 0);
  });

  it("does not claim an update when the request or payload fails", async () => {
    const nowMs = new Date(2026, 9, 27, 12, 0).getTime();
    const offline = await checkForUpdate({
      currentVersion: "1.0.6",
      enabled: true,
      lastCheckedAtMs: null,
      nowMs,
      requestLatest: async () => {
        throw new Error("offline");
      },
    });
    assert.equal(offline.requested, true);
    assert.equal(offline.failed, true);
    assert.equal(offline.updateAvailable, false);
    assert.equal(offline.checkedAtMs, nowMs);

    const rateLimited = await checkForUpdate({
      currentVersion: "1.0.6",
      enabled: true,
      lastCheckedAtMs: null,
      nowMs,
      requestLatest: async () => ({ status: 403, body: "rate limited" }),
    });
    assert.equal(rateLimited.failed, true);
    assert.equal(rateLimited.release, null);
  });

  it("round-trips the stored last-check state", () => {
    const state = { lastCheckedAtMs: 1_764_000_000_000, release: parseLatestRelease(releaseBody) };
    assert.deepEqual(parseUpdateState(serializeUpdateState(state)), state);
    assert.deepEqual(parseUpdateState(null), { lastCheckedAtMs: null, release: null });
    assert.deepEqual(parseUpdateState("{bad json"), { lastCheckedAtMs: null, release: null });
  });

  it("drops a cached installer that still points at a package signature", () => {
    const base =
      "https://github.com/jryang2026-code/MenuBarHome/releases/download/v1.2.0/MenuBarHome-1.2.0-windows-x64-setup.exe";
    const legacyState = JSON.stringify({
      lastCheckedAtMs: 1_764_000_000_000,
      release: {
        version: "1.2.0",
        tag: "v1.2.0",
        htmlURL: "https://github.com/jryang2026-code/MenuBarHome/releases/tag/v1.2.0",
        installerAsset: {
          name: "MenuBarHome-1.2.0-windows-x64-setup.exe",
          downloadURL: base,
          sizeBytes: 2048,
          sha256: "c".repeat(64),
          checksumURL: `${base}.sha256`,
          signatureURL: `${base}.ed25519.sig`,
        },
      },
    });

    assert.equal(parseUpdateState(legacyState).release?.installerAssets, undefined);
  });

  it("keeps both Windows installer formats and requires the update manifest", () => {
    const sha = "a".repeat(64);
    const manifest = {
      name: "MenuBarHome-1.2.0.update.json",
      browser_download_url: "https://evil.example/MenuBarHome-1.2.0.update.json",
      size: 526,
    };
    const fullPayload = JSON.stringify({
      tag_name: "v1.2.0",
      html_url: "https://github.com/jryang2026-code/MenuBarHome/releases/tag/v1.2.0",
      body: "支持应用内一键更新",
      assets: [
        {
          name: "MenuBarHome-1.2.0-windows-x64.msi",
          browser_download_url:
            "https://github.com/jryang2026-code/MenuBarHome/releases/download/v1.2.0/MenuBarHome-1.2.0-windows-x64.msi",
          size: 4096,
          digest: `sha256:${sha}`,
        },
        {
          name: "MenuBarHome-1.2.0-windows-x64-setup.exe",
          browser_download_url: "https://evil.example/setup.exe",
          size: 2048,
          digest: `sha256:${sha.toUpperCase()}`,
        },
        {
          name: "MenuBarHome-1.2.0-windows-x64-setup.exe.ed25519.sig",
          browser_download_url:
            "https://github.com/jryang2026-code/MenuBarHome/releases/download/v1.2.0/MenuBarHome-1.2.0-windows-x64-setup.exe.ed25519.sig",
          size: 96,
        },
        manifest,
      ],
    });
    const parsed = parseLatestRelease(fullPayload);
    assert.equal(parsed?.notes, "支持应用内一键更新");
    assert.deepEqual(parsed?.installerAssets?.[0], {
      name: "MenuBarHome-1.2.0-windows-x64-setup.exe",
      downloadUrl:
        "https://github.com/jryang2026-code/MenuBarHome/releases/download/v1.2.0/MenuBarHome-1.2.0-windows-x64-setup.exe",
      sizeBytes: 2048,
      manifestUrl:
        "https://github.com/jryang2026-code/MenuBarHome/releases/download/v1.2.0/MenuBarHome-1.2.0.update.json",
    });

    assert.deepEqual(parsed?.installerAssets?.[1], {
      name: "MenuBarHome-1.2.0-windows-x64.msi",
      downloadUrl: "https://github.com/jryang2026-code/MenuBarHome/releases/download/v1.2.0/MenuBarHome-1.2.0-windows-x64.msi",
      sizeBytes: 4096,
      manifestUrl: parsed?.installerAssets?.[0]?.manifestUrl,
    });
    const roundTrip = parseUpdateState(serializeUpdateState({ lastCheckedAtMs: 123, release: parsed }));
    assert.deepEqual(roundTrip.release, parsed);

    const withoutManifest = JSON.parse(fullPayload) as { assets: unknown[] };
    withoutManifest.assets = withoutManifest.assets.filter(
      (asset) => (asset as { name?: string }).name !== "MenuBarHome-1.2.0.update.json",
    );
    assert.equal(parseLatestRelease(JSON.stringify(withoutManifest))?.installerAssets, undefined);
  });
});

describe("Cross-platform recently-used corpus (pure frequency + recency)", () => {
  const raw = readFileSync(resolve(process.cwd(), "../Tests/Fixtures/habit_golden.json"), "utf8");
  const corpus = JSON.parse(raw) as {
    devices: SmartDevice[];
    scenes: Array<{ id: string; name: string; entityId: string }>;
    memoryCases: Array<{
      name: string;
      seedEntries?: Array<{ targetId: string; operationKey: string; count: number; lastRecordedAtSec: number }>;
      fillToCapacity?: number;
      steps: Array<{
        kind: "record" | "unrecordLast";
        timestampSec?: number;
        intents?: Array<{ targetId: string; kind: string; value: unknown }>;
      }>;
      expectedEntries?: Array<{ targetId: string; operationKey: string; count: number; lastRecordedAtSec: number }>;
      expectEntryCount?: number;
      expectPresent?: string[];
      expectEvicted?: string[];
    }>;
    recentSuggestionCases: Array<{
      name: string;
      entries: Array<{ targetId: string; operationKey: string; count: number; lastRecordedAtSec: number }>;
      expectedIds: string[];
    }>;
    usageOrderCases: Array<{
      name: string;
      entries: Array<{ targetId: string; operationKey: string; count: number; lastRecordedAtSec: number }>;
      expectedOrder: string[];
    }>;
  };

  const toIntent = (item: { targetId: string; kind: string; value: unknown }): DeviceIntent => {
    switch (item.kind) {
      case "power": return { targetId: item.targetId, operation: { kind: "power", isOn: Boolean(item.value) } };
      case "brightness": return { targetId: item.targetId, operation: { kind: "brightness", percent: Number(item.value) } };
      case "colorTemperature": return { targetId: item.targetId, operation: { kind: "colorTemperature", kelvin: Number(item.value) } };
      case "lightEffect": return { targetId: item.targetId, operation: { kind: "lightEffect", effect: String(item.value) } };
      case "hvacMode": return { targetId: item.targetId, operation: { kind: "hvacMode", mode: String(item.value) } };
      case "targetTemperature": return { targetId: item.targetId, operation: { kind: "targetTemperature", celsius: Number(item.value) } };
      case "fanSpeed": return { targetId: item.targetId, operation: { kind: "fanSpeed", speed: String(item.value) } };
      case "oscillation": return { targetId: item.targetId, operation: { kind: "oscillation", enabled: Boolean(item.value) } };
      case "activateScene": return { targetId: item.targetId, operation: { kind: "activateScene" } };
      case "brightnessStep": return { targetId: item.targetId, operation: { kind: "brightnessStep", delta: Number(item.value) } };
      case "temperatureStep": return { targetId: item.targetId, operation: { kind: "temperatureStep", delta: Number(item.value) } };
      default: throw new Error(`unknown operation kind: ${item.kind}`);
    }
  };

  it("matches record/unrecord and capacity-cap semantics shared with MijiaCore UserHabitMemory", () => {
    for (const item of corpus.memoryCases) {
      const seed = (item.seedEntries ?? []).map((e) => ({
        targetId: e.targetId,
        operationKey: e.operationKey,
        count: e.count,
        lastRecordedAtMs: e.lastRecordedAtSec * 1000,
      }));
      if (item.fillToCapacity) {
        let i = 1;
        while (seed.length < item.fillToCapacity) {
          seed.push({
            targetId: `fill_${i}`,
            operationKey: "power:on",
            count: 2,
            lastRecordedAtMs: 500 * 1000 + i * 1000,
          });
          i += 1;
        }
      }
      const memory = new UserHabitMemory(seed);
      let lastReceipt: ReturnType<UserHabitMemory["record"]> = null;
      for (const step of item.steps) {
        if (step.kind === "record") {
          lastReceipt = memory.record(
            (step.intents ?? []).map(toIntent),
            new Date((step.timestampSec ?? 0) * 1000),
          );
        } else if (step.kind === "unrecordLast" && lastReceipt) {
          memory.unrecord(lastReceipt);
          lastReceipt = null;
        }
      }
      if (item.expectedEntries) {
        assert.deepEqual(
          memory.entries.map((e) => ({
            targetId: e.targetId,
            operationKey: e.operationKey,
            count: e.count,
            lastRecordedAtSec: Math.round((e.lastRecordedAtMs ?? 0) / 1000),
          })),
          item.expectedEntries,
          item.name,
        );
      }
      if (item.expectEntryCount !== undefined) {
        assert.equal(memory.entries.length, item.expectEntryCount, item.name);
      }
      const keys = new Set(memory.entries.map((e) => `${e.targetId}|${e.operationKey}`));
      for (const k of item.expectPresent ?? []) {
        assert.equal(keys.has(k), true, `${item.name}: expected ${k}`);
      }
      for (const k of item.expectEvicted ?? []) {
        assert.equal(keys.has(k), false, `${item.name}: expected evicted ${k}`);
      }
    }
  });

  it("matches recently-used Top-4 ranking and usageOrder shared with MijiaCore", () => {
    for (const item of corpus.recentSuggestionCases) {
      const memory = new UserHabitMemory(
        item.entries.map((e) => ({
          targetId: e.targetId,
          operationKey: e.operationKey,
          count: e.count,
          lastRecordedAtMs: e.lastRecordedAtSec * 1000,
        })),
      );
      const suggestions = memory.topSuggestions({
        devices: corpus.devices,
        scenes: corpus.scenes,
      });
      assert.deepEqual(suggestions.map((s) => s.id), item.expectedIds, item.name);
    }

    for (const item of corpus.usageOrderCases) {
      const memory = new UserHabitMemory(
        item.entries.map((e) => ({
          targetId: e.targetId,
          operationKey: e.operationKey,
          count: e.count,
          lastRecordedAtMs: e.lastRecordedAtSec * 1000,
        })),
      );
      assert.deepEqual(memory.usageOrder(), item.expectedOrder, item.name);
    }
  });
});

describe("Shared MIoT curtain fixtures lumi.curtain.hagl05.json and czmydz.curtain.myf5.json (#46)", () => {
  it("synthesizes single-track lumi.curtain.hagl05 and dual-track czmydz.curtain.myf5 identically to MijiaCore", () => {
    const singleSpec = parseMiotDeviceSpec(JSON.parse(readFileSync(resolve("../Tests/Fixtures/miot/lumi.curtain.hagl05.json"), "utf8")));
    assert.ok(singleSpec);
    const singleHome = MiotSynthesizer.synthesize(
      [{ did: "curtain1", name: "客厅窗帘", model: "lumi.curtain.hagl05", isOnline: true, specType: singleSpec.type }],
      [],
      { "lumi.curtain.hagl05": singleSpec },
      new Map<string, unknown>([["curtain1.2.6", 0], ["curtain1.2.3", 42], ["curtain1.2.7", 42]]),
    );
    const single = singleHome.devices[0]!;
    assert.equal(single.kind.kind === "cover" && single.kind.subtype === "curtain" && single.kind.positionPercent === 42 && single.kind.positionWritable, true);
    assert.deepEqual(MiotCommandMapper.map({ kind: "setSelectOption", entityId: "miot:curtain1:2", option: "Open" }, singleSpec), { kind: "setProps", writes: [{ did: "curtain1", siid: 2, piid: 2, value: 1 }] });
    assert.deepEqual(MiotCommandMapper.map({ kind: "setNumberValue", entityId: "miot:curtain1:2", value: 37 }, singleSpec), { kind: "setProps", writes: [{ did: "curtain1", siid: 2, piid: 7, value: 37 }] });

    const dualSpec = parseMiotDeviceSpec(JSON.parse(readFileSync(resolve("../Tests/Fixtures/miot/czmydz.curtain.myf5.json"), "utf8")));
    assert.ok(dualSpec);
    const dualHome = MiotSynthesizer.synthesize(
      [{ did: "dual1", name: "卧室窗帘", model: "czmydz.curtain.myf5", isOnline: true, specType: dualSpec.type }],
      [],
      { "czmydz.curtain.myf5": dualSpec },
      new Map<string, unknown>([["dual1.2.2", 2], ["dual1.2.3", 20], ["dual1.2.4", 20], ["dual1.2.10", 1], ["dual1.3.2", 2], ["dual1.3.3", 90], ["dual1.3.4", 90]]),
    );
    assert.deepEqual(dualHome.devices.map((d) => [d.id, d.name]), [["dual1.s2", "布帘"], ["dual1.s3", "纱帘"]]);
  });
});

describe("Lock status without a fresh reading (#149)", () => {
  function lockSpec(description: string, onDoorService: boolean) {
    const door = {
      iid: 1,
      type: "urn:miot-spec-v2:property:door-state:00000001:test:1",
      format: "uint8",
      access: ["read", "notify"],
      "value-list": [
        { value: 1, description: "Locked" },
        { value: 2, description: "Unlocked" },
        { value: 3, description: description === "门未关" || description === "门虚掩解除" ? description : "Door Not Closed" },
        { value: 4, description: "Ajar" },
        { value: 5, description: "Child Lock Enabled" },
      ],
    };
    const parsed = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:lock:0000A038:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:lock:00007855:test:1",
          properties: onDoorService ? [] : [door],
        },
        ...(onDoorService
          ? [{ iid: 4, type: "urn:miot-spec-v2:service:door:00007856:test:1", properties: [door] }]
          : []),
      ],
    });
    assert.ok(parsed);
    return parsed;
  }

  function synthesizeLock(spec: MiotDeviceSpec, value: { siid: number; value: number } | null, isOnline: boolean) {
    const values = new Map<string, unknown>();
    if (value) values.set(`lk.${value.siid}.1`, value.value);
    return MiotSynthesizer.synthesize(
      [{ did: "lk", name: "门锁", model: "xiaomi.lock.s2", isOnline, specType: null }],
      [],
      { "xiaomi.lock.s2": spec },
      values,
    ).devices[0];
  }

  for (const item of [
    { description: "Unlocked", value: 2, onDoorService: true, expected: "已开锁" },
    { description: "Ajar", value: 4, onDoorService: false, expected: "门虚掩" },
    { description: "门未关", value: 3, onDoorService: false, expected: "门未关" },
    { description: "Child Lock Enabled", value: 5, onDoorService: false, expected: "锁状态未知" },
    { description: "门虚掩解除", value: 3, onDoorService: false, expected: "锁状态未知" },
  ]) {
    it(`maps ${item.description} and never claims guarding`, () => {
      const device = synthesizeLock(
        lockSpec(item.description, item.onDoorService),
        { siid: item.onDoorService ? 4 : 2, value: item.value },
        true,
      );
      assert.equal(device?.kind.kind, "sensor");
      if (device?.kind.kind === "sensor") {
        assert.equal(device.kind.statusText, item.expected);
        assert.notEqual(device.kind.statusText, "守护中");
        assert.equal(deviceStatusSummary(device), item.expected);
      }
    });
  }

  it("treats a missing door-state read and an offline cached lock as unknown", () => {
    const unread = synthesizeLock(lockSpec("Locked", false), null, true);
    assert.equal(unread?.kind.kind === "sensor" ? unread.kind.statusText : null, "锁状态未知");
    const stale = synthesizeLock(lockSpec("Locked", false), { siid: 2, value: 1 }, false);
    assert.equal(stale?.kind.kind === "sensor" ? stale.kind.statusText : null, "锁状态未知");
    assert.equal(stale ? deviceStatusSummary(stale) : null, "离线");
    const online = synthesizeLock(lockSpec("Locked", false), { siid: 2, value: 1 }, true);
    assert.equal(online ? deviceStatusSummary(online) : null, "已上锁");
  });

  it("Home Assistant locks follow the lock entity and ignore clock models", () => {
    const batteryOnly = HomeAssistantSynthesizer.synthesize({
      areas: [],
      devices: [{ id: "front", name: "入户门锁", model: "xiaomi.lock.s2" }],
      entities: [{ entity_id: "sensor.front_battery", device_id: "front" }],
      states: [{ entity_id: "sensor.front_battery", state: "80", attributes: { device_class: "battery" } }],
    }).devices[0];
    assert.equal(batteryOnly?.kind.kind, "sensor");
    if (batteryOnly?.kind.kind === "sensor") {
      assert.equal(batteryOnly.kind.statusText, "锁状态未知");
      assert.equal(batteryOnly.kind.battery, 80);
      assert.equal(batteryOnly.isOnline, true);
    }

    const locked = HomeAssistantSynthesizer.synthesize({
      areas: [],
      devices: [{ id: "front", name: "入户门锁", model: "Aqara Lock" }],
      entities: [
        { entity_id: "lock.front", device_id: "front" },
        { entity_id: "sensor.front_battery", device_id: "front" },
      ],
      states: [
        { entity_id: "lock.front", state: "locked", attributes: {} },
        { entity_id: "sensor.front_battery", state: "64", attributes: { device_class: "battery" } },
      ],
    }).devices[0];
    assert.equal(locked?.kind.kind === "sensor" ? locked.kind.statusText : null, "已上锁");
    assert.equal(locked?.kind.kind === "sensor" ? locked.kind.battery : null, 64);

    const unavailable = HomeAssistantSynthesizer.synthesize({
      areas: [],
      devices: [{ id: "front", name: "入户门锁", model: "xiaomi.lock.s2" }],
      entities: [{ entity_id: "lock.front", device_id: "front" }],
      states: [{ entity_id: "lock.front", state: "unavailable", attributes: {} }],
    }).devices[0];
    assert.equal(unavailable?.kind.kind === "sensor" ? unavailable.kind.statusText : null, "锁状态未知");
    assert.equal(unavailable?.isOnline, false);

    const clock = HomeAssistantSynthesizer.synthesize({
      areas: [],
      devices: [{ id: "desk", name: "闹钟", model: "xiaomi.clock.watch" }],
      entities: [{ entity_id: "sensor.clock_battery", device_id: "desk" }],
      states: [{ entity_id: "sensor.clock_battery", state: "90", attributes: {} }],
    });
    assert.equal(clock.devices.length, 0);
  });

  it("prefers a lock entity over a companion switch", () => {
    const withModel = HomeAssistantSynthesizer.synthesize({
      areas: [],
      devices: [{ id: "front", name: "入户门锁", model: "lumi.lock.acn02" }],
      entities: [
        { entity_id: "lock.front", device_id: "front" },
        { entity_id: "switch.front_door_relay", device_id: "front" },
        { entity_id: "sensor.front_battery", device_id: "front" },
      ],
      states: [
        { entity_id: "lock.front", state: "locked", attributes: {} },
        { entity_id: "switch.front_door_relay", state: "on", attributes: {} },
        { entity_id: "sensor.front_battery", state: "64", attributes: { device_class: "battery" } },
      ],
    }).devices[0];
    assert.equal(withModel?.kind.kind, "sensor");
    if (withModel?.kind.kind === "sensor") {
      assert.equal(withModel.kind.statusText, "已上锁");
      assert.equal(withModel.kind.battery, 64);
    }

    const byEntity = HomeAssistantSynthesizer.synthesize({
      areas: [],
      devices: [{ id: "side", name: "侧门", model: "vendor.door.v1" }],
      entities: [
        { entity_id: "lock.side", device_id: "side" },
        { entity_id: "switch.side_power", device_id: "side" },
      ],
      states: [
        { entity_id: "lock.side", state: "unlocked", attributes: {} },
        { entity_id: "switch.side_power", state: "on", attributes: {} },
      ],
    }).devices[0];
    assert.equal(byEntity?.kind.kind, "sensor");
    assert.equal(byEntity?.kind.kind === "sensor" ? byEntity.kind.statusText : null, "已开锁");
  });
});

describe("Home Assistant snapshot boundary", () => {
  const fixture = JSON.parse(readFileSync(resolve("../Tests/Fixtures/ha_snapshot.json"), "utf8"));
  const regressions = JSON.parse(readFileSync(resolve("../Tests/Fixtures/ha_regressions.json"), "utf8"));
  it("honors explicit outlet metadata when its power entity has an auxiliary-looking name", () => {
    const snapshot = structuredClone(fixture);
    snapshot.devices.push({ id: "renamed-outlet", name: "书房插座", model: "cuco.plug.v3" });
    snapshot.entities.push({ entity_id: "switch.indicator_lamp", device_id: "renamed-outlet" });
    snapshot.states.push({ entity_id: "switch.indicator_lamp", state: "on", attributes: { device_class: "outlet" } });
    const device = HomeAssistantSynthesizer.synthesize(snapshot).devices.find((item) => item.id === "renamed-outlet");
    assert.ok(device?.kind.kind === "plug", "An explicit outlet must not disappear because of its entity name");
    assert.equal(device.kind.switchEntityId, "switch.indicator_lamp");
    assert.equal(device.kind.isOn, true);
  });
  for (const [entityId, deviceClass] of [["sensor.study_airp_index", "aqi"], ["sensor.study_airp_air_quality", "enum"], ["sensor.study_airp_air_quality", "air_quality"]]) {
    it(`prefers the purifier's explicit ${deviceClass} air quality over the PM-derived category`, () => {
      const next = structuredClone(regressions);
      const entity = next.entities.find((entry: { entity_id: string }) => entry.entity_id === "sensor.study_airp_air_quality");
      const state = next.states.find((entry: { entity_id: string }) => entry.entity_id === "sensor.study_airp_air_quality");
      assert.ok(entity && state);
      entity.entity_id = entityId;
      state.entity_id = entityId;
      state.attributes.device_class = deviceClass;
      state.state = "Polluted";
      const purifier = HomeAssistantSynthesizer.synthesize(next).devices.find((device) => device.id === "dev_airp_1");
      assert.ok(purifier?.kind.kind === "fan");
      assert.equal(purifier.kind.pm25Density, 18);
      assert.equal(purifier.kind.airQuality, "Polluted");
    });
  }
  it("keeps camera bearer URLs in memory and strips them from persisted HA cache copies", () => {
    const next = structuredClone(fixture);
    const snapshotPath = "/api/camera_proxy/camera.front?token=expiring-camera-bearer";
    next.states.push({ entity_id: "camera.front", state: "idle", attributes: { entity_picture: snapshotPath } });
    const home = HomeAssistantSynthesizer.synthesize(next);
    const camera = home.devices.find((device) => device.kind.kind === "camera");
    assert.ok(camera?.kind.kind === "camera");
    assert.equal(camera.kind.snapshotPath, snapshotPath);
    const settings = { cachedHAHome: { identity: homeAssistantIdentity("http://localhost:8123", "account"), home } };
    const stored = sanitizeSettingsForStorage(settings);
    const serialized = JSON.stringify(stored);
    assert.equal(serialized.includes("expiring-camera-bearer"), false);
    assert.equal(serialized.includes("camera_proxy"), false);
    assert.equal(camera.kind.snapshotPath, snapshotPath, "Writing settings must not mutate the current camera");
    const cached = parseCachedHAHome(stored.cachedHAHome);
    assert.ok(cached);
    const persistedCamera = cached.home.devices.find((device) => device.kind.kind === "camera");
    assert.ok(persistedCamera?.kind.kind === "camera");
    assert.equal(persistedCamera.kind.snapshotPath, null);
    assert.equal(JSON.stringify(sanitizeSettingsForStorage(JSON.parse(JSON.stringify(settings)))).includes("expiring-camera-bearer"), false);
  });
  it("validates every persisted HA record and nested capability list", () => {
    const identity = homeAssistantIdentity("http://localhost:8123", "token");
    const home = HomeAssistantSynthesizer.synthesize(regressions);
    assert.deepEqual(parseCachedHAHome({ identity, home, endpoint: "obsolete" }), { identity, home });
    for (const key of ["devices", "rooms", "environmentReadings", "scenes"]) {
      for (const invalid of [null, {}, [null], [{}], ["invalid"]]) {
        assert.equal(parseCachedHAHome({ identity, home: { ...home, [key]: invalid } }), null, `${key}=${JSON.stringify(invalid)}`);
      }
    }
    for (const key of ["availableModes", "availableFanModes", "availableSwingModes"]) {
      const device = home.devices.find((entry) => entry.kind.kind === "climate");
      assert.ok(device);
      for (const invalid of [null, {}, [3]]) {
        assert.equal(parseCachedHAHome({ identity, home: { ...home, devices: [{ ...device, kind: { ...device.kind, [key]: invalid } }] } }), null);
      }
    }
    const baseClimate = home.devices.find((entry) => entry.kind.kind === "climate");
    assert.ok(baseClimate && baseClimate.kind.kind === "climate");
    const swingRoundTrip = parseCachedHAHome({
      identity,
      home: {
        ...home,
        devices: [
          ...home.devices,
          {
            ...baseClimate,
            id: "dev_swing_ac",
            kind: {
              ...baseClimate.kind,
              swingMode: "vertical",
              availableSwingModes: ["off", "vertical", "horizontal"],
            },
          },
        ],
      },
    });
    assert.ok(swingRoundTrip);
    const cachedSwingAc = swingRoundTrip.home.devices.find((entry) => entry.id === "dev_swing_ac");
    assert.ok(cachedSwingAc && cachedSwingAc.kind.kind === "climate");
    assert.equal(cachedSwingAc.kind.swingMode, "vertical");
    assert.deepEqual(cachedSwingAc.kind.availableSwingModes, ["off", "vertical", "horizontal"]);
    assert.equal(parseCachedHAHome({ identity, home: { devices: [] } }), null);
    assert.equal(homeAssistantIdentity("broken URL", "token"), null);
    assert.equal(homeAssistantIdentity("file:///tmp/home", "token"), null);
  });
  it("synthesizes chuangmi cameras without a camera state and retains control targets", () => {
    const camera = HomeAssistantSynthesizer.synthesize(regressions).devices.find((device) => device.id === "dev_cam_1");
    assert.ok(camera);
    assert.equal(camera.kind.kind, "camera");
    if (camera.kind.kind !== "camera") assert.fail("Expected camera");
    assert.equal(camera.kind.entityId, "switch.living_cam_power|select.living_cam_night_shot");
    assert.equal(camera.kind.streamEntityId, null);
    assert.equal(camera.kind.motionDetectionEntityId, "switch.living_cam_motion_detection");
    assert.equal(camera.kind.nightShot, "Auto");
    assert.deepEqual(haServiceCall({ kind: "setSelectOption", entityId: camera.kind.entityId, option: "On" }), { domain: "select", service: "select_option", entity_id: "select.living_cam_night_shot", data: { option: "On" } });
    assert.deepEqual(haServiceCall({ kind: "setSwitch", entityId: camera.kind.entityId, isOn: false }), { domain: "switch", service: "turn_off", entity_id: "switch.living_cam_power", data: {} });
  });
  it("chooses heat for a heat-only climate and keeps it for inverse power", () => {
    const home = HomeAssistantSynthesizer.synthesize(regressions);
    const device = home.devices.find((item) => item.id === "heat-only");
    assert.ok(device);
    const intent = { targetId: device.id, operation: { kind: "power" as const, isOn: true } };
    const original = IntentValidator.commandsForIntent(intent, device)[0];
    assert.ok(original);
    assert.deepEqual(original, { kind: "setClimatePower", entityId: "climate.study", isOn: true, resumeMode: "heat" });
    const command = homeAssistantCommand(original, home.devices);
    assert.deepEqual(command, { kind: "setClimatePower", entityId: "climate.study", isOn: true, resumeMode: "heat" });
    assert.deepEqual(
      homeAssistantCommand({ kind: "setClimatePower", entityId: "climate.study", isOn: true, resumeMode: "cool" }, home.devices),
      { kind: "setClimatePower", entityId: "climate.study", isOn: true, resumeMode: "heat" },
    );
    assert.deepEqual(haServiceCall(command), { domain: "climate", service: "set_hvac_mode", entity_id: "climate.study", data: { hvac_mode: "heat" } });
    assert.deepEqual(haServiceCall({ kind: "setClimatePower", entityId: "climate.study", isOn: false, resumeMode: "heat" }), { domain: "climate", service: "set_hvac_mode", entity_id: "climate.study", data: { hvac_mode: "off" } });
  });
  it("MBH-04: climate power-on command picks current mode, else first non-off available mode, else heat", () => {
    const makeClimate = (hvacMode: string, availableModes: readonly string[]): SmartDevice => ({
      id: "dev_climate",
      name: "书房空调",
      roomId: "study",
      roomName: "书房",
      model: "test.climate",
      isOnline: true,
      kind: {
        kind: "climate",
        entityId: "climate.study",
        isOn: hvacMode !== "off",
        hvacMode,
        availableModes,
        targetTemperature: 24,
        currentTemperature: 22,
        minTemp: 16,
        maxTemp: 30,
        step: 1,
        fanMode: null,
        availableFanModes: [],
        swingMode: null,
        availableSwingModes: [],
      },
    });
    const turnOn = { targetId: "dev_climate", operation: { kind: "power" as const, isOn: true } };

    // Heat-only climate turned on by a command resumes heat
    assert.deepEqual(
      IntentValidator.commandsForIntent(turnOn, makeClimate("off", ["off", "heat"])),
      [{ kind: "setClimatePower", entityId: "climate.study", isOn: true, resumeMode: "heat" }],
    );
    // Climate currently in a non-off mode keeps it
    assert.deepEqual(
      IntentValidator.commandsForIntent(turnOn, makeClimate("dry", ["off", "cool", "heat", "dry"])),
      [{ kind: "setClimatePower", entityId: "climate.study", isOn: true, resumeMode: "dry" }],
    );
    // Off climate with [off, cool, heat] resumes cool
    assert.deepEqual(
      IntentValidator.commandsForIntent(turnOn, makeClimate("off", ["off", "cool", "heat"])),
      [{ kind: "setClimatePower", entityId: "climate.study", isOn: true, resumeMode: "cool" }],
    );
    // Empty availableModes list falls back to heat
    assert.deepEqual(
      IntentValidator.commandsForIntent(turnOn, makeClimate("off", [])),
      [{ kind: "setClimatePower", entityId: "climate.study", isOn: true, resumeMode: "heat" }],
    );
    // Turning off still maps to set_hvac_mode: off
    const turnOffCmd = IntentValidator.commandsForIntent(
      { targetId: "dev_climate", operation: { kind: "power" as const, isOn: false } },
      makeClimate("heat", ["off", "heat"]),
    )[0];
    assert.ok(turnOffCmd);
    assert.deepEqual(haServiceCall(turnOffCmd), {
      domain: "climate",
      service: "set_hvac_mode",
      entity_id: "climate.study",
      data: { hvac_mode: "off" },
    });
  });
  it("keeps purifier PM2.5 and air quality sensor values separate", () => {
    const purifier = HomeAssistantSynthesizer.synthesize(regressions).devices.find((device) => device.id === "dev_airp_1");
    assert.ok(purifier);
    assert.equal(purifier.kind.kind, "fan");
    if (purifier.kind.kind !== "fan") assert.fail("Expected fan");
    assert.equal(purifier.kind.pm25Density, 18);
    assert.equal(purifier.kind.airQuality, "Excellent");
    assert.equal(purifier.kind.temperature, 24.5);
    assert.equal(purifier.kind.humidity, 52);
    assert.equal(purifier.kind.filterLifePercent, 86);
  });
  it("does not treat unknown or unavailable climate states as active", () => {
    const next = structuredClone(regressions);
    next.states[0].state = "unknown";
    const unknown = HomeAssistantSynthesizer.synthesize(next).devices.find((device) => device.id === "heat-only");
    assert.ok(unknown);
    assert.equal(unknown.isOnline, false);
    assert.equal(unknown.kind.kind, "climate");
    if (unknown.kind.kind !== "climate") assert.fail("Expected climate");
    assert.equal(unknown.kind.isOn, false);
    next.states[0].state = "unavailable";
    const unavailable = HomeAssistantSynthesizer.synthesize(next).devices.find((device) => device.id === "heat-only");
    assert.ok(unavailable);
    assert.equal(unavailable.isOnline, false);
    if (unavailable.kind.kind !== "climate") assert.fail("Expected climate");
    assert.equal(unavailable.kind.isOn, false);
  });
  it("combines registered entities and excludes hidden state fallbacks", () => {
    const home = HomeAssistantSynthesizer.synthesize(fixture);
    assert.deepEqual(home.devices.map((device) => device.id), ["study-light", "thermometer"]);
    assert.equal(home.devices[0]?.kind.kind, "light");
    assert.deepEqual(home.environmentReadings.map((reading) => [reading.temperature, reading.humidity]), [[23.5, 45]]);
    assert.equal(home.rooms.length, 1);
    assert.deepEqual(home.scenes.map((scene) => scene.entityId), ["scene.evening"]);
  });
  it("maps service targets without leaking credentials into packets", () => {
    assert.deepEqual(haServiceCall({kind:"setLightBrightness",entityId:"light.study",percent:40}), {domain:"light",service:"turn_on",entity_id:"light.study",data:{brightness_pct:40}});
    assert.deepEqual(haServiceCall({kind:"activateScene",entityId:"script.evening"}), {domain:"script",service:"turn_on",entity_id:"script.evening",data:{}});
  });
  it("propagates failed native services to the existing rollback caller", async () => {
    const client = new HomeAssistantClient("http://localhost:8123", "test-token", async () => {throw new Error("Home Assistant request failed");});
    await assert.rejects(client.execute({kind:"setLightPower",entityId:"light.study",isOn:false}), /request failed/);
  });
  it("rejects malformed snapshot data at the boundary", () => {
    assert.throws(() => HomeAssistantSynthesizer.synthesize({areas:[],devices:[],entities:[],states:[{entity_id:3}]}), /Invalid Home Assistant/);
  });
  it("isolates cache by canonical origin and credential identity", () => {
    assert.equal(homeAssistantIdentity("HTTP://localhost:8123/","first"),homeAssistantIdentity("http://localhost:8123","first"));
    assert.notEqual(homeAssistantIdentity("http://localhost:8123","first"),homeAssistantIdentity("http://localhost:8123","second"));
    assert.notEqual(homeAssistantIdentity("http://localhost:8123","first"),homeAssistantIdentity("http://localhost:8124","first"));
    assert.ok(!homeAssistantIdentity("http://localhost:8123", "credential-value")?.includes("credential-value"));
  });
  it("does not revive disabled physical devices through state fallback", () => {
    const next = structuredClone(fixture);
    next.devices[0].disabled_by = "user";
    const home = HomeAssistantSynthesizer.synthesize(next);
    assert.deepEqual(home.devices.map((device) => device.id),["thermometer"]);
  });
  it("falls through to entity_id sensor matching when device_class differs and separates plug power from energy", () => {
    const next = structuredClone(regressions);
    const filterState = next.states.find((entry: { entity_id: string }) => entry.entity_id === "sensor.study_airp_filter_life_level");
    assert.ok(filterState);
    filterState.attributes.device_class = "battery";
    next.devices.push({ id: "smart-plug", name: "书房插座", area_id: "study", model: "cuco.plug.v3" });
    next.entities.push(
      { entity_id: "switch.smart_plug", device_id: "smart-plug" },
      { entity_id: "sensor.smart_plug_power_consumption", device_id: "smart-plug" },
      { entity_id: "sensor.smart_plug_electric_power", device_id: "smart-plug" },
    );
    next.states.push(
      { entity_id: "switch.smart_plug", state: "on", attributes: { device_class: "outlet" } },
      { entity_id: "sensor.smart_plug_power_consumption", state: "1.25", attributes: {} },
      { entity_id: "sensor.smart_plug_electric_power", state: "42.5", attributes: {} },
    );
    const home = HomeAssistantSynthesizer.synthesize(next);
    const purifier = home.devices.find((device) => device.id === "dev_airp_1");
    assert.ok(purifier?.kind.kind === "fan");
    assert.equal(purifier.kind.filterLifePercent, 86);
    const plug = home.devices.find((device) => device.id === "smart-plug");
    assert.ok(plug?.kind.kind === "plug");
    assert.equal(plug.kind.powerWatts, 42.5);
    assert.equal(plug.kind.energyKwh, 1.25);
  });
  it("orders environmentReadings by sensor > fan > climate and strips cached camera snapshotPath at parse boundary", () => {
    const next = structuredClone(regressions);
    next.devices.push({ id: "dedicated-th", name: "书房温湿度计", area_id: "study", model: "miaomiaoce.sensor_ht.t2" });
    next.entities.push({ entity_id: "sensor.dedicated_temp", device_id: "dedicated-th" });
    next.states.push({ entity_id: "sensor.dedicated_temp", state: "21.5", attributes: { device_class: "temperature" } });
    next.states[0].attributes.current_temperature = 25;
    const home = HomeAssistantSynthesizer.synthesize(next);
    assert.deepEqual(
      home.environmentReadings.map((reading) => reading.id),
      ["dedicated-th", "dev_airp_1", "heat-only"],
    );
    const identity = homeAssistantIdentity("http://localhost:8123", "token");
    const tampered = structuredClone(home);
    const cam = tampered.devices.find((device) => device.kind.kind === "camera");
    assert.ok(cam?.kind.kind === "camera");
    (cam.kind as { snapshotPath: string | null }).snapshotPath = "C:\\Windows\\System32\\drivers\\etc\\hosts";
    const parsed = parseCachedHAHome({ identity, home: tampered });
    assert.ok(parsed);
    const parsedCam = parsed.home.devices.find((device) => device.kind.kind === "camera");
    assert.ok(parsedCam?.kind.kind === "camera");
    assert.equal(parsedCam.kind.snapshotPath, null);
  });
  it("preserves 小卧室 room name, keeps 主卧 and 卧室 distinct by area_id, and synthesizes standalone button.* as Wake-on-LAN action", () => {
    const snapshot = {
      areas: [
        { area_id: "area_master", name: "主卧" },
        { area_id: "area_bedroom", name: "卧室" },
        { area_id: "area_small", name: "小卧室" },
      ],
      devices: [
        { id: "dev_master", name: "主卧灯", area_id: "area_master", model: "test.light" },
        { id: "dev_bed", name: "卧室灯", area_id: "area_bedroom", model: "test.light" },
        { id: "dev_small", name: "小卧室灯", area_id: "area_small", model: "test.light" },
        { id: "dev_wol", name: "书房电脑", area_id: "area_small", model: "wake_on_lan" },
      ],
      entities: [
        { entity_id: "light.master", device_id: "dev_master" },
        { entity_id: "light.bed", device_id: "dev_bed" },
        { entity_id: "light.small", device_id: "dev_small" },
        { entity_id: "button.pc_wake_on_lan", device_id: "dev_wol" },
      ],
      states: [
        { entity_id: "light.master", state: "on", attributes: {} },
        { entity_id: "light.bed", state: "on", attributes: {} },
        { entity_id: "light.small", state: "on", attributes: {} },
        { entity_id: "button.pc_wake_on_lan", state: "unknown", attributes: {} },
      ],
    };
    const home = HomeAssistantSynthesizer.synthesize(snapshot);
    assert.deepEqual(
      home.rooms.map((room) => [room.id, room.name]),
      [
        ["area_master", "主卧"],
        ["area_bedroom", "卧室"],
        ["area_small", "小卧室"],
      ],
    );
    const wol = home.devices.find((device) => device.id === "dev_wol");
    assert.ok(wol);
    assert.equal(wol.isOnline, true);
    assert.equal(wol.kind.kind, "plug");
    if (wol.kind.kind === "plug") {
      assert.equal(wol.kind.switchEntityId, "button.pc_wake_on_lan");
      assert.equal(wol.kind.isOn, false);
      assert.deepEqual(
        haServiceCall({ kind: "setSwitch", entityId: wol.kind.switchEntityId, isOn: true }),
        { domain: "button", service: "press", entity_id: "button.pc_wake_on_lan", data: {} },
      );
    }
  });
});

describe("Partial undo habit receipt preservation", () => {
  it("unrecords only succeeded devices during partial undo and keeps newer manual records", () => {
    const t0 = new Date("2026-10-16T21:00:00Z");
    const t1 = new Date("2026-10-16T21:05:00Z");
    const t2 = new Date("2026-10-16T21:06:00Z");

    const memory = new UserHabitMemory();
    memory.record([{ targetId: "dev_c", operation: { kind: "power", isOn: true } }], t0);
    const batchReceipt = memory.record(
      [
        { targetId: "dev_a", operation: { kind: "power", isOn: false } },
        { targetId: "dev_b", operation: { kind: "power", isOn: false } },
      ],
      t1,
    );
    assert.ok(batchReceipt);

    // Partial undo: dev_b restores, dev_a fails. Only dev_b's habit entry is unrecorded.
    const { succeeded, remaining } = partitionHabitReceipt(batchReceipt, new Set(["dev_a"]));
    assert.ok(succeeded);
    assert.ok(remaining);
    memory.unrecord(succeeded);
    assert.deepEqual(
      memory.entries.map((e) => `${e.targetId}|${e.operationKey}:${e.count}`),
      ["dev_a|power:off:1", "dev_c|power:on:1"],
    );

    // Retrying the remaining receipt unrecords dev_a and leaves only dev_c.
    memory.unrecord(remaining);
    assert.deepEqual(
      memory.entries.map((e) => `${e.targetId}|${e.operationKey}:${e.count}`),
      ["dev_c|power:on:1"],
    );

    // If a newer manual control happened while undo was pending, unrecord only removes its own receipt.
    const secondReceipt = memory.record(
      [{ targetId: "dev_a", operation: { kind: "power", isOn: false } }],
      t1,
    );
    assert.ok(secondReceipt);
    memory.record([{ targetId: "dev_b", operation: { kind: "power", isOn: true } }], t2);
    memory.unrecord(secondReceipt);
    assert.deepEqual(
      memory.entries.map((e) => `${e.targetId}|${e.operationKey}:${e.count}`),
      ["dev_b|power:on:1", "dev_c|power:on:1"],
    );
  });
});

describe("device readout", () => {
  it("shows waiting ahead of a stale cloud", () => {
    assert.equal(deviceReadout(false, false), "live");
    assert.equal(deviceReadout(true, false), "waiting");
    assert.equal(deviceReadout(false, true), "possiblyStale");
    assert.equal(deviceReadout(true, true), "waiting");
  });

  it("accepts a MIoT power bool or 0/1 and rejects anything else", () => {
    assert.equal(readMiotPower(true), true);
    assert.equal(readMiotPower(false), false);
    assert.equal(readMiotPower(1), true);
    assert.equal(readMiotPower(0), false);
    assert.equal(readMiotPower(2), null);
    assert.equal(readMiotPower("1"), null);
  });
});

describe("Mains breaker (#265)", () => {
  const corpus = JSON.parse(readFileSync(resolve(process.cwd(), "../Tests/Fixtures/miot_golden.json"), "utf8")) as {
    specs: Record<string, unknown>;
  };
  const breaker = parseMiotDeviceSpec(corpus.specs["sanmei.valve.s1"]);
  const water = parseMiotDeviceSpec(corpus.specs["golden.valve.water"]);

  it("only a power-metering valve counts as a breaker", () => {
    assert.ok(breaker && water);
    assert.equal(isMainsBreaker(breaker), true);
    assert.equal(isMainsBreaker(water), false);
    assert.equal(MiotSynthesizer.buildDeviceKind("w", water, new Map()), null);
  });

  it("refuses every write, even where the spec says writable", () => {
    assert.ok(breaker);
    for (const command of [
      { kind: "setSwitch", entityId: "miot:b:2", isOn: false },
      { kind: "setSwitch", entityId: "miot:b:2", isOn: true },
      { kind: "setSwitch", entityId: "miot:b:5", isOn: true },
    ] as const) {
      assert.throws(() => MiotCommandMapper.map(command, breaker), /electronic-valve/);
    }
  });
});

describe("Windows curtain control (#279)", () => {
  function cover(position: number | null, motion: "stopped" | "opening" | "closing" = "stopped"): SmartDevice {
    return {
      id: "did_curtain",
      name: "客厅窗帘",
      roomId: "room_living",
      roomName: "客厅",
      model: "fixture.curtain.single",
      isOnline: true,
      kind: {
        kind: "cover",
        entityId: "miot:did_curtain:2",
        subtype: "curtain",
        positionPercent: position,
        positionWritable: true,
        openDescription: "Open",
        closeDescription: "Close",
        pauseDescription: "Pause",
        batteryPercent: null,
        faultText: null,
        motion,
      },
    };
  }

  function coverHost(device: SmartDevice) {
    const fake = {
      settings: { connectionMode: "demo", habitLearningEnabled: false },
      sourceRevision: 0,
      devices: [device],
      sourceEpoch: new SourceEpoch(),
      replyBanner: null as { text: string; source: string; isError?: boolean } | null,
      grokBballCelebrationUntil: 0,
      lastUndoAction: null as unknown,
      render: () => {},
      async applyCommand(command: DeviceCommand, readBackPower = false): Promise<boolean> {
        return applyCommand(fake as unknown as MenuMijiaWindowsApp, command, readBackPower);
      },
    };
    return fake;
  }

  it("applies motor writes and confirms covers without a power read-back", async () => {
    const device = cover(0);
    const fake = coverHost(device);
    const host = fake as unknown as MenuMijiaWindowsApp;
    const kind = device.kind;
    assert.equal(kind.kind, "cover");
    if (kind.kind !== "cover") assert.fail("Expected cover");

    const open = IntentValidator.commandsForIntent(
      { targetId: device.id, operation: { kind: "power", isOn: true } },
      device,
    )[0];
    assert.ok(open);
    await executeSingleCommand(
      host,
      device,
      open,
      "已打开客厅窗帘",
      { targetId: device.id, operation: { kind: "power", isOn: true } },
      true,
    );
    assert.equal(kind.positionPercent, 100);
    assert.equal(kind.motion, "opening");
    assert.notEqual(fake.replyBanner?.isError, true);

    kind.positionPercent = 40;
    kind.motion = "stopped";
    const close = IntentValidator.commandsForIntent(
      { targetId: device.id, operation: { kind: "power", isOn: false } },
      device,
    )[0];
    assert.ok(close);
    await executeSingleCommand(
      host,
      device,
      close,
      "已关闭客厅窗帘",
      { targetId: device.id, operation: { kind: "power", isOn: false } },
      true,
    );
    assert.equal(kind.positionPercent, 0);
    assert.equal(kind.motion, "closing");
    assert.notEqual(fake.replyBanner?.isError, true);

    kind.positionPercent = 40;
    kind.motion = "opening";
    const stop = IntentValidator.commandsForIntent(
      { targetId: device.id, operation: { kind: "power", isOn: false } },
      device,
    )[0];
    assert.deepEqual(stop, { kind: "setSelectOption", entityId: "miot:did_curtain:2", option: "Pause" });
    await executeSingleCommand(
      host,
      device,
      stop!,
      "已停止客厅窗帘",
      { targetId: device.id, operation: { kind: "power", isOn: false } },
      true,
    );
    assert.equal(kind.positionPercent, 40);
    assert.equal(kind.motion, "stopped");
    assert.notEqual(fake.replyBanner?.isError, true);
  });

  it("stops a moving curtain even when its position is unknown", async () => {
    const device = cover(null, "opening");
    const fake = coverHost(device);
    const host = fake as unknown as MenuMijiaWindowsApp;
    const kind = device.kind;
    assert.equal(kind.kind, "cover");
    if (kind.kind !== "cover") assert.fail("Expected cover");
    assert.equal(kind.positionPercent, null);

    const stop = IntentValidator.commandsForIntent(
      { targetId: device.id, operation: { kind: "power", isOn: true } },
      device,
    )[0];
    assert.deepEqual(stop, { kind: "setSelectOption", entityId: "miot:did_curtain:2", option: "Pause" });

    await executeSingleCommand(
      host,
      device,
      stop!,
      "已停止客厅窗帘",
      { targetId: device.id, operation: { kind: "power", isOn: true } },
      true,
    );
    assert.equal(kind.positionPercent, null);
    assert.equal(kind.motion, "stopped");
    assert.notEqual(fake.replyBanner?.isError, true);
  });

  it("keeps an open curtain out of active counts", () => {
    const open = cover(60);
    assert.equal(isDeviceActiveOn(open), true);
    assert.equal(isActiveDevice(open), false);
  });
});

describe("MIoT parameterized actions", () => {
  it("maps parameterized MIoT action inputs and rejects missing or out-of-domain arguments (#7)", () => {
    const spec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:pet-feeder:0000A06C:mmgg-feeder:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:pet-feeder:00007847:mmgg-feeder:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:feeding-measure:00000080:mmgg-feeder:1",
              format: "uint8",
              access: ["write"],
              "value-range": [1, 10, 1],
            },
          ],
          actions: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:action:pet-food-out:0000282B:mmgg-feeder:1",
              in: [1],
            },
          ],
        },
      ],
    });
    assert.ok(spec);
    assert.throws(
      () => MiotCommandMapper.map({ kind: "pressButton", entityId: "miot-action:feeder:2:1" }, spec),
      /Action needs inputs/,
    );
    const mapped = MiotCommandMapper.map(
      { kind: "pressButton", entityId: "miot-action:feeder:2:1", arguments: [3] },
      spec,
    );
    assert.deepEqual(mapped, {
      kind: "action",
      call: { did: "feeder", siid: 2, aiid: 1, inputs: [3] },
    });
    const clamped = MiotCommandMapper.map(
      { kind: "pressButton", entityId: "miot-action:feeder:2:1", arguments: [99] },
      spec,
    );
    assert.deepEqual(clamped, {
      kind: "action",
      call: { did: "feeder", siid: 2, aiid: 1, inputs: [10] },
    });
    assert.throws(
      () => MiotCommandMapper.map({ kind: "pressButton", entityId: "miot-action:feeder:2:1", arguments: [1, 2] }, spec),
      /Unsupported action inputs/,
    );
  });

  it("matches delay-off, preheat, and cooked before generic off/heat/cook and coerces float toggle writes", () => {
    const ovenSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:oven:0000A04E:chunmi-oven1:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:oven:00007862:chunmi-oven1:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:status:00000007:chunmi-oven1:1",
              format: "uint8",
              access: ["read"],
              "value-list": [
                { value: 1, description: "Delay-Off" },
                { value: 2, description: "Preheating" },
                { value: 3, description: "Cooked" },
              ],
            },
          ],
          actions: [],
        },
      ],
    })!;
    const record = { did: "ov1", name: "烤箱", model: "chunmi.oven.v1", isOnline: true, specType: null };
    for (const [val, expected] of [[1, "延时关机"], [2, "预热中"], [3, "已完成"]] as const) {
      const home = MiotSynthesizer.synthesize([record], [], { "chunmi.oven.v1": ovenSpec }, new Map([["ov1.2.1", val]]));
      const dev = home.devices[0]!;
      assert.equal(dev.kind.kind, "sensor");
      if (dev.kind.kind === "sensor") {
        assert.equal(dev.kind.statusText, expected);
      }
    }

    const spkSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:speaker:0000A015:test-spk:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:speaker:0000781C:test-spk:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:volume:00000013:test-spk:1", format: "uint8", access: ["read"], "value-range": [0, 100, 1] },
            { iid: 2, type: "urn:miot-spec-v2:property:mute:00000040:test-spk:1", format: "float", access: ["read", "write"], "value-range": [0, 1, 1] },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:ptc-bath-heater:0000783B:test-spk:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test-spk:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
      ],
    })!;
    assert.deepEqual(
      MiotCommandMapper.map({ kind: "setSwitch", entityId: "miot:spk1:2", isOn: true }, spkSpec),
      { kind: "setProps", writes: [{ did: "spk1", siid: 2, piid: 2, value: 1 }] },
    );
    const spkHome = MiotSynthesizer.synthesize(
      [{ did: "spk1", name: "音箱", model: "xiaomi.speaker.test", isOnline: true, specType: null }],
      [],
      { "xiaomi.speaker.test": spkSpec },
      new Map(),
    );
    assert.equal(deviceStatusSummary(spkHome.devices[0]!), "待机");

    const lightInvertedSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:light:0000A001:test-lgt:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:light:00007802:test-lgt:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test-lgt:1", format: "bool", access: ["read", "write"] },
            { iid: 3, type: "urn:miot-spec-v2:property:color-temperature:0000000F:test-lgt:1", format: "uint32", access: ["read"], "value-range": [6500, 2700, 100] },
          ],
          actions: [],
        },
      ],
    })!;
    const acNoTargetSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:air-conditioner:0000A004:test-ac:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:air-conditioner:0000780F:test-ac:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test-ac:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
      ],
    })!;
    const capHome = MiotSynthesizer.synthesize(
      [
        { did: "lgt1", name: "筒灯", model: "yeelink.light.test", isOnline: true, specType: null },
        { did: "ac1", name: "空调", model: "xiaomi.ac.test", isOnline: true, specType: null },
      ],
      [],
      { "yeelink.light.test": lightInvertedSpec, "xiaomi.ac.test": acNoTargetSpec },
      new Map([["lgt1.2.1", true], ["ac1.2.1", true]]),
    );
    const lgt = capHome.devices.find((d) => d.id === "lgt1")!;
    assert.equal(lgt.kind.kind, "light");
    if (lgt.kind.kind === "light") {
      assert.equal(lgt.kind.brightnessWritable, false);
      assert.equal(lgt.kind.colorWritable, false);
      assert.equal(lgt.kind.minKelvin, 2700);
      assert.equal(lgt.kind.maxKelvin, 6500);
    }
    const ac = capHome.devices.find((d) => d.id === "ac1")!;
    assert.equal(ac.kind.kind, "climate");
    if (ac.kind.kind === "climate") {
      assert.equal(ac.kind.temperatureWritable, false);
    }

    const writeOnlyLightSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:light:0000A001:test-wo:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:light:00007802:test-wo:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test-wo:1", format: "bool", access: ["read", "write"] },
            { iid: 2, type: "urn:miot-spec-v2:property:brightness:0000000D:test-wo:1", format: "uint8", access: ["write"], "value-range": [1, 100, 1] },
            { iid: 3, type: "urn:miot-spec-v2:property:color-temperature:0000000F:test-wo:1", format: "uint32", access: ["write"], "value-range": [3000, 5700, 100] },
          ],
          actions: [],
        },
      ],
    })!;
    const writeOnlyAcSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:air-conditioner:0000A004:test-wo:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:air-conditioner:0000780F:test-wo:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test-wo:1", format: "bool", access: ["read", "write"] },
            { iid: 2, type: "urn:miot-spec-v2:property:target-temperature:00000021:test-wo:1", format: "float", access: ["write"], "value-range": [18, 28, 0.5] },
          ],
          actions: [],
        },
      ],
    })!;
    const woLightRec = { did: "wo-lgt", name: "射灯", model: "yeelink.light.wo", isOnline: true, specType: null };
    const woAcRec = { did: "wo-ac", name: "空调", model: "xiaomi.ac.wo", isOnline: true, specType: null };
    assert.deepEqual(MiotSynthesizer.requiredProps(woLightRec, writeOnlyLightSpec), [{ did: "wo-lgt", siid: 2, piid: 1 }]);
    assert.deepEqual(MiotSynthesizer.requiredProps(woAcRec, writeOnlyAcSpec), [{ did: "wo-ac", siid: 2, piid: 1 }]);
    const woHome = MiotSynthesizer.synthesize(
      [woLightRec, woAcRec],
      [],
      { "yeelink.light.wo": writeOnlyLightSpec, "xiaomi.ac.wo": writeOnlyAcSpec },
      new Map([["wo-lgt.2.1", true], ["wo-ac.2.1", true]]),
    );
    const woLgt = woHome.devices.find((d) => d.id === "wo-lgt")!;
    assert.equal(woLgt.kind.kind, "light");
    if (woLgt.kind.kind === "light") {
      assert.equal(woLgt.kind.brightnessWritable, undefined);
      assert.equal(woLgt.kind.colorWritable, undefined);
      assert.equal(woLgt.kind.brightnessPercent, null);
      assert.equal(woLgt.kind.colorTempKelvin, null);
      assert.equal(woLgt.kind.minKelvin, 3000);
      assert.equal(woLgt.kind.maxKelvin, 5700);
    }
    assert.equal(woHome.deviceFacets?.["wo-lgt"], undefined);
    const woAc = woHome.devices.find((d) => d.id === "wo-ac")!;
    assert.equal(woAc.kind.kind, "climate");
    if (woAc.kind.kind === "climate") {
      assert.equal(woAc.kind.temperatureWritable, undefined);
      assert.equal(woAc.kind.minTemp, 18);
      assert.equal(woAc.kind.maxTemp, 28);
      assert.equal(woAc.kind.step, 0.5);
    }
    assert.equal(woHome.deviceFacets?.["wo-ac"], undefined);
  });
});

describe("MiotCommandMapper write target parity with macOS (MBH-08)", () => {
  function resolvedPropTarget(spec: MiotDeviceSpec, command: DeviceCommand): { service: string; prop: string; value: unknown } {
    const mapped = MiotCommandMapper.map(command, spec);
    assert.equal(mapped.kind, "setProps");
    assert.equal(mapped.writes.length, 1);
    const write = mapped.writes[0]!;
    const svc = spec.services.find((s) => s.iid === write.siid);
    assert.ok(svc, `expected service siid ${write.siid}`);
    const prop = svc.properties.find((p) => p.iid === write.piid);
    assert.ok(prop, `expected property piid ${write.piid} on service ${svc.iid}`);
    return { service: miotShortName(svc.type), prop: miotShortName(prop.type), value: write.value };
  }

  it("mediaSetVolume prefers companion speaker volume on television/stb, falls back to addressed service, and scopes speaker strictly to addressed service", () => {
    const tvBothSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:television:0000A010:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:television:0000781B:test:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:volume:00000019:test:1", format: "uint8", access: ["read", "write"], "value-range": [0, 100, 1] },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:speaker:0000781C:test:1",
          properties: [
            { iid: 5, type: "urn:miot-spec-v2:property:volume:00000019:test:1", format: "uint8", access: ["read", "write"], "value-range": [0, 100, 1] },
          ],
          actions: [],
        },
      ],
    })!;
    assert.deepEqual(
      resolvedPropTarget(tvBothSpec, { kind: "mediaSetVolume", entityId: "miot:tv1:2", level: 0.4 }),
      { service: "speaker", prop: "volume", value: 40 },
    );

    const stbFallbackSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:stb:0000A011:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:stb:0000781B:test:1",
          properties: [
            { iid: 4, type: "urn:miot-spec-v2:property:volume:00000019:test:1", format: "uint8", access: ["read", "write"], "value-range": [0, 100, 1] },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:speaker:0000781C:test:1",
          properties: [
            { iid: 5, type: "urn:miot-spec-v2:property:volume:00000019:test:1", format: "uint8", access: ["read"], "value-range": [0, 100, 1] },
          ],
          actions: [],
        },
      ],
    })!;
    assert.deepEqual(
      resolvedPropTarget(stbFallbackSpec, { kind: "mediaSetVolume", entityId: "miot:stb1:2", level: 0.55 }),
      { service: "stb", prop: "volume", value: 55 },
    );

    const twoSpeakerSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:speaker:0000A015:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:speaker:0000781C:test:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:volume:00000019:test:1", format: "uint8", access: ["read", "write"], "value-range": [0, 100, 1] },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:speaker:0000781C:test:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:volume:00000019:test:1", format: "uint8", access: ["read"], "value-range": [0, 100, 1] },
          ],
          actions: [],
        },
      ],
    })!;
    assert.throws(
      () => MiotCommandMapper.map({ kind: "mediaSetVolume", entityId: "miot:spk1:3", level: 0.3 }, twoSpeakerSpec),
      /Unsupported property: volume/,
    );
  });

  it("setSelectOption never falls through past writable motor-control, avoids non-humidifier fan-level leakage, and keeps MIoT humidifier fan-level working", () => {
    const motorAndModeSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:curtain:0000A00C:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:curtain:00007816:test:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:motor-control:00000038:test:1",
              format: "uint8",
              access: ["write"],
              "value-list": [{ value: 1, description: "Open" }, { value: 2, description: "Close" }],
            },
            {
              iid: 2,
              type: "urn:miot-spec-v2:property:mode:00000008:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 0, description: "Quiet" }],
            },
          ],
          actions: [],
        },
      ],
    })!;
    assert.deepEqual(
      resolvedPropTarget(motorAndModeSpec, { kind: "setSelectOption", entityId: "miot:c1:2", option: "Open" }),
      { service: "curtain", prop: "motor-control", value: 1 },
    );
    assert.throws(
      () => MiotCommandMapper.map({ kind: "setSelectOption", entityId: "miot:c1:2", option: "Quiet" }, motorAndModeSpec),
      /Unsupported select option: Quiet/,
    );

    // Without motor-control: addressed mode -> appliance mode -> night-shot, never shadowed by or leaking into fan-level.
    const applianceAndFanSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:water-heater:0000A02A:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:water-heater:0000783E:test:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:fan-control:00007809:test:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:fan-level:00000016:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 1, description: "Auto" }, { value: 2, description: "Turbo" }],
            },
          ],
          actions: [],
        },
        {
          iid: 4,
          type: "urn:miot-spec-v2:service:boiler:0000783F:test:1",
          properties: [
            {
              iid: 2,
              type: "urn:miot-spec-v2:property:mode:00000008:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 9, description: "Auto" }],
            },
          ],
          actions: [],
        },
      ],
    })!;
    assert.deepEqual(
      resolvedPropTarget(applianceAndFanSpec, { kind: "setSelectOption", entityId: "miot:wh1:2", option: "Auto" }),
      { service: "boiler", prop: "mode", value: 9 },
    );
    assert.throws(
      () => MiotCommandMapper.map({ kind: "setSelectOption", entityId: "miot:wh1:2", option: "Turbo" }, applianceAndFanSpec),
      /Unsupported select option: Turbo/,
    );

    const addressedModeAndNightShotSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:camera:0000A01C:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:camera-control:0000782F:test:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:mode:00000008:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 1, description: "Home" }],
            },
            {
              iid: 2,
              type: "urn:miot-spec-v2:property:night-shot:00000057:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 2, description: "AlwaysOn" }],
            },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:boiler:0000783F:test:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:mode:00000008:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 8, description: "Home" }],
            },
          ],
          actions: [],
        },
      ],
    })!;
    assert.deepEqual(
      resolvedPropTarget(addressedModeAndNightShotSpec, { kind: "setSelectOption", entityId: "miot:cam1:2", option: "Home" }),
      { service: "camera-control", prop: "mode", value: 1 },
    );
    assert.deepEqual(
      resolvedPropTarget(addressedModeAndNightShotSpec, { kind: "setSelectOption", entityId: "miot:cam1:2", option: "AlwaysOn" }),
      { service: "camera-control", prop: "night-shot", value: 2 },
    );

    // Regression: MIoT humidifier cards (zhimi.humidifier.ca4) still resolve addressed humidifier.fan-level.
    const humSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:humidifier:0000A00E:zhimi-ca4:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:humidifier:00007818:zhimi-ca4:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:zhimi-ca4:1", format: "bool", access: ["read", "write"] },
            {
              iid: 5,
              type: "urn:miot-spec-v2:property:fan-level:00000016:zhimi-ca4:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 0, description: "Auto" }, { value: 1, description: "Silent" }],
            },
          ],
          actions: [],
        },
      ],
    })!;
    assert.deepEqual(
      resolvedPropTarget(humSpec, { kind: "setSelectOption", entityId: "miot:hum1:2", option: "Silent" }),
      { service: "humidifier", prop: "fan-level", value: 1 },
    );
  });

  it("setNumberValue writes target-position or target-temperature on the addressed service only, while cover and fridge (plus undo) senders still resolve", () => {
    const companionTempSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:water-heater:0000A02A:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:water-heater:0000783E:test:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:boiler:0000783F:test:1",
          properties: [
            { iid: 2, type: "urn:miot-spec-v2:property:target-temperature:00000021:test:1", format: "uint8", access: ["read", "write"], "value-range": [30, 75, 1] },
          ],
          actions: [],
        },
      ],
    })!;
    assert.throws(
      () => MiotCommandMapper.map({ kind: "setNumberValue", entityId: "miot:wh1:2", value: 50 }, companionTempSpec),
      /Unsupported property: target-temperature/,
    );

    // Regression: cover target-position still resolves on addressed service.
    const coverSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:curtain:0000A00C:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:curtain:00007816:test:1",
          properties: [
            { iid: 7, type: "urn:miot-spec-v2:property:target-position:0000003A:test:1", format: "uint8", access: ["read", "write"], "value-range": [0, 100, 1] },
          ],
          actions: [],
        },
      ],
    })!;
    assert.deepEqual(
      resolvedPropTarget(coverSpec, { kind: "setNumberValue", entityId: "miot:cur1:2", value: 45 }),
      { service: "curtain", prop: "target-position", value: 45 },
    );

    // Regression: fridge and fridge undo target each fridge-chamber directly.
    const fridgeSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:fridge:0000A00F:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:fridge:00007819:test:1",
          properties: [],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:fridge-chamber:0000781A:test:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:target-temperature:00000021:test:1", format: "int8", access: ["read", "write"], "value-range": [2, 8, 1] },
          ],
          actions: [],
        },
        {
          iid: 4,
          type: "urn:miot-spec-v2:service:fridge-chamber:0000781A:test:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:target-temperature:00000021:test:1", format: "int8", access: ["read", "write"], "value-range": [-24, -15, 1] },
          ],
          actions: [],
        },
      ],
    })!;
    const fridgeHome = MiotSynthesizer.synthesize(
      [{ did: "fr1", name: "冰箱", model: "viomi.fridge.test", isOnline: true, specType: fridgeSpec.type }],
      [],
      { "viomi.fridge.test": fridgeSpec },
      new Map([["fr1.3.1", 4], ["fr1.4.1", -18]]),
    );
    const fridgeDev = fridgeHome.devices[0]!;
    assert.equal(fridgeDev.kind.kind, "fridge");
    if (fridgeDev.kind.kind === "fridge") {
      assert.ok(fridgeDev.kind.fridgeTargetEntityId);
      assert.ok(fridgeDev.kind.freezerTargetEntityId);
      const stepFridge: DeviceCommand = { kind: "setNumberValue", entityId: fridgeDev.kind.fridgeTargetEntityId, value: 5 };
      assert.deepEqual(resolvedPropTarget(fridgeSpec, stepFridge), {
        service: "fridge-chamber",
        prop: "target-temperature",
        value: 5,
      });
      const undoCmds = inverseCommands(fridgeDev, stepFridge);
      assert.equal(undoCmds.length, 1);
      assert.deepEqual(resolvedPropTarget(fridgeSpec, undoCmds[0]!), {
        service: "fridge-chamber",
        prop: "target-temperature",
        value: 4,
      });
      const stepFreezer: DeviceCommand = { kind: "setNumberValue", entityId: fridgeDev.kind.freezerTargetEntityId, value: -20 };
      assert.deepEqual(resolvedPropTarget(fridgeSpec, stepFreezer), {
        service: "fridge-chamber",
        prop: "target-temperature",
        value: -20,
      });
    }
  });

  it("setClimateFanMode follows macOS writeListValue order without appliance-first lookup and still resolves hood fan-level rows", () => {
    const orderSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:air-conditioner:0000A004:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:air-conditioner:0000780F:test:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:water-heater:0000783E:test:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:fan-level:00000016:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 9, description: "High" }],
            },
          ],
          actions: [],
        },
        {
          iid: 4,
          type: "urn:miot-spec-v2:service:fan-control:00007809:test:1",
          properties: [
            {
              iid: 2,
              type: "urn:miot-spec-v2:property:fan-level:00000016:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 3, description: "High" }],
            },
          ],
          actions: [],
        },
      ],
    })!;
    // fan-control must win over an earlier appliance service (water-heater).
    assert.deepEqual(
      resolvedPropTarget(orderSpec, { kind: "setClimateFanMode", entityId: "miot:ac1:2", fanMode: "High" }),
      { service: "fan-control", prop: "fan-level", value: 3 },
    );

    // Addressed service wins over fan-control, and air-purifier-favorite wins over air-fresh-favorite and other services.
    const fullOrderSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:air-conditioner:0000A004:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:air-conditioner:0000780F:test:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:fan-level:00000016:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 1, description: "LocalOnly" }],
            },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:water-heater:0000783E:test:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:fan-level:00000016:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [
                { value: 9, description: "LocalOnly" },
                { value: 10, description: "PurifierFav" },
                { value: 11, description: "FreshFav" },
                { value: 12, description: "SpecFallback" },
              ],
            },
          ],
          actions: [],
        },
        {
          iid: 4,
          type: "urn:miot-spec-v2:service:air-fresh-favorite:0000780C:test:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:fan-level:00000016:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [
                { value: 20, description: "PurifierFav" },
                { value: 21, description: "FreshFav" },
              ],
            },
          ],
          actions: [],
        },
        {
          iid: 5,
          type: "urn:miot-spec-v2:service:air-purifier-favorite:0000780B:test:1",
          properties: [
            {
              iid: 1,
              type: "urn:miot-spec-v2:property:fan-level:00000016:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 30, description: "PurifierFav" }],
            },
          ],
          actions: [],
        },
      ],
    })!;
    assert.deepEqual(
      resolvedPropTarget(fullOrderSpec, { kind: "setClimateFanMode", entityId: "miot:ac1:2", fanMode: "LocalOnly" }),
      { service: "air-conditioner", prop: "fan-level", value: 1 },
    );
    assert.deepEqual(
      resolvedPropTarget(fullOrderSpec, { kind: "setClimateFanMode", entityId: "miot:ac1:2", fanMode: "PurifierFav" }),
      { service: "air-purifier-favorite", prop: "fan-level", value: 30 },
    );
    assert.deepEqual(
      resolvedPropTarget(fullOrderSpec, { kind: "setClimateFanMode", entityId: "miot:ac1:2", fanMode: "FreshFav" }),
      { service: "air-fresh-favorite", prop: "fan-level", value: 21 },
    );
    assert.deepEqual(
      resolvedPropTarget(fullOrderSpec, { kind: "setClimateFanMode", entityId: "miot:ac1:2", fanMode: "SpecFallback" }),
      { service: "water-heater", prop: "fan-level", value: 12 },
    );

    // Regression: hood fan-level row (`bindEvents.ts:1720`) uses `dev.kind.fanLevel.entityId`.
    const hoodSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:hood:0000A01B:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:hood:0000782B:test:1",
          properties: [
            { iid: 1, type: "urn:miot-spec-v2:property:on:00000006:test:1", format: "bool", access: ["read", "write"] },
          ],
          actions: [],
        },
        {
          iid: 3,
          type: "urn:miot-spec-v2:service:fan-control:00007809:test:1",
          properties: [
            {
              iid: 2,
              type: "urn:miot-spec-v2:property:fan-level:00000016:test:1",
              format: "uint8",
              access: ["read", "write"],
              "value-list": [{ value: 1, description: "Low" }, { value: 2, description: "High" }],
            },
          ],
          actions: [],
        },
      ],
    })!;
    const hoodHome = MiotSynthesizer.synthesize(
      [{ did: "hd1", name: "油烟机", model: "viomi.hood.test", isOnline: true, specType: hoodSpec.type }],
      [],
      { "viomi.hood.test": hoodSpec },
      new Map<string, unknown>([["hd1.2.1", true], ["hd1.3.2", 1]]),
    );
    const hoodDev = hoodHome.devices[0]!;
    assert.equal(hoodDev.kind.kind, "appliance");
    if (hoodDev.kind.kind === "appliance") {
      assert.ok(hoodDev.kind.fanLevel);
      assert.deepEqual(
        resolvedPropTarget(hoodSpec, {
          kind: "setClimateFanMode",
          entityId: hoodDev.kind.fanLevel.entityId,
          fanMode: "High",
        }),
        { service: "fan-control", prop: "fan-level", value: 2 },
      );
    }

    // pressButton on a light toggle action stays accepted (used for advanced facet actions).
    const lightToggleSpec = parseMiotDeviceSpec({
      type: "urn:miot-spec-v2:device:light:0000A001:test:1",
      services: [
        {
          iid: 2,
          type: "urn:miot-spec-v2:service:light:00007802:test:1",
          properties: [],
          actions: [{ iid: 1, type: "urn:miot-spec-v2:action:toggle:00002811:test:1", in: [] }],
        },
      ],
    })!;
    assert.deepEqual(
      MiotCommandMapper.map({ kind: "pressButton", entityId: "miot-action:l1:2:1" }, lightToggleSpec),
      { kind: "action", call: { did: "l1", siid: 2, aiid: 1, inputs: [] } },
    );
  });
});
