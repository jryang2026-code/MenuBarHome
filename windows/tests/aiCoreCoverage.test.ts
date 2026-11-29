import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  IntentValidator, LocalIntentParser, ManualControlPolicy, ModelActionPolicy,
} from "../src/core/assistant.js";
import type { SmartDevice } from "../src/core/models.js";

const fan: SmartDevice = {
  id: "dev_fan", name: "客厅风扇", roomId: "living", roomName: "客厅", model: "dmaker.fan.p5", isOnline: true,
  kind: { kind: "fan", entityId: "fan.living", isOn: true, percentage: 30, presetMode: "Level1", availablePresetModes: ["Level1", "Level2", "Level3"], isOscillating: false, powerWritable: true, speedWritable: true, swingWritable: true },
};
const deskLamp: SmartDevice = {
  id: "dev_lamp", name: "书房台灯", roomId: "study", roomName: "书房", model: "yeelink.light.lamp4", isOnline: true,
  kind: { kind: "light", entityId: "light.study_desk", isOn: false, brightnessPercent: 50, colorTempKelvin: 4000, minKelvin: 2700, maxKelvin: 6500, currentEffect: null, availableEffects: [] },
};
const cover = (id: string, name: string, subtype: "curtain" | "garage-door" | "window-opener" | "clothes-airer", pos = 0): SmartDevice => ({
  id, name, roomId: "living", roomName: "客厅", model: "lumi.curtain.v1", isOnline: true,
  kind: { kind: "cover", entityId: `cover.${id}`, subtype, positionPercent: pos, positionWritable: true, openDescription: "Open", closeDescription: "Close", pauseDescription: "Pause", batteryPercent: null, faultText: null, motion: "stopped" },
});

describe("Local intent core coverage: cover safety gates, pinyin & diagnostics", () => {
  it("enforces cover safety gates and excludes covers from all-device off", () => {
    const curtain = cover("c1", "客厅窗帘", "curtain"), garage = cover("c2", "车库门", "garage-door", 50);
    const opener = cover("c3", "阳台开窗器", "window-opener", 50), airer = cover("c4", "阳台晾衣架", "clothes-airer", 50);
    const all = [fan, deskLamp, curtain, garage, opener, airer];
    assert.deepEqual(
      IntentValidator.commandsForIntent({ targetId: "c1", operation: { kind: "coverPosition", percent: 50 } }, curtain),
      [{ kind: "setNumberValue", entityId: "cover.c1", value: 50 }],
    );

    assert.equal(ModelActionPolicy.needsConfirmation({ targetId: "c1", operation: { kind: "coverPosition", percent: 50 } }, all), false);
    assert.equal(ModelActionPolicy.needsConfirmation({ targetId: "c2", operation: { kind: "coverPosition", percent: 0 } }, all), true);
    assert.equal(ModelActionPolicy.needsConfirmation({ targetId: "c2", operation: { kind: "coverPosition", percent: 50 } }, all), true);
    assert.equal(ModelActionPolicy.needsConfirmation({ targetId: "c3", operation: { kind: "coverPosition", percent: 50 } }, all), true);
    assert.equal(ModelActionPolicy.needsConfirmation({ targetId: "c3", operation: { kind: "coverPosition", percent: 0 } }, all), false);
    assert.equal(ModelActionPolicy.needsConfirmation({ targetId: "c4", operation: { kind: "coverPosition", percent: 50 } }, all), true);
    assert.equal(ModelActionPolicy.needsConfirmation({ targetId: "c4", operation: { kind: "coverPosition", percent: 0 } }, all), false);
    assert.equal(ManualControlPolicy.requiresConfirmation({ targetId: "c2", operation: { kind: "coverPosition", percent: 0 } }, all), true);
    assert.equal(LocalIntentParser.parse("关闭所有设备", all, [])?.intents.some((i) => i.targetId === "c1" || i.targetId === "c2"), false);
  });

  it("matches pinyin/homophones and emits 3-way miss diagnostics", () => {
    const curtain = cover("c1", "客厅窗帘", "curtain");
    const devs = [fan, deskLamp, curtain];
    assert.deepEqual(LocalIntentParser.parse("打开 sftd", devs, [])?.intents, [{ targetId: "dev_lamp", operation: { kind: "power", isOn: true } }]);
    assert.deepEqual(LocalIntentParser.parse("turn on shufangtaideng", devs, [])?.intents, [{ targetId: "dev_lamp", operation: { kind: "power", isOn: true } }]);
    assert.deepEqual(LocalIntentParser.parse("打开书房台等", devs, [])?.intents, [{ targetId: "dev_lamp", operation: { kind: "power", isOn: true } }]);
    assert.deepEqual(LocalIntentParser.parse("把客厅窗连开到50%", devs, [])?.intents, [{ targetId: "c1", operation: { kind: "coverPosition", percent: 50 } }]);
    assert.deepEqual(LocalIntentParser.parseWithDiagnostic("打开厨房灯", devs, []), { kind: "missed", reason: "unknownDevice" });
    assert.deepEqual(LocalIntentParser.parseWithDiagnostic("打开火星投影仪", devs, []), { kind: "missed", reason: "unknownDevice" });
    assert.deepEqual(LocalIntentParser.parseWithDiagnostic("客厅窗帘亮度50%", devs, []), { kind: "missed", reason: "unsupportedAction" });
    assert.deepEqual(LocalIntentParser.parseWithDiagnostic("书房台灯调到26度", devs, []), { kind: "missed", reason: "unsupportedAction" });
    assert.deepEqual(LocalIntentParser.parseWithDiagnostic("我要睡觉了", devs, []), { kind: "missed", reason: "unrecognizedPhrasing" });
  });
});
