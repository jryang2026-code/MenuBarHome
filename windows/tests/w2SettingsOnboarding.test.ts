import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import {
  clickElement as click,
  closeTestWindow,
  element,
  field,
  installCssEscape,
  mountTestWindow,
  startDemoApp,
  suppressDailyUpdateCheck,
  toggleCheckbox as toggle,
  typeIntoField as type,
  waitForCondition as waitFor,
} from "./uiHarness.js";
import {
  makeCameraDevice,
  makeCoverDevice,
  makeDevice,
  makeFacetControl,
  makeGenericDevice,
  makeLightDevice,
  makePlugDevice,
  makeSensorDevice,
  makeSpeakerDevice,
  makeTvDevice,
} from "./helpers/fixtures.js";
import { assertMissing } from "./dom.js";
import { setLanguage } from "../src/core/i18n.js";
import {
  miSessionFingerprint,
  miSessionRejectedStorageKey,
  persistMiSessionExpired,
} from "../src/core/pollingPolicy.js";
import { serializeMiSession } from "../src/core/secureStore.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { hasPendingMiVaultDeletion } from "../src/ui/speechGuard.js";

let dom: Window;

beforeEach(() => {
  dom = mountTestWindow();
  installCssEscape();
  setLanguage("zh-Hans");
  suppressDailyUpdateCheck();
});

afterEach(async () => {
  setLanguage("zh-Hans");
  await closeTestWindow(dom);
});

describe("Wave 2 · A16 Multi-Step Onboarding Guide", () => {
  for (const exit of ["#btn-skip-onboarding", "#btn-close-onboarding"]) {
    it(`returns to the demo home after leaving the connection guide via ${exit}`, async () => {
      const app = startDemoApp();
      const demoDevices = app.devices.map((device) => device.id);
      assert.ok(demoDevices.length > 0);

      await click('[data-connection-action="leaveDemo"]');
      assert.equal(app.activeSheet, "onboarding");
      assert.equal(app.settings.connectionMode, "demo");
      assert.equal(document.querySelector('[data-onboarding-mode][aria-checked="true"]'), null);

      await click('[data-onboarding-mode="homeAssistant"]');
      await click(exit);
      assert.equal(app.activeSheet, "none");
      assert.equal(app.settings.connectionMode, "demo");
      assert.deepEqual(app.devices.map((device) => device.id), demoDevices);
      assert.equal(JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "{}").connectionMode, "demo");
      assert.ok(document.querySelector('.cc-header .cc-mode-pill.is-demo'));
    });
  }

  it("supports Xiaomi QR / Home Assistant / Demo switching, launch-at-login, and reopen from Settings", async () => {
    const invoked: Array<{ cmd: string; args?: Record<string, unknown> }> = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (cmd: string, args?: Record<string, unknown>) => {
          invoked.push({ cmd, args });
          if (cmd === "ha_verify_onboarding") return { areas: [], devices: [], entities: [], states: [] };
          return undefined;
        },
      },
      configurable: true,
    });

    localStorage.setItem(STORAGE_KEY, JSON.stringify({}));
    const app = new MenuMijiaWindowsApp(element("#app"));
    app.render();
    await setImmediate();

    assert.equal(app.activeSheet, "onboarding");
    assert.ok(document.querySelector(".cc-sheet"));
    assert.ok(document.querySelector(".cc-sheet-footer"));
    assertMissing(document.querySelector(".cc-settings-sheet"));
    assertMissing(document.querySelector(".cc-settings-top"));
    assertMissing(document.querySelector(".cc-sheet-body"));

    await click('[data-onboarding-mode="homeAssistant"]');
    app.devices = [
      makeLightDevice({
        id: "light.old_home",
        name: "旧家台灯",
        roomId: "study",
        roomName: "书房",
        model: "ha.light",
        entityId: "light.old_home",
      }),
    ];
    app.refreshHADevices = async () => {};
    type("#onboarding-ha-url", "192.168.1.50:8123");
    type("#onboarding-ha-token", "ha-long-token");
    await click("#btn-onboarding-connect-ha");
    assert.equal(app.settings.connectionMode, "homeAssistant");
    assert.equal(app.settings.haBaseURL, "http://192.168.1.50:8123");
    assert.equal(app.settings.haToken, "ha-long-token");
    assert.equal(app.devices.length, 0, "connecting a new HA identity clears previous home rows");

    await click('[data-onboarding-mode="demo"]');
    assert.equal(app.settings.connectionMode, "demo");
    assert.ok(document.querySelector("[data-onboarding-demo-banner]"));

    toggle("#onboarding-launch-at-login", true);
    await setImmediate();
    assert.equal(app.settings.launchAtLogin, true);
    assert.ok(invoked.some((c) => c.cmd === "set_launch_at_login" && c.args?.enabled === true));

    await click("#btn-finish-onboarding");
    assert.equal(app.activeSheet, "none");
    assert.equal(app.settings.hasCompletedOnboarding, true);

    await click("#btn-settings");
    await click("#btn-reopen-onboarding");
    assert.equal(app.activeSheet, "onboarding");
    assert.ok(document.querySelector('[data-onboarding-step="1"]'));
  });
});

describe("Wave 2 · A16 Safety Guards (Unsaved Draft, Advanced Facets, Revoke All, Launch-at-Login Readback)", () => {
  it("prompts before closing Settings when unsaved draft edits exist, supporting keep, discard, and save", async () => {
    const app = startDemoApp();
    await click("#btn-settings");
    await click('[data-settings-tab="connection"]');
    type("#settings-ha-url", "http://unsaved-ha.local:8123");

    await click("#btn-close-settings");
    assert.equal(app.activeSheet, "settings");
    assert.equal(element("#settings-unsaved-confirm").hidden, false);

    await click("#btn-cancel-close-settings");
    assert.equal(element("#settings-unsaved-confirm").hidden, true);
    assert.equal(field("#settings-ha-url").value, "http://unsaved-ha.local:8123");

    await click("#btn-close-settings");
    await click("#btn-discard-settings");
    assert.equal(app.activeSheet, "none");
    assert.equal(app.settings.haBaseURL, "");

    await click("#btn-settings");
    type("#settings-ha-url", "http://saved-on-close.local:8123");
    await click("#btn-close-settings");
    await click("#btn-confirm-save-settings");
    assert.equal(app.activeSheet, "none");
    assert.equal(app.settings.haBaseURL, "http://saved-on-close.local:8123");
  });

  it("requires destructive risk confirmation when enabling #settings-allow-advanced-facets", async () => {
    const app = startDemoApp();
    await click("#btn-settings");
    await click('[data-settings-tab="safety"]');

    assert.equal(app.settings.allowAdvancedFacetWrites, false);
    toggle("#settings-allow-advanced-facets", true);
    await setImmediate();

    assert.equal(field("#settings-allow-advanced-facets").checked, false);
    assert.equal(app.settings.allowAdvancedFacetWrites, false);
    const confirmBox = element("#settings-advanced-facets-confirm");
    assert.equal(confirmBox.hidden, false);
    assert.match(confirmBox.textContent ?? "", /门锁|水阀|取暖/);

    await click("#btn-cancel-advanced-facets");
    assert.equal(confirmBox.hidden, true);
    assert.equal(app.settings.allowAdvancedFacetWrites, false);

    toggle("#settings-allow-advanced-facets", true);
    await click("#btn-confirm-advanced-facets");
    assert.equal(app.settings.allowAdvancedFacetWrites, true);
    assert.equal(field("#settings-allow-advanced-facets").checked, true);

    toggle("#settings-allow-advanced-facets", false);
    await setImmediate();
    assert.equal(app.settings.allowAdvancedFacetWrites, false);

    setLanguage("en");
    app.settings.interfaceLanguage = "en";
    app.render();
    toggle("#settings-allow-advanced-facets", true);
    assert.equal(element("#btn-cancel-advanced-facets").textContent?.trim(), "Cancel");
  });

  it("revokes all credentials and sessions after secondary confirmation", async () => {
    const deletedCredentials: string[] = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (cmd: string, args?: Record<string, unknown>) => {
          if (cmd === "secure_store_delete" && typeof args?.name === "string") {
            deletedCredentials.push(args.name);
          }
          return undefined;
        },
      },
      configurable: true,
    });

    const app = startDemoApp({
      connectionMode: "homeAssistant",
      haBaseURL: "https://ha.example.com",
    });
    const session = {
      userId: "88889999",
      cUserId: "c1",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok",
      passToken: "",
      region: "cn" as const,
    };
    app.settings.miSession = session;
    app.miSessionExpired = true;
    persistMiSessionExpired(session, true);
    assert.ok(localStorage.getItem(miSessionRejectedStorageKey(miSessionFingerprint(session))));
    app.expandedDeviceId = "demo_light_1";
    app.waitingDeviceIds.add("demo_light_1");
    app.unresolvedRoomDids.add("did_orphan");
    app.settings.haToken = "ha-secret";

    await click("#btn-settings");
    await click('[data-settings-tab="connection"]');
    const haUrlInput = element<HTMLInputElement>("#settings-ha-url");
    const haTokenInput = element<HTMLInputElement>("#settings-ha-token");
    haUrlInput.value = "http://192.168.1.99:8123";
    haTokenInput.value = "dirty-ha-token";
    await click('[data-settings-tab="about"]');

    await click("#btn-revoke-all-credentials");
    assert.equal(element("#settings-revoke-all-confirm").hidden, false);

    await click("#btn-cancel-revoke-all");
    assert.equal(element("#settings-revoke-all-confirm").hidden, true);
    assert.equal(app.settings.haToken, "ha-secret");

    await click("#btn-revoke-all-credentials");
    await click("#btn-confirm-revoke-all");
    await waitFor(
      () =>
        deletedCredentials.includes("mi_session") &&
        deletedCredentials.includes("ha_token") &&
        !hasPendingMiVaultDeletion(),
      "Expected OS credential deletions",
    );

    assert.equal(element<HTMLInputElement>("#settings-ha-url").value, "");
    assert.equal(element<HTMLInputElement>("#settings-ha-token").value, "");
    await click("#btn-save-settings");
    assert.equal(app.settings.miSession, null);
    assert.equal(app.miSessionExpired, false);
    assert.equal(localStorage.getItem(miSessionRejectedStorageKey(miSessionFingerprint(session))), null);
    assert.equal(app.expandedDeviceId, null);
    assert.equal(app.waitingDeviceIds.size, 0);
    assert.equal(app.unresolvedRoomDids.size, 0);
    assert.equal(app.settings.haBaseURL, "");
    assert.equal(app.settings.haToken, "");
    assert.equal(app.settings.connectionMode, "demo");
    assert.equal(app.replyBanner?.isError ?? false, false);
  });

  it("describes the actual Xiaomi, HA, and dual-source/diagnostics scope in revoke-all copy across all languages", async () => {
    const app = startDemoApp();
    await click("#btn-settings");
    await click('[data-settings-tab="about"]');
    try {
      for (const [lang, expectedHint, expectedConfirm, forbidden] of [
        [
          "zh-Hans",
          "退出所有米家账号，清除 HA 地址与密钥及双源缓存，回到示例家庭",
          "确认退出并清除本机保存的所有米家账号会话、HA 连接与密钥，以及双源与诊断缓存？此操作不可撤销。",
          /本机集成密钥|本地桥接密钥/,
        ],
        [
          "zh-Hant",
          "登出所有米家帳號，清除 HA 位址與金鑰及雙源快取，回到範例家庭",
          "確認登出並清除本機儲存的所有米家帳號工作階段、HA 連線與金鑰，以及雙源與診斷快取？此操作無法復原。",
          /本機整合金鑰|本機橋接金鑰/,
        ],
        [
          "en",
          "Signs out of all Xiaomi accounts, clears the HA URL, token, and dual-source cache, and returns to the demo home",
          "Sign out and permanently delete all saved Xiaomi sessions, the HA URL and token, and dual-source/diagnostics caches? This cannot be undone.",
          /local-integration|local bridge/i,
        ],
      ] as const) {
        setLanguage(lang);
        app.settings.interfaceLanguage = lang;
        app.render();
        const signOutSection = element('[data-settings-anchor="signOut"]');
        const hintText = signOutSection.querySelector(".cc-field-hint")?.textContent?.trim() ?? "";
        const confirmText = element("#settings-revoke-all-confirm span").textContent?.trim() ?? "";
        assert.equal(hintText, expectedHint);
        assert.equal(confirmText, expectedConfirm);
        assert.doesNotMatch(`${hintText}\n${confirmText}`, forbidden);
      }
    } finally {
      setLanguage("zh-Hans");
    }
  });

  it("surfaces error banner and keeps pending vault deletion guard when OS credential vault refuses deletion", async () => {
    let failDelete = true;
    const retainedVaultSession = serializeMiSession({
      userId: "99887766",
      cUserId: "",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok_retained_revoke",
      passToken: "",
      region: "cn",
    });
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (cmd: string, args: Record<string, unknown> = {}) => {
          if (cmd === "secure_store_get" && args["name"] === "mi_session") {
            return failDelete ? retainedVaultSession : null;
          }
          if (cmd === "secure_store_delete" && args["name"] === "ha_token") {
            if (failDelete) throw new Error("Vault busy");
          }
          return null;
        },
      },
      configurable: true,
    });
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({ connectionMode: "xiaomiCloud", hasCompletedOnboarding: true }),
    );

    const app = new MenuMijiaWindowsApp(element("#app"));
    await setImmediate();
    await setImmediate();
    assert.ok(app.settings.miSession);
    app.settings.haToken = "ha-tok-fail";

    await click("#btn-settings");
    await click('[data-settings-tab="about"]');
    await click("#btn-revoke-all-credentials");
    await click("#btn-confirm-revoke-all");
    await waitFor(() => app.replyBanner?.isError === true, "Expected vault deletion error banner");

    assert.equal(app.settings.miSession, null);
    assert.equal(app.settings.haToken, "");
    assert.equal(hasPendingMiVaultDeletion(), true);
    assert.match(app.replyBanner?.text ?? "", /Vault busy/);

    document.body.innerHTML = '<div id="app"></div>';
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({ connectionMode: "xiaomiCloud", hasCompletedOnboarding: true }),
    );
    const restarted = new MenuMijiaWindowsApp(element("#app"));
    await setImmediate();
    await setImmediate();
    assert.equal(restarted.settings.miSession, null);

    failDelete = false;
    await click("#btn-settings");
    await click('[data-settings-tab="about"]');
    await click("#btn-revoke-all-credentials");
    await click("#btn-confirm-revoke-all");
    await waitFor(() => !hasPendingMiVaultDeletion(), "Expected pending vault deletion to clear");
    assert.equal(restarted.replyBanner?.isError ?? false, false);
  });

  it("reads back real launch-at-login state from Tauri on Settings open and falls back silently on error", async () => {
    let backendMode: "true" | "reject" = "true";
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (cmd: string) => {
          if (cmd === "get_launch_at_login") {
            if (backendMode === "reject") throw new Error("Command get_launch_at_login not found");
            return true;
          }
          return undefined;
        },
      },
      configurable: true,
    });

    const app = startDemoApp({ launchAtLogin: false });
    await click("#btn-settings");
    await waitFor(() => field("#settings-launch-at-login").checked === true, "System launchAtLogin readback");
    assert.equal(app.settings.launchAtLogin, true);

    await click("#btn-close-settings");
    backendMode = "reject";
    await click("#btn-settings");
    await setImmediate();
    assert.equal(app.settings.launchAtLogin, true);
    assert.equal(app.replyBanner, null, "Unimplemented backend query must not raise an error banner");
  });
});

describe("Wave 2 · Settings All Off Checklist Safety", () => {
  it("omits cover devices from the Settings 'all off' checklist even with legacy true overrides", async () => {
    const app = startDemoApp({
      allOffOverrides: {
        "cover.garage_door": true,
        "cover.curtain": true,
        "plug.router": true,
      },
    });
    const livingLight = () =>
      makeLightDevice({ id: "light.living", name: "客厅灯", roomId: "living", roomName: "客厅", entityId: "light.living" });
    const routerPlug = () =>
      makePlugDevice({
        id: "plug.router",
        name: "路由器插座",
        roomId: "living",
        roomName: "客厅",
        model: "cuco.plug.v3",
        switchEntityId: "switch.router",
        isOn: true,
        powerWatts: 12,
      });
    const garageDoor = makeCoverDevice({
      id: "cover.garage_door",
      name: "车库门",
      roomId: "garage",
      roomName: "车库",
      model: "fixture.garage",
      entityId: "cover.garage_door",
      subtype: "garage-door",
      positionPercent: 100,
      batteryPercent: null,
    });
    const curtain = makeCoverDevice({
      id: "cover.curtain",
      name: "客厅窗帘",
      roomId: "living",
      roomName: "客厅",
      model: "fixture.curtain",
      entityId: "cover.curtain",
      positionPercent: 60,
      batteryPercent: null,
    });
    app.devices = [garageDoor, curtain, livingLight(), routerPlug()];
    app.render();

    await click("#btn-settings");
    await click('[data-settings-tab="safety"]');

    assertMissing(document.querySelector('[data-alloff-device="cover.garage_door"]'));
    assertMissing(document.querySelector('[data-alloff-device="cover.curtain"]'));
    assert.ok(document.querySelector('[data-alloff-device="light.living"]'));
    assert.ok(document.querySelector('[data-alloff-device="plug.router"]'));
    assert.equal(app.settings.allOffOverrides["cover.garage_door"], true, "legacy override is preserved on disk");
  });

  it("omits HA and MIoT camera devices from the Settings 'all off' checklist even with legacy true overrides", async () => {
    const app = startDemoApp({
      allOffOverrides: {
        "camera.living": true,
        "mi_cam_entry": true,
        "plug.router": true,
      },
    });
    const haCamera = makeCameraDevice({
      id: "camera.living",
      name: "客厅摄像头",
      roomId: "living",
      roomName: "客厅",
      model: "chuangmi.camera.81ac1",
      entityId: "switch.camera_living_power",
      streamEntityId: "camera.living",
      snapshotPath: "/api/camera_proxy/camera.living",
      supportsLiveView: true,
    });
    const miCamera = makeCameraDevice({
      id: "mi_cam_entry",
      name: "玄关摄像头",
      roomId: "living",
      roomName: "客厅",
      model: "chuangmi.camera.069a01",
      entityId: "miot:mi_cam_entry:2",
      streamEntityId: null,
      snapshotPath: undefined,
      supportsLiveView: false,
    });
    const light = makeLightDevice({
      id: "light.living",
      name: "客厅灯",
      roomId: "living",
      roomName: "客厅",
      entityId: "light.living",
    });
    const plug = makePlugDevice({
      id: "plug.router",
      name: "路由器插座",
      roomId: "living",
      roomName: "客厅",
      model: "cuco.plug.v3",
      switchEntityId: "switch.router",
      isOn: true,
      powerWatts: 12,
    });
    app.devices = [haCamera, miCamera, light, plug];
    app.render();

    await click("#btn-settings");
    await click('[data-settings-tab="safety"]');

    assertMissing(document.querySelector('[data-alloff-device="camera.living"]'));
    assertMissing(document.querySelector('[data-alloff-device="mi_cam_entry"]'));
    assert.ok(document.querySelector('[data-alloff-device="light.living"]'));
    assert.ok(document.querySelector('[data-alloff-device="plug.router"]'));
    assert.equal(app.settings.allOffOverrides["camera.living"], true, "legacy HA camera override is preserved on disk");
    assert.equal(app.settings.allOffOverrides["mi_cam_entry"], true, "legacy MIoT camera override is preserved on disk");
  });

  it("omits TV, speaker, generic, sensor, fridge, and read-only devices from the Settings 'all off' checklist (MBH-05)", async () => {
    const app = startDemoApp({
      allOffOverrides: {
        "tv.living": true,
        "speaker.living": true,
        "generic.tank": true,
        "plug.router": true,
      },
    });
    const tv = makeTvDevice({
      id: "tv.living",
      name: "客厅电视",
      roomId: "living",
      roomName: "客厅",
      mediaEntityId: "miot:tv_living:2",
      state: "playing",
      volumePercent: 30,
      volumeWritable: true,
      powerWritable: true,
    });
    const speaker = makeSpeakerDevice({
      id: "speaker.living",
      name: "小爱音箱",
      roomId: "living",
      roomName: "客厅",
      model: "xiaomi.wifispeaker.lx06",
      mediaEntityId: "miot:spk:2",
      state: "playing",
      volumePercent: 40,
    });
    const generic = makeGenericDevice({
      id: "generic.tank",
      name: "鱼缸",
      roomId: "living",
      roomName: "客厅",
      model: "hfjh.fishbowl.v2",
      deviceType: "fish-tank",
      typeTitle: "鱼缸",
      isOn: true,
      powerControl: makeFacetControl({
        id: "2.1",
        serviceName: "fish-tank",
        name: "on",
        title: null,
        kind: "toggle",
        value: true,
        target: { kind: "property", entityId: "miot:tank:2", piid: 1 },
      }),
      readouts: ["开"],
      isReadOnly: false,
      symbolName: "power",
    });
    const sensor = makeSensorDevice({
      id: "sensor.temp",
      name: "温湿度计",
      roomId: "living",
      roomName: "客厅",
      temperature: 24,
      humidity: 50,
      battery: 90,
    });
    const fridge = makeDevice(
      "fridge.kitchen",
      {
        kind: "fridge",
        modeEntityId: "miot:fridge:2",
        currentMode: "Smart",
        availableModes: ["Smart"],
        fridgeCurrentTemp: 4,
        fridgeTargetTemp: 4,
        fridgeTargetEntityId: "miot:fridge:3",
        freezerCurrentTemp: -18,
        freezerTargetTemp: -18,
        freezerTargetEntityId: "miot:fridge:4",
      },
      { name: "冰箱", roomId: "living", roomName: "客厅", model: "viomi.fridge.u2" },
    );
    const readOnlyLight = makeLightDevice({
      id: "light.readonly",
      name: "只读灯",
      roomId: "living",
      roomName: "客厅",
      model: "yeelink.light.ro",
      entityId: "miot:ro:2",
      brightnessPercent: 50,
      colorTempKelvin: null,
      powerWritable: false,
    });
    const light = makeLightDevice({
      id: "light.living",
      name: "客厅灯",
      roomId: "living",
      roomName: "客厅",
      entityId: "light.living",
    });
    const plug = makePlugDevice({
      id: "plug.router",
      name: "路由器插座",
      roomId: "living",
      roomName: "客厅",
      model: "cuco.plug.v3",
      switchEntityId: "switch.router",
      isOn: true,
      powerWatts: 12,
    });
    app.devices = [tv, speaker, generic, sensor, fridge, readOnlyLight, light, plug];
    app.render();

    await click("#btn-settings");
    await click('[data-settings-tab="safety"]');

    assertMissing(document.querySelector('[data-alloff-device="tv.living"]'));
    assertMissing(document.querySelector('[data-alloff-device="speaker.living"]'));
    assertMissing(document.querySelector('[data-alloff-device="generic.tank"]'));
    assertMissing(document.querySelector('[data-alloff-device="sensor.temp"]'));
    assertMissing(document.querySelector('[data-alloff-device="fridge.kitchen"]'));
    assertMissing(document.querySelector('[data-alloff-device="light.readonly"]'));
    assert.ok(document.querySelector('[data-alloff-device="light.living"]'));
    assert.ok(document.querySelector('[data-alloff-device="plug.router"]'));
    assert.equal(app.settings.allOffOverrides["tv.living"], true, "legacy TV override stays untouched");
    assert.equal(app.settings.allOffOverrides["generic.tank"], true, "legacy generic override stays untouched");
  });
});
