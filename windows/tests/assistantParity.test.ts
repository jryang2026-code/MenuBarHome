import "./dom.js";
import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import type { Window } from "happy-dom";
import {
  IntentReply,
  IntentValidator,
  LocalIntentParser,
} from "../src/core/assistant.js";
import type { SmartDevice } from "../src/core/models.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { closeTestWindow, mountTestWindow } from "./uiHarness.js";

function makeLight(overrides: Partial<SmartDevice> & { isOn?: boolean } = {}): SmartDevice {
  const { isOn = false, kind, ...rest } = overrides;
  return {
    id: "dev_light",
    name: "书房吸顶灯",
    roomId: "study",
    roomName: "书房",
    model: "yeelink.light.ceiling20",
    isOnline: true,
    kind: kind ?? {
      kind: "light",
      entityId: `light.${rest.id ?? "dev_light"}`,
      isOn,
      brightnessPercent: 80,
      colorTempKelvin: 4000,
      minKelvin: 2700,
      maxKelvin: 6500,
      currentEffect: null,
      availableEffects: ["Day", "Night"],
    },
    ...rest,
  };
}

describe("Assistant cross-platform parity & hardening (F18, F19, F20, F30h, F39, F40, F41)", () => {
  it("F18: LocalIntentParser separates same-named rooms from distinct roomIds", () => {
    const cn1 = makeLight({ id: "cn_l1", name: "吸顶灯", roomId: "account-cn/ke_ting", roomName: "客厅", isOn: true });
    const de1 = makeLight({ id: "de_l1", name: "吸顶灯", roomId: "account-de/ke_ting", roomName: "客厅", isOn: true });

    assert.equal(LocalIntentParser.parse("关客厅的灯", [cn1, de1], []), null);
    const scoped = LocalIntentParser.parse("关客厅的灯", [cn1, de1], [], {
      panelRoom: { id: "account-cn/ke_ting", name: "客厅" },
    });
    assert.deepEqual(scoped?.intents, [{ targetId: "cn_l1", operation: { kind: "power", isOn: false } }]);
  });

  it("F30h, F39 & F40: offline bare-category reply, FanSpeedMatcher parity, and consuming parser safety", () => {
    const offLight = makeLight({ id: "off_1", isOnline: false, isOn: true });
    assert.deepEqual(LocalIntentParser.parse("关灯", [offLight], []), {
      intents: [],
      reply: "灯当前离线",
      source: "local",
      suggestions: [],
    });

    const purifier: SmartDevice = {
      id: "dev_purifier",
      name: "空气净化器",
      roomId: "study",
      roomName: "书房",
      model: "zhimi.airp.rma3",
      isOnline: true,
      kind: {
        kind: "fan",
        entityId: "fan.purifier",
        isOn: true,
        percentage: 50,
        presetMode: "Auto",
        availablePresetModes: ["Auto", "Sleep", "Favorite"],
        isOscillating: null,
      },
    };
    assert.equal(IntentValidator.normalize({ kind: "fanSpeed", speed: "high" }, purifier), null);
    assert.deepEqual(IntentValidator.normalize({ kind: "hvacMode", mode: "auto" }, purifier), {
      kind: "fanSpeed",
      speed: "Auto",
    });

    const fan4: SmartDevice = {
      id: "dev_fan4",
      name: "客厅风扇",
      roomId: "living",
      roomName: "客厅",
      model: "dmaker.fan.p15",
      isOnline: true,
      kind: {
        kind: "fan",
        entityId: "fan.p15",
        isOn: true,
        percentage: null,
        presetMode: "Level1",
        availablePresetModes: ["Auto", "Level1", "Level2", "Level3", "Level4"],
        isOscillating: false,
      },
    };
    assert.deepEqual(IntentValidator.normalize({ kind: "fanSpeed", speed: "medium" }, fan4), {
      kind: "fanSpeed",
      speed: "Level3",
    });

    // IntentValidator.sanitize deduplicates identical normalized intents.
    const deduped = IntentValidator.sanitize(
      [
        { targetId: "dev_fan4", operation: { kind: "fanSpeed", speed: "medium" } },
        { targetId: "dev_fan4", operation: { kind: "fanSpeed", speed: "Level3" } },
      ],
      [fan4],
      [],
    );
    assert.equal(deduped.length, 1);
  });

  it("formats natural Chinese IntentReply clauses with 将 and oscillation phrasing", () => {
    const livingLight = makeLight({ id: "dev_living", name: "客厅灯", roomId: "living", roomName: "客厅" });
    const studyLight = makeLight({ id: "dev_study", name: "书房灯" });
    const ac: SmartDevice = {
      id: "dev_ac",
      name: "客厅空调",
      roomId: "living",
      roomName: "客厅",
      model: "xiaomi.aircondition.mc5",
      isOnline: true,
      kind: { kind: "climate", entityId: "climate.ac", isOn: true, hvacMode: "cool", availableModes: ["cool"], targetTemperature: 26, currentTemperature: 26, minTemp: 16, maxTemp: 30, step: 0.5, fanMode: "auto", availableFanModes: ["auto"], swingMode: null, availableSwingModes: [] },
    };
    const fan: SmartDevice = {
      id: "dev_fan",
      name: "客厅风扇",
      roomId: "living",
      roomName: "客厅",
      model: "dmaker.fan.p5",
      isOnline: true,
      kind: { kind: "fan", entityId: "fan.living", isOn: true, percentage: null, presetMode: "Level1", availablePresetModes: ["Level1", "Level3"], isOscillating: false },
    };
    const all = [livingLight, studyLight, ac, fan];
    assert.equal(IntentReply.describe([{ targetId: ac.id, operation: { kind: "targetTemperature", celsius: 24 } }], all, []), "已将客厅空调设为 24°C");
    assert.equal(IntentReply.describe([{ targetId: livingLight.id, operation: { kind: "power", isOn: true } }, { targetId: studyLight.id, operation: { kind: "brightness", percent: 60 } }], all, []), "已打开客厅灯，将书房灯亮度调至 60%");
    assert.equal(IntentReply.describe([{ targetId: fan.id, operation: { kind: "oscillation", enabled: true } }], all, []), "已打开客厅风扇的摇头");
    assert.equal(IntentReply.describe([{ targetId: fan.id, operation: { kind: "oscillation", enabled: false } }], all, []), "已关闭客厅风扇的摇头");
  });
});

describe("F16 Windows app naturalCommand undo-timer dispatch order", () => {
  let dom: Window;
  beforeEach(() => {
    dom = mountTestWindow({ stubInterval: true });
    localStorage.setItem(
      "menumijia.windows.settings.v2",
      JSON.stringify({
        connectionMode: "demo",
        hasCompletedOnboarding: true,
        autoCheckUpdates: false,
      }),
    );
  });
  afterEach(async () => {
    await closeTestWindow(dom);
  });

  it("answers from the snapshot before write gates or timers", async () => {
    const root = document.querySelector<HTMLElement>("#app");
    assert.ok(root);
    const app = new MenuMijiaWindowsApp(root);
    app.settings.connectionMode = "homeAssistant";
    const light = makeLight({ isOn: true });
    app.devices = [light];
    app.layout.aliases[light.id] = "阅读灯";
    const utterance = "ydd开着吗";
    let executions = 0;
    app.executeIntents = async () => { executions += 1; return true; };

    await app.handleNaturalCommand(utterance);
    assert.match(app.replyBanner?.text ?? "", /^阅读灯：开着/);
    assert.deepEqual(app.pendingSuggestions, []);
    assert.equal(executions, 0);
  });

  it("undoes the last single-device natural command via the unified undo banner", async () => {
    const root = document.querySelector<HTMLElement>("#app");
    assert.ok(root);
    const instance = new MenuMijiaWindowsApp(root);

    await instance.handleNaturalCommand("关闭书房台灯");
    const deskAfterClose = instance.devices.find((d) => d.id === "light.study_desk");
    assert.equal(deskAfterClose?.kind.kind === "light" ? deskAfterClose.kind.isOn : null, false);
    assert.ok(instance.lastUndoAction);

    await instance.performUndo();
    const deskAfterUndo = instance.devices.find((d) => d.id === "light.study_desk");
    assert.equal(deskAfterUndo?.kind.kind === "light" ? deskAfterUndo.kind.isOn : null, true);
  });
});
