import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { closeTestWindow, element, installCssEscape, mountTestWindow } from "./uiHarness.js";
import { assertMissing } from "./dom.js";
import {
  UserHabitMemory,
  forgetHabitItem,
  listReadableHabits,
  type HabitEntry,
  type HabitSequenceEntry,
} from "../src/core/assistant.js";
import { setLanguage } from "../src/core/i18n.js";
import type { HomeScene, SmartDevice } from "../src/core/models.js";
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

function field(selector: string): HTMLInputElement {
  return element<HTMLInputElement>(selector);
}

async function click(selector: string): Promise<void> {
  element(selector).click();
  await setImmediate();
}

function type(selector: string, value: string): void {
  const input = field(selector);
  input.value = value;
  input.dispatchEvent(new window.Event("input", { bubbles: true }));
}

function toggle(selector: string, checked: boolean): void {
  const input = field(selector);
  input.checked = checked;
  input.dispatchEvent(new window.Event("change", { bubbles: true }));
}

async function waitFor(ready: () => boolean, message: string): Promise<void> {
  const deadline = performance.now() + 2000;
  while (!ready()) {
    if (performance.now() >= deadline) assert.fail(message);
    await setImmediate();
  }
}

function startDemoApp(extraSettings: Record<string, unknown> = {}): MenuMijiaWindowsApp {
  localStorage.setItem(
    STORAGE_KEY,
    JSON.stringify({
      connectionMode: "demo",
      hasCompletedOnboarding: true,
      ...extraSettings,
    }),
  );
  return new MenuMijiaWindowsApp(element("#app"));
}

beforeEach(() => {
  dom = mountTestWindow();
  installCssEscape();
  setLanguage("zh-Hans");
  localStorage.setItem(
    "menumijia.windows.update.v1",
    JSON.stringify({ lastCheckedAtMs: Date.now(), release: null }),
  );
});

afterEach(async () => {
  setLanguage("zh-Hans");
  await closeTestWindow(dom);
});

describe("Wave 2 · A16 Multi-Step Onboarding Guide", () => {
  it("supports Xiaomi QR / Home Assistant / Demo switching, launch-at-login, and reopen from Settings", async () => {
    const invoked: Array<{ cmd: string; args?: Record<string, unknown> }> = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (cmd: string, args?: Record<string, unknown>) => {
          invoked.push({ cmd, args });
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
      {
        id: "light.old_home",
        name: "旧家台灯",
        roomId: "study",
        roomName: "书房",
        model: "ha.light",
        isOnline: true,
        kind: {
          kind: "light",
          entityId: "light.old_home",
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

describe("Wave 2 · Habit Memory Per-Item Viewing & Single-Item Deletion", () => {
  const sampleDevices: readonly SmartDevice[] = [
    {
      id: "light.study_desk",
      name: "书房台灯",
      roomId: "study",
      roomName: "书房",
      model: "yeelink.light.lamp4",
      isOnline: true,
      kind: {
        kind: "light",
        entityId: "light.study_desk",
        isOn: false,
        brightnessPercent: 80,
        colorTempKelvin: 4000,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      },
    },
    {
      id: "climate.bedroom",
      name: "主卧空调",
      roomId: "bedroom",
      roomName: "主卧",
      model: "xiaomi.aircondition.mc5",
      isOnline: true,
      kind: {
        kind: "climate",
        entityId: "climate.bedroom",
        isOn: false,
        currentTemperature: 27,
        targetTemperature: 25,
        minTemp: 16,
        maxTemp: 30,
        step: 1,
        hvacMode: "cool",
        availableModes: ["off", "cool", "heat"],
        fanMode: null,
        availableFanModes: [],
      },
    },
  ];
  const sampleScenes: readonly HomeScene[] = [];

  it("formats readable habits across zh-Hans, zh-Hant, and en and forgets individual entries/phrases/sequences", () => {
    const entries: HabitEntry[] = [
      {
        bucket: "夜晚",
        dayType: "weekday",
        targetId: "light.study_desk",
        operationKey: "power:on",
        count: 5,
      },
      {
        bucket: "午间",
        targetId: "climate.bedroom",
        operationKey: "temp:26",
        count: 2,
      },
    ];
    const sequences: HabitSequenceEntry[] = [
      {
        afterKey: "light.study_desk|power:on",
        targetId: "climate.bedroom",
        operationKey: "power:on",
        count: 3,
      },
    ];
    const phrases = [{ phrase: "准备看书", summary: "打开书房台灯", count: 4 }];

    const zhHansItems = listReadableHabits({
      entries,
      sequences,
      phrases,
      devices: sampleDevices,
      scenes: sampleScenes,
      lang: "zh-Hans",
    });
    assert.equal(zhHansItems.length, 4);
    assert.match(zhHansItems[0]!.text, /夜晚常做（工作日）：.*书房台灯.*5 次/);
    assert.match(zhHansItems[2]!.text, /口头禅「准备看书」/);
    assert.match(zhHansItems[3]!.text, /之后常做：.*主卧空调.*3 次/);

    const zhHantItems = listReadableHabits({
      entries,
      sequences,
      phrases,
      devices: sampleDevices,
      scenes: sampleScenes,
      lang: "zh-Hant",
    });
    assert.match(zhHantItems[1]!.text, /午間常做/);
    assert.match(zhHantItems[2]!.text, /口頭禪/);

    const enItems = listReadableHabits({
      entries,
      sequences,
      phrases,
      devices: sampleDevices,
      scenes: sampleScenes,
      lang: "en",
    });
    assert.match(enItems[0]!.text, /Evening \(Weekdays\): .*5x/);
    assert.match(enItems[3]!.text, /After ".*": .*3x/);

    const memory = new UserHabitMemory(entries, sequences);
    assert.equal(memory.readableItems(sampleDevices, sampleScenes).length, 3);
    assert.equal(memory.forget("e|夜晚|weekday|light.study_desk|power:on"), true);
    assert.equal(memory.entries.length, 1);
    assert.equal(memory.sequences.length, 1);

    const afterSeqForget = forgetHabitItem(
      { entries: memory.entries, sequences: memory.sequences, phrases },
      "s|light.study_desk|power:on|climate.bedroom|power:on",
    );
    assert.equal(afterSeqForget.removed, true);
    assert.equal(afterSeqForget.sequences.length, 0);
    assert.equal(afterSeqForget.entries.length, 1);

    const afterLegacyForget = forgetHabitItem(
      afterSeqForget,
      "e|午间|climate.bedroom|temp:26",
    );
    assert.equal(afterLegacyForget.removed, true);
    assert.equal(afterLegacyForget.entries.length, 0);
  });

  it("omits cover devices from the Settings 'all off' checklist even with legacy true overrides", async () => {
    const app = startDemoApp({
      allOffOverrides: {
        "cover.garage_door": true,
        "cover.curtain": true,
        "plug.router": true,
      },
    });
    const garageDoor: SmartDevice = {
      id: "cover.garage_door",
      name: "车库门",
      roomId: "garage",
      roomName: "车库",
      model: "fixture.garage",
      isOnline: true,
      kind: {
        kind: "cover",
        entityId: "cover.garage_door",
        subtype: "garage-door",
        positionPercent: 100,
        positionWritable: true,
        openDescription: "Open",
        closeDescription: "Close",
        pauseDescription: "Pause",
        batteryPercent: null,
        faultText: null,
        motion: "stopped",
      },
    };
    const curtain: SmartDevice = {
      id: "cover.curtain",
      name: "客厅窗帘",
      roomId: "living",
      roomName: "客厅",
      model: "fixture.curtain",
      isOnline: true,
      kind: {
        kind: "cover",
        entityId: "cover.curtain",
        subtype: "curtain",
        positionPercent: 60,
        positionWritable: true,
        openDescription: "Open",
        closeDescription: "Close",
        pauseDescription: "Pause",
        batteryPercent: null,
        faultText: null,
        motion: "stopped",
      },
    };
    const light: SmartDevice = {
      id: "light.living",
      name: "客厅灯",
      roomId: "living",
      roomName: "客厅",
      model: "yeelink.light.lamp4",
      isOnline: true,
      kind: {
        kind: "light",
        entityId: "light.living",
        isOn: true,
        brightnessPercent: 80,
        colorTempKelvin: 4000,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      },
    };
    const plug: SmartDevice = {
      id: "plug.router",
      name: "路由器插座",
      roomId: "living",
      roomName: "客厅",
      model: "cuco.plug.v3",
      isOnline: true,
      kind: {
        kind: "plug",
        switchEntityId: "switch.router",
        isOn: true,
        powerWatts: 12,
        childLockEntityId: null,
        isChildLocked: false,
      },
    };
    app.devices = [garageDoor, curtain, light, plug];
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
    const haCamera: SmartDevice = {
      id: "camera.living",
      name: "客厅摄像头",
      roomId: "living",
      roomName: "客厅",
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
    };
    const miCamera: SmartDevice = {
      id: "mi_cam_entry",
      name: "玄关摄像头",
      roomId: "living",
      roomName: "客厅",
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
    };
    const light: SmartDevice = {
      id: "light.living",
      name: "客厅灯",
      roomId: "living",
      roomName: "客厅",
      model: "yeelink.light.lamp4",
      isOnline: true,
      kind: {
        kind: "light",
        entityId: "light.living",
        isOn: true,
        brightnessPercent: 80,
        colorTempKelvin: 4000,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      },
    };
    const plug: SmartDevice = {
      id: "plug.router",
      name: "路由器插座",
      roomId: "living",
      roomName: "客厅",
      model: "cuco.plug.v3",
      isOnline: true,
      kind: {
        kind: "plug",
        switchEntityId: "switch.router",
        isOn: true,
        powerWatts: 12,
        childLockEntityId: null,
        isChildLocked: false,
      },
    };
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
});
