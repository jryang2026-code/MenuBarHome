import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { buildDiffPreview, requiresDiffPreview } from "../src/core/assistantDiffPreview.js";
import type { DeviceCommand, DeviceIntent, SmartDevice } from "../src/core/models.js";
import { cancelPendingDiffPreview, confirmPendingDiffPreview } from "../src/ui/diffPreviewView.js";

function light(id: string, name: string, isOn: boolean, brightness: number, hueDegrees?: number, roomId = "living"): SmartDevice {
  return {
    id,
    name,
    roomId,
    roomName: roomId === "living" ? "客厅" : "书房",
    model: "yeelink.light.ceiling",
    isOnline: true,
    kind: {
      kind: "light",
      entityId: `light.${id}`,
      isOn,
      brightnessPercent: brightness,
      colorTempKelvin: 4000,
      hueDegrees: hueDegrees ?? null,
      minKelvin: 2700,
      maxKelvin: 6500,
      currentEffect: null,
      availableEffects: [],
    },
  };
}

function plug(id: string, name: string, isOn: boolean, roomId = "living"): SmartDevice {
  return {
    id,
    name,
    roomId,
    roomName: roomId === "living" ? "客厅" : "书房",
    model: "chuangmi.plug.m3",
    isOnline: true,
    kind: {
      kind: "plug",
      switchEntityId: `switch.${id}`,
      isOn,
      powerWatts: null,
      childLockEntityId: null,
      isChildLocked: false,
    },
  };
}

describe("Inline diff preview thresholds", () => {
  it("gates diff preview at >= 2 devices or high-risk, runs single low-risk directly, and sends nothing on cancel", async () => {
    const l1 = light("l1", "客厅主灯", true, 80);
    const l2 = light("l2", "客厅射灯", true, 60);
    const p1 = plug("p1", "书房插座", false, "study");
    const devices = [l1, l2, p1];

    const singleLowRisk: DeviceIntent[] = [{ targetId: "l1", operation: { kind: "power", isOn: false } }];
    const multiDevice: DeviceIntent[] = [
      { targetId: "l1", operation: { kind: "power", isOn: false } },
      { targetId: "l2", operation: { kind: "power", isOn: false } },
    ];
    const singleHighRisk: DeviceIntent[] = [{ targetId: "p1", operation: { kind: "power", isOn: true } }];

    assert.equal(requiresDiffPreview(singleLowRisk, devices), false);
    assert.equal(requiresDiffPreview(multiDevice, devices), true);
    assert.equal(requiresDiffPreview(singleHighRisk, devices), true);

    const preview = buildDiffPreview({
      intents: multiDevice,
      devices,
      scenes: [],
      replyText: "已关闭客厅灯",
      sourceLabel: "本地",
      utterance: "关客厅灯",
      recordHabits: true,
      learnAfterRun: false,
      sourceRevision: 1,
      homeRevision: 1,
    });
    assert.equal(preview.items.length, 2);
    assert.equal(preview.hasHighRiskDevice, false);

    const sent: DeviceCommand[] = [];
    const fakeHost = {
      sourceRevision: 1,
      homeRevision: 1,
      devices,
      scenes: [],
      settings: { connectionMode: "demo", blockControlWhileLocked: false, interfaceLanguage: "zh-Hans" },
      layout: { aliases: {} },
      pendingDiffPreview: preview,
      replyBanner: null,
      render: () => {},
      executeIntents: async (intents: readonly DeviceIntent[]) => {
        for (const i of intents) sent.push({ kind: "setLightPower", entityId: i.targetId, isOn: false });
        return true;
      },
      applyCommand: async (cmd: DeviceCommand) => { sent.push(cmd); return true; },
    } as unknown as Parameters<typeof cancelPendingDiffPreview>[0];

    cancelPendingDiffPreview(fakeHost);
    assert.equal(fakeHost.pendingDiffPreview, null);
    assert.equal(sent.length, 0);

    fakeHost.pendingDiffPreview = preview;
    const confirmed = await confirmPendingDiffPreview(fakeHost);
    assert.equal(confirmed, true);
    assert.equal(sent.length, 2);
  });
});
