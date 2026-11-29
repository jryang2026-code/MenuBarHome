import { closeTestWindow, mountTestWindow } from "./uiHarness.js";
import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";
import {
  LocalIntentParser,
  ManualControlPolicy,
  ModelActionPolicy,
  assistantDeviceCategory,
  catalogStateSummary,
} from "../src/core/assistant.js";
import { spokenChineseNumber } from "../src/core/assistant/chineseIntentTables.js";
import {
  deviceCategory,
  isHumidifierAppliance,
  isValveDevice,
} from "../src/core/assistant/deviceCategory.js";
import { HomeAssistantSynthesizer } from "../src/core/homeAssistant.js";
import type { SmartDevice } from "../src/core/models.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { handlePanelKey } from "../src/ui/panelKeyboard.js";

function makeLight(id: string, name: string, room = "书房", isOn = false): SmartDevice {
  return {
    id,
    name,
    roomId: room,
    roomName: room,
    model: "yeelink.light.lamp4",
    isOnline: true,
    kind: {
      kind: "light",
      entityId: id,
      isOn,
      brightnessPercent: 60,
      colorTempKelvin: 4000,
      minKelvin: 2700,
      maxKelvin: 6500,
      currentEffect: null,
      availableEffects: [],
    },
  };
}

describe("A3c Home Assistant humidifier.* and valve.* category alignment", () => {
  const haHome = HomeAssistantSynthesizer.synthesize({
    areas: [
      { area_id: "bedroom", name: "卧室" },
      { area_id: "kitchen", name: "厨房" },
    ],
    devices: [
      { id: "ha-hum-bed", name: "卧室加湿器", area_id: "bedroom" },
      { id: "ha-valve-water", name: "厨房水阀", area_id: "kitchen" },
      { id: "ha-valve-gas", name: "厨房燃气阀", area_id: "kitchen" },
    ],
    entities: [
      { entity_id: "humidifier.bedroom", device_id: "ha-hum-bed" },
      { entity_id: "valve.kitchen_water", device_id: "ha-valve-water" },
      { entity_id: "valve.kitchen_gas", device_id: "ha-valve-gas" },
    ],
    states: [
      {
        entity_id: "humidifier.bedroom",
        state: "on",
        attributes: {
          humidity: 60,
          current_humidity: 48,
          mode: "auto",
          available_modes: ["auto", "sleep"],
          supported_features: 3,
        },
      },
      {
        entity_id: "valve.kitchen_water",
        state: "open",
        attributes: { device_class: "water", supported_features: 3 },
      },
      {
        entity_id: "valve.kitchen_gas",
        state: "closed",
        attributes: { device_class: "gas", supported_features: 3 },
      },
    ],
  });

  it("classifies HA humidifier.* as airPurifier and valve.* as valve across deviceCategory and IntentCatalog", () => {
    const hum = haHome.devices.find((d) => d.id === "ha-hum-bed")!;
    const waterValve = haHome.devices.find((d) => d.id === "ha-valve-water")!;
    const gasValve = haHome.devices.find((d) => d.id === "ha-valve-gas")!;

    assert.equal(isHumidifierAppliance(hum), true);
    assert.equal(deviceCategory(hum), "airPurifier");
    assert.equal(assistantDeviceCategory(hum), "airPurifier");
    assert.equal(catalogStateSummary(hum), "开 目标湿度60% 当前湿度48% auto");

    assert.equal(isValveDevice(waterValve), true);
    assert.equal(deviceCategory(waterValve), "valve");
    assert.equal(assistantDeviceCategory(waterValve), "valve");
    assert.equal(catalogStateSummary(waterValve), "开");
    assert.equal(catalogStateSummary(gasValve), "关");
  });

  it("resolves bare category commands for HA humidifiers and valves and enforces open-valve hazard confirmation", () => {
    const closeHum = LocalIntentParser.parse("关加湿器", haHome.devices, []);
    assert.deepEqual(closeHum?.intents, [
      { targetId: "ha-hum-bed", operation: { kind: "power", isOn: false } },
    ]);

    const offHumHome: SmartDevice[] = haHome.devices.map((dev) =>
      dev.id === "ha-hum-bed" && dev.kind.kind === "humidifier"
        ? { ...dev, kind: { ...dev.kind, isOn: false } }
        : dev,
    );
    const openHum = LocalIntentParser.parse("打开加湿器", offHumHome, []);
    assert.deepEqual(openHum?.intents, [
      { targetId: "ha-hum-bed", operation: { kind: "power", isOn: true } },
    ]);
    const enOpenHum = LocalIntentParser.parse("turn on humidifier", offHumHome, []);
    assert.deepEqual(enOpenHum?.intents, [
      { targetId: "ha-hum-bed", operation: { kind: "power", isOn: true } },
    ]);
    const closeValve = LocalIntentParser.parse("关水阀", haHome.devices, []);
    assert.deepEqual(closeValve?.intents, [
      { targetId: "ha-valve-water", operation: { kind: "power", isOn: false } },
    ]);
    assert.equal(
      ManualControlPolicy.requiresConfirmation(closeValve!.intents[0]!, haHome.devices),
      false,
      "closing a valve makes the home safer and runs directly",
    );
    const openValve = LocalIntentParser.parse("打开阀门", haHome.devices, []);
    assert.deepEqual(openValve?.intents, [
      { targetId: "ha-valve-gas", operation: { kind: "power", isOn: true } },
    ]);
    assert.equal(
      ManualControlPolicy.requiresConfirmation(openValve!.intents[0]!, haHome.devices),
      true,
      "opening a valve must require confirmation",
    );
    assert.equal(
      ModelActionPolicy.needsConfirmation(openValve!.intents[0]!, haHome.devices),
      true,
    );
  });

  it("excludes normally-open valves from all_devices and generic room/home shutoff while keeping explicit valve commands", () => {
    const kitchenLight: SmartDevice = {
      ...makeLight("kitchen-light", "厨房吸顶灯", "厨房", true),
      roomId: "kitchen",
    };
    const mixedDevices: SmartDevice[] = [...haHome.devices, kitchenLight];
    const closeKitchen = LocalIntentParser.parse("关闭厨房", mixedDevices, []);
    assert.deepEqual(closeKitchen?.intents, [
      { targetId: "kitchen-light", operation: { kind: "power", isOn: false } },
    ]);

    const closeAll = LocalIntentParser.parse("把所有设备关掉", mixedDevices, []);
    assert.deepEqual(closeAll?.intents, [
      { targetId: "ha-hum-bed", operation: { kind: "power", isOn: false } },
      { targetId: "kitchen-light", operation: { kind: "power", isOn: false } },
    ]);
    assert.deepEqual(LocalIntentParser.parse("全屋关掉", mixedDevices, [])?.intents, [
      { targetId: "ha-hum-bed", operation: { kind: "power", isOn: false } },
      { targetId: "kitchen-light", operation: { kind: "power", isOn: false } },
    ]);
    const enMixedDevices: SmartDevice[] = mixedDevices.map((dev) =>
      dev.roomName === "厨房" ? { ...dev, roomName: "Kitchen" } : dev,
    );
    const enCloseKitchen = LocalIntentParser.parse("turn off kitchen", enMixedDevices, []);
    assert.deepEqual(enCloseKitchen?.intents, [
      { targetId: "kitchen-light", operation: { kind: "power", isOn: false } },
    ]);
    const enCloseAll = LocalIntentParser.parse("turn off everything", enMixedDevices, []);
    assert.deepEqual(enCloseAll?.intents, [
      { targetId: "ha-hum-bed", operation: { kind: "power", isOn: false } },
      { targetId: "kitchen-light", operation: { kind: "power", isOn: false } },
    ]);
    assert.deepEqual(LocalIntentParser.parse("关水阀", mixedDevices, [])?.intents, [
      { targetId: "ha-valve-water", operation: { kind: "power", isOn: false } },
    ]);
    assert.deepEqual(LocalIntentParser.parse("关闭厨房水阀", mixedDevices, [])?.intents, [
      { targetId: "ha-valve-water", operation: { kind: "power", isOn: false } },
    ]);
    assert.deepEqual(LocalIntentParser.parse("close water valve", mixedDevices, [])?.intents, [
      { targetId: "ha-valve-water", operation: { kind: "power", isOn: false } },
    ]);
  });
});

describe("A10 Chinese numerals and Traditional Chinese local intents", () => {
  it("parses general 1..99 Chinese numerals and Traditional Chinese device commands", () => {
    assert.equal(spokenChineseNumber("十"), 10);
    assert.equal(spokenChineseNumber("十五"), 15);
    assert.equal(spokenChineseNumber("二十"), 20);
    assert.equal(spokenChineseNumber("二十五"), 25);
    assert.equal(spokenChineseNumber("四十五"), 45);
    assert.equal(spokenChineseNumber("九十九"), 99);
    assert.equal(spokenChineseNumber("零五"), 5);

    const tradDevices: SmartDevice[] = [
      makeLight("living-light", "客厅主灯", "客厅", true),
      makeLight("study-lamp", "书房台灯", "书房", false),
    ];
    assert.deepEqual(LocalIntentParser.parse("關閉客廳燈", tradDevices, [])?.intents, [
      { targetId: "living-light", operation: { kind: "power", isOn: false } },
    ]);
    assert.deepEqual(LocalIntentParser.parse("打開書房檯燈", tradDevices, [])?.intents, [
      { targetId: "study-lamp", operation: { kind: "power", isOn: true } },
    ]);
  });
});

describe("A13 Panel keyboard navigation (Tab/Shift+Tab, Ctrl+,, Escape hide_panel)", () => {
  let dom: Window;
  let app: MenuMijiaWindowsApp;
  let tauriCalls: string[];
  let tauriPayloads: Array<{ cmd: string; args?: Record<string, unknown> }>;

  beforeEach(() => {
    dom = mountTestWindow({ stubInterval: true });
    tauriCalls = [];
    tauriPayloads = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (cmd: string, args?: Record<string, unknown>) => {
          tauriCalls.push(cmd);
          tauriPayloads.push({ cmd, args });
          return undefined;
        },
      },
      configurable: true,
    });
    localStorage.setItem(
      "menumijia.windows.settings.v2",
      JSON.stringify({
        connectionMode: "demo",
        hasCompletedOnboarding: true,
        autoCheckUpdates: false,
      }),
    );
    app = new MenuMijiaWindowsApp(document.querySelector<HTMLElement>("#app")!);
  });

  afterEach(async () => {
    await closeTestWindow(dom);
  });

  function dispatchKey(key: string, init: KeyboardEventInit = {}): KeyboardEvent {
    const event = new window.KeyboardEvent("keydown", {
      key,
      bubbles: true,
      cancelable: true,
      ...init,
    });
    (document.activeElement ?? window).dispatchEvent(event);
    return event;
  }

  it("cycles .cc-room-pill[data-room] forward/backward on Tab/Shift+Tab without hitting [data-kind] pills and ignores Tab inside #command-input", () => {
    const roomPillsBefore = [...document.querySelectorAll<HTMLButtonElement>(".cc-room-pill[data-room]")];
    const kindPillsBefore = [...document.querySelectorAll<HTMLButtonElement>(".cc-room-pill[data-kind]")];
    assert.ok(roomPillsBefore.length >= 3, "demo mode renders multiple [data-room] filter pills");
    assert.ok(kindPillsBefore.length > 0, "'全部' view also renders [data-kind] pills sharing .cc-room-pill");
    assert.ok(roomPillsBefore[0]?.classList.contains("is-active"));

    const assertActiveIsRoomPill = (expectedIndex: number): void => {
      const roomPills = [...document.querySelectorAll<HTMLButtonElement>(".cc-room-pill[data-room]")];
      const activePills = [...document.querySelectorAll<HTMLButtonElement>(".cc-room-pill.is-active")];
      assert.equal(activePills.length, 1);
      const active = activePills[0]!;
      assert.equal(active.hasAttribute("data-room"), true, "activated pill must carry data-room");
      assert.equal(active.hasAttribute("data-kind"), false, "activated pill must never be a data-kind pill");
      const resolvedIdx = expectedIndex < 0 ? roomPills.length + expectedIndex : expectedIndex;
      assert.equal(active, roomPills[resolvedIdx]);
    };
    const tab1 = dispatchKey("Tab");
    assert.equal(tab1.defaultPrevented, true);
    assertActiveIsRoomPill(1);
    dispatchKey("Tab", { shiftKey: true });
    assertActiveIsRoomPill(0);
    assert.ok(document.querySelectorAll(".cc-room-pill[data-kind]").length > 0);

    dispatchKey("Tab", { shiftKey: true });
    assertActiveIsRoomPill(-1);
    assert.equal(app.listCut.kind, "room");
    dispatchKey("Tab");
    assertActiveIsRoomPill(0);
    dispatchKey("/");
    const inputEl = document.querySelector<HTMLInputElement>("#command-input")!;
    assert.equal(document.activeElement, inputEl);
    const tabInInput = dispatchKey("Tab");
    assert.equal(tabInInput.defaultPrevented, false);
    assertActiveIsRoomPill(0);
    inputEl.blur();
    dispatchKey("2");
    assertActiveIsRoomPill(1);
  });

  it("opens Preferences on Ctrl+, or Meta+, and invokes hide_panel on terminal Escape", async () => {
    dispatchKey("/");
    const inputEl = document.querySelector<HTMLInputElement>("#command-input")!;
    inputEl.value = "书房";
    inputEl.dispatchEvent(new window.Event("input", { bubbles: true }));
    dispatchKey("Escape");
    assert.equal(app.panelSearch.query, "");
    assert.ok(!tauriCalls.includes("hide_panel"));
    app.expandedDeviceId = app.devices[0]!.id;
    app.panelSearch.selectedDeviceId = app.devices[0]!.id;
    app.render();
    dispatchKey("Escape");
    assert.equal(app.expandedDeviceId, null);
    assert.ok(!tauriCalls.includes("hide_panel"));
    dispatchKey("Escape");
    assert.equal(app.panelSearch.selectedDeviceId, null);
    assert.ok(!tauriCalls.includes("hide_panel"));
    const escEvent = new window.KeyboardEvent("keydown", { key: "Escape", cancelable: true });
    assert.equal(handlePanelKey(app, escEvent), true);
    await setImmediate();
    assert.ok(tauriCalls.includes("hide_panel"));
    assert.deepEqual(
      tauriPayloads.find((entry) => entry.cmd === "hide_panel"),
      { cmd: "hide_panel", args: { returnFocus: true } },
    );
    assert.equal(app.activeSheet, "none");
    const ctrlComma = dispatchKey(",", { ctrlKey: true });
    assert.equal(ctrlComma.defaultPrevented, true);
    assert.equal(app.activeSheet, "settings");
    app.activeSheet = "none";
    app.render();
    const metaComma = dispatchKey(",", { metaKey: true });
    assert.equal(metaComma.defaultPrevented, true);
    assert.equal(app.activeSheet, "settings");
  });
});
