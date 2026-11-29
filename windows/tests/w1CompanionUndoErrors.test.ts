import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { closeTestWindow, installCssEscape, mountTestWindow } from "./uiHarness.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { switchSource } from "../src/ui/sourceSwitch.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { setLanguage } from "../src/core/i18n.js";
import { MiCloudError } from "../src/core/miCloud/session.js";
import {
  MIOT_DEVICE_OFFLINE_CODE,
  classifyControlFailure,
  controlFailureUserMessage,
  isCancellationError,
} from "../src/core/controlFailure.js";
import {
  RunningBatch,
  cancelRunningBatch,
  executeIntents,
  executeSingleCommand,
  getRunningBatch,
} from "../src/ui/intentExecution.js";
import {
  AppURLParser,
  BuiltInURLScene,
  appURLCommandControlsDevice,
  onOpenURL,
  retiredTokenMessage,
  snapTemperature,
  type AppURLCommandHost,
} from "../src/core/appUrlCommand.js";
import {
  enqueueIncomingOpenUrl,
  runWithScheduledTimerTickExemption,
} from "../src/ui/speechGuard.js";
import { processScheduledCommands } from "../src/ui/scheduledCommands.js";
import type { DeviceCommand, SmartDevice } from "../src/core/models.js";

function deferred<T = void>(): {
  promise: Promise<T>;
  resolve: (value: T | PromiseLike<T>) => void;
  reject: (reason?: unknown) => void;
} {
  let resolve!: (value: T | PromiseLike<T>) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

function makeLight(
  id: string,
  name: string,
  overrides: Partial<SmartDevice> & { isOn?: boolean } = {},
): SmartDevice {
  const { isOn = true, ...rest } = overrides;
  return {
    id,
    name,
    roomId: "room_study",
    roomName: "书房",
    model: "yeelink.light.lamp4",
    isOnline: true,
    kind: {
      kind: "light",
      entityId: `light.${id}`,
      isOn,
      brightnessPercent: 80,
      colorTempKelvin: 4500,
      minKelvin: 2700,
      maxKelvin: 6500,
      availableEffects: ["Reading", "Night"],
      currentEffect: null,
      powerWritable: true,
      brightnessWritable: true,
      colorWritable: true,
    },
    ...rest,
  };
}

function makeHighRiskHeater(id = "plug.heater", name = "卧室电暖器"): SmartDevice {
  return {
    id,
    name,
    roomId: "room_bedroom",
    roomName: "卧室",
    model: "zhimi.heater.ma2",
    isOnline: true,
    kind: {
      kind: "plug",
      switchEntityId: `switch.${id}`,
      isOn: false,
      powerWatts: 0,
      energyKwh: 0.4,
      childLockEntityId: null,
      isChildLocked: false,
      powerWritable: true,
    },
  };
}

let dom: Window | null = null;

function mountApp(): MenuMijiaWindowsApp {
  dom = mountTestWindow();
  installCssEscape();
  (window as unknown as Record<string, unknown>).__TAURI_INTERNALS__ = {
    invoke: async (cmd: string) => {
      if (cmd === "is_workstation_locked") return false;
      if (cmd === "drain_pending_open_urls") return [];
      return null;
    },
  };
  localStorage.setItem(
    STORAGE_KEY,
    JSON.stringify({
      connectionMode: "demo",
      hasCompletedOnboarding: true,
      allowDirectURLControl: true,
    }),
  );
  const root = document.querySelector<HTMLElement>("#app");
  assert.ok(root);
  return new MenuMijiaWindowsApp(root);
}

describe("Fine-grained controlFailure classification (#1)", () => {
  afterEach(() => {
    setLanguage("zh-Hans");
    if (dom) {
      closeTestWindow(dom);
      dom = null;
    }
  });

  it("classifies offline, 429 rate-limit, 401/403/code-3 auth expiry, network timeout, and Mijia rejection in zh-Hans & en", () => {
    setLanguage("zh-Hans");
    const miOffline = new MiCloudError("api", "设备未响应或离线", MIOT_DEVICE_OFFLINE_CODE);
    assert.deepEqual(classifyControlFailure(miOffline), {
      kind: "deviceOffline",
      isCancellation: false,
    });
    assert.match(
      controlFailureUserMessage(miOffline, { deviceName: "书房台灯" }) ?? "",
      /书房台灯 操作未生效：.*离线/,
    );
    assert.equal(classifyControlFailure(new Error("Entity is unavailable"))?.kind, "deviceOffline");
    assert.equal(classifyControlFailure(new Error("device offline"))?.kind, "deviceOffline");
    assert.equal(
      classifyControlFailure(new Error("HTTP 500"), { isDeviceOnline: false })?.kind,
      "deviceOffline",
    );

    const rateErr = new MiCloudError("http", "米家云服务 HTTP 429", 429);
    assert.equal(classifyControlFailure(rateErr, { isDeviceOnline: false })?.kind, "rateLimited");
    assert.match(
      controlFailureUserMessage("Too Many Requests", { deviceName: "客厅主灯", adjustment: true }) ?? "",
      /客厅主灯 调节未生效：.*频繁/,
    );

    assert.equal(
      classifyControlFailure(new MiCloudError("sessionExpired", "米家登录已过期"))?.kind,
      "sessionExpired",
    );
    assert.equal(
      classifyControlFailure(new MiCloudError("api", "auth err", 3))?.kind,
      "sessionExpired",
    );
    assert.equal(
      classifyControlFailure(new MiCloudError("notLoggedIn", "未登录米家"))?.kind,
      "signedOut",
    );
    assert.equal(
      classifyControlFailure(Object.assign(new Error("Home Assistant HTTP 401"), { status: 401 }))?.kind,
      "tokenRejected",
    );
    assert.equal(
      classifyControlFailure(Object.assign(new Error("Forbidden"), { statusCode: 403 }))?.kind,
      "tokenRejected",
    );
    assert.match(
      controlFailureUserMessage(new MiCloudError("api", "code 3", 3), { deviceName: "吸顶灯" }) ?? "",
      /设置/,
    );

    assert.equal(classifyControlFailure(new Error("request timeout after 8000ms"))?.kind, "network");
    assert.equal(
      classifyControlFailure(Object.assign(new Error("connect ECONNREFUSED"), { code: "ECONNREFUSED" }))?.kind,
      "network",
    );
    assert.equal(classifyControlFailure(new TypeError("Failed to fetch"))?.kind, "network");
    assert.equal(classifyControlFailure(new Error("HTTP 504 Gateway Timeout"))?.kind, "network");
    assert.match(
      controlFailureUserMessage(new Error("ECONNREFUSED"), { deviceName: "阳台插座" }) ?? "",
      /网络/,
    );

    const rejected = new MiCloudError("api", "设备未响应或离线", -704030013);
    assert.deepEqual(classifyControlFailure(rejected), {
      kind: "deviceRejected",
      code: -704030013,
      isCancellation: false,
    });
    assert.match(
      controlFailureUserMessage(rejected, { deviceName: "浴霸" }) ?? "",
      /-704030013/,
    );
    assert.equal(classifyControlFailure(new Error("HTTP 500")), null);
    assert.equal(
      controlFailureUserMessage(new Error("HTTP 500"), {
        deviceName: "书房灯",
        fallback: "HTTP 500",
      }),
      "HTTP 500",
    );

    setLanguage("en");
    assert.match(
      controlFailureUserMessage(miOffline, { deviceName: "Study Lamp" }) ?? "",
      /Study Lamp action failed: .*offline/i,
    );
    assert.match(
      controlFailureUserMessage(rateErr, { deviceName: "Study Lamp", adjustment: true }) ?? "",
      /Study Lamp adjustment failed: .*too many requests/i,
    );
    assert.match(
      controlFailureUserMessage(Object.assign(new Error("401"), { status: 401 }), {
        deviceName: "Study Lamp",
      }) ?? "",
      /Settings/,
    );
    assert.match(
      controlFailureUserMessage(new Error("ETIMEDOUT"), { deviceName: "Study Lamp" }) ?? "",
      /network/i,
    );
  });

  it("marks slider debounce / AbortError / cancelled errors as isCancellation and silently ignores them in intentExecution", async () => {
    const abortDom = new DOMException("The operation was aborted.", "AbortError");
    assert.equal(isCancellationError(abortDom), true);
    assert.deepEqual(classifyControlFailure(abortDom), {
      kind: "cancelled",
      isCancellation: true,
    });
    assert.equal(controlFailureUserMessage(abortDom, { deviceName: "书房台灯" }), null);
    assert.equal(isCancellationError(new Error("Request cancelled by newer slider write")), true);

    const app = mountApp();
    const lamp = makeLight("l1", "书房台灯");
    app.devices = [lamp];
    app.replyBanner = null;

    app.applyCommand = async () => {
      throw abortDom;
    };
    await executeSingleCommand(
      app,
      lamp,
      { kind: "setLightBrightness", entityId: "light.l1", percent: 45 },
      "亮度 45%",
    );
    assert.equal(app.replyBanner, null);

    app.applyCommand = async () => {
      app.replyBanner = { text: "AbortError: signal is aborted", source: "控制失败", isError: true };
      return false;
    };
    await executeSingleCommand(
      app,
      lamp,
      { kind: "setLightBrightness", entityId: "light.l1", percent: 55 },
      "亮度 55%",
    );
    assert.equal(app.replyBanner, null);

    const okOnAbort = await executeIntents(
      app,
      [{ targetId: "l1", operation: { kind: "brightness", percent: 30 } }],
      "已调光",
      "Jev SystemOne",
    );
    assert.equal(okOnAbort, false);
    assert.equal(app.replyBanner, null);

    app.applyCommand = async () => {
      app.replyBanner = { text: "米家云服务 HTTP 429", source: "控制失败", isError: true };
      return false;
    };
    const okOn429 = await executeIntents(
      app,
      [{ targetId: "l1", operation: { kind: "brightness", percent: 30 } }],
      "已调光",
      "Jev SystemOne",
    );
    assert.equal(okOn429, false);
    const banner429 = app.replyBanner as MenuMijiaWindowsApp["replyBanner"];
    assert.equal(banner429?.isError, true);
    assert.match(banner429?.text ?? "", /书房台灯 调节未生效：.*频繁/);
  });
});

describe("A11 RunningBatch mid-flight undo & preemption (#2)", () => {
  beforeEach(() => {
    setLanguage("zh-Hans");
  });

  afterEach(() => {
    if (dom) {
      closeTestWindow(dom);
      dom = null;
    }
  });

  it("halts an in-flight All Off batch immediately on performUndo and only restores devices whose commands were sent", async () => {
    const app = mountApp();
    const l1 = makeLight("l1", "灯一", { isOn: true });
    const l2 = makeLight("l2", "灯二", { isOn: true });
    const l3 = makeLight("l3", "灯三", { isOn: true });
    const l4 = makeLight("l4", "灯四", { isOn: true });
    app.devices = [l1, l2, l3, l4];

    const l2OffGate = deferred<boolean>();
    const sentCommands: Array<{ entityId: string; isOn: boolean }> = [];

    app.applyCommand = async (cmd) => {
      if (cmd.kind === "setLightPower") {
        sentCommands.push({ entityId: cmd.entityId, isOn: cmd.isOn });
        if (cmd.entityId === "light.l2" && cmd.isOn === false) {
          return l2OffGate.promise;
        }
      }
      return true;
    };

    const batchPromise = app.executeIntents(
      [
        { targetId: "l1", operation: { kind: "power", isOn: false } },
        { targetId: "l2", operation: { kind: "power", isOn: false } },
        { targetId: "l3", operation: { kind: "power", isOn: false } },
        { targetId: "l4", operation: { kind: "power", isOn: false } },
      ],
      "已关闭 4 台开启中的设备",
      "一键全关",
    );

    await setImmediate();
    const running = getRunningBatch(app);
    assert.ok(running, "Expected RunningBatch to be active while l2 is in flight");
    assert.equal(running.isStopped, false);
    assert.deepEqual(sentCommands, [
      { entityId: "light.l1", isOn: false },
      { entityId: "light.l2", isOn: false },
    ]);

    const undoPromise = app.performUndo();
    await setImmediate();
    assert.equal(running.isStopped, true);
    assert.equal(running.stopReason, "undo");

    l2OffGate.resolve(true);
    await Promise.all([batchPromise, undoPromise]);

    const l3Calls = sentCommands.filter((c) => c.entityId === "light.l3");
    const l4Calls = sentCommands.filter((c) => c.entityId === "light.l4");
    assert.deepEqual(l3Calls, []);
    assert.deepEqual(l4Calls, []);

    const restoreTargets = sentCommands
      .filter((c) => c.isOn === true)
      .map((c) => c.entityId)
      .sort();
    assert.deepEqual(restoreTargets, ["light.l1", "light.l2"]);
    assert.match(app.replyBanner?.text ?? "", /已撤销/);
  });

  it("excludes failed devices AND unreached devices from the mid-batch undo snapshot, and preempts on a new batch", async () => {
    const app = mountApp();
    const l1 = makeLight("l1", "灯一", { isOn: true });
    const l2 = makeLight("l2", "灯二", { isOn: true });
    const l3 = makeLight("l3", "灯三", { isOn: true });
    const l4 = makeLight("l4", "灯四", { isOn: true });
    app.devices = [l1, l2, l3, l4];

    const l3Gate = deferred<boolean>();
    const sent: Array<{ entityId: string; isOn: boolean }> = [];

    app.applyCommand = async (cmd) => {
      if (cmd.kind === "setLightPower") {
        sent.push({ entityId: cmd.entityId, isOn: cmd.isOn });
        if (cmd.entityId === "light.l2" && !cmd.isOn) {
          return false;
        }
        if (cmd.entityId === "light.l3" && !cmd.isOn) {
          return l3Gate.promise;
        }
      }
      return true;
    };

    const firstBatch = app.executeIntents(
      [
        { targetId: "l1", operation: { kind: "power", isOn: false } },
        { targetId: "l2", operation: { kind: "power", isOn: false } },
        { targetId: "l3", operation: { kind: "power", isOn: false } },
        { targetId: "l4", operation: { kind: "power", isOn: false } },
      ],
      "全关测试",
      "一键全关",
    );

    await setImmediate();
    await setImmediate();
    const activeBatch = getRunningBatch(app);
    assert.ok(activeBatch);
    assert.equal(activeBatch.failedDeviceIds.has("l2"), true);
    assert.equal(activeBatch.steps.some((s) => s.deviceId === "l2"), false);
    assert.equal(activeBatch.steps.some((s) => s.deviceId === "l4"), false);

    assert.equal(cancelRunningBatch(app, "cancelled"), true);
    l3Gate.resolve(true);
    await firstBatch;

    assert.equal(sent.some((c) => c.entityId === "light.l4"), false);
    assert.deepEqual(
      (app.lastUndoAction?.steps ?? []).map((s) => s.deviceId).sort(),
      ["l1", "l3"],
    );

    const customBatch = new RunningBatch({ summary: "第一批", sourceRevision: app.sourceRevision });
    const holdFirst = deferred<boolean>();
    const secondSent: string[] = [];
    app.applyCommand = async (cmd) => {
      secondSent.push(`${cmd.kind}:${cmd.entityId}`);
      if (cmd.entityId === "light.l1") return holdFirst.promise;
      return true;
    };
    const p1 = executeIntents(
      app,
      [
        { targetId: "l1", operation: { kind: "power", isOn: false } },
        { targetId: "l4", operation: { kind: "power", isOn: false } },
      ],
      "第一批",
      "一键全关",
      { batch: customBatch },
    );
    await setImmediate();
    assert.equal(customBatch.isStopped, false);

    const p2 = executeIntents(
      app,
      [{ targetId: "l3", operation: { kind: "power", isOn: false } }],
      "第二批",
      "一键全关",
    );
    assert.equal(customBatch.isStopped, true);
    assert.equal(customBatch.stopReason, "preempted");
    holdFirst.resolve(true);
    await Promise.all([p1, p2]);
    assert.equal(secondSent.includes("setLightPower:light.l4"), false);
    assert.equal(secondSent.includes("setLightPower:light.l3"), true);
  });

  it("waits for in-flight batch writes to settle on performUndo, excludes failed in-flight writes, and rejects stale sourceRevision batches", async () => {
    const app = mountApp();
    await setImmediate();
    const d1 = makeLight("d1", "灯一", { isOn: true });
    const d2 = makeLight("d2", "灯二", { isOn: true });
    const d3 = makeLight("d3", "灯三", { isOn: true });
    app.devices = [d1, d2, d3];

    const d2OffGate = deferred<boolean>();
    const dispatched: Array<{ entityId: string; isOn: boolean }> = [];

    app.applyCommand = async (cmd) => {
      if (cmd.kind !== "setLightPower") return true;
      dispatched.push({ entityId: cmd.entityId, isOn: cmd.isOn });
      const target = app.devices.find((d) => `light.${d.id}` === cmd.entityId);
      if (cmd.entityId === "light.d2" && cmd.isOn === false) {
        const ok = await d2OffGate.promise;
        if (ok && target && target.kind.kind === "light") {
          target.kind = { ...target.kind, isOn: false };
        }
        return ok;
      }

      if (target && target.kind.kind === "light") {
        target.kind = { ...target.kind, isOn: cmd.isOn };
      }
      return true;
    };

    const batchPromise = executeIntents(
      app,
      [
        { targetId: "d1", operation: { kind: "power", isOn: false } },
        { targetId: "d2", operation: { kind: "power", isOn: false } },
        { targetId: "d3", operation: { kind: "power", isOn: false } },
      ],
      "已关闭 3 盏灯",
      "一键全关",
    );
    await setImmediate();
    await setImmediate();
    assert.equal(
      app.devices.find((d) => d.id === "d1")?.kind.kind === "light" &&
        (app.devices.find((d) => d.id === "d1")!.kind as { isOn: boolean }).isOn,
      false,
    );
    const undoPromise = app.performUndo();
    await setImmediate();
    await setImmediate();
    assert.equal(
      dispatched.some((c) => c.isOn === true),
      false,
      "performUndo must wait for in-flight d2 write to settle before sending any inverse command",
    );
    d2OffGate.resolve(false);
    await Promise.all([batchPromise, undoPromise]);

    assert.equal(
      dispatched.some((c) => c.entityId === "light.d2" && c.isOn === true),
      false,
      "failed in-flight d2 must not receive a restore command",
    );
    assert.equal(
      dispatched.some((c) => c.entityId === "light.d1" && c.isOn === true),
      true,
      "d1 must receive its restore command after in-flight d2 settles",
    );
    assert.equal(
      (app.devices.find((d) => d.id === "d1")!.kind as { isOn: boolean }).isOn,
      true,
      "d1 must be restored to on",
    );
    assert.equal(
      dispatched.some((c) => c.entityId === "light.d3"),
      false,
      "d3 was never reached and must receive no commands",
    );

    const d2DimGate = deferred<boolean>();
    const dimDispatched: Array<{ entityId: string; percent: number }> = [];
    app.applyCommand = async (cmd) => {
      if (cmd.kind !== "setLightBrightness") return true;
      dimDispatched.push({ entityId: cmd.entityId, percent: cmd.percent });
      const target = app.devices.find((d) => `light.${d.id}` === cmd.entityId);
      if (cmd.entityId === "light.d2" && cmd.percent === 15) {
        const ok = await d2DimGate.promise;
        if (ok && target && target.kind.kind === "light") {
          target.kind = { ...target.kind, brightnessPercent: 15 };
        }
        return ok;
      }
      if (target && target.kind.kind === "light") {
        target.kind = { ...target.kind, brightnessPercent: cmd.percent };
      }
      return true;
    };

    const dimBatchPromise = executeIntents(
      app,
      [
        { targetId: "d1", operation: { kind: "brightness", percent: 15 } },
        { targetId: "d2", operation: { kind: "brightness", percent: 15 } },
      ],
      "已调暗 2 盏灯",
      "一键全关",
    );
    await setImmediate();
    await setImmediate();
    assert.equal(
      (app.devices.find((d) => d.id === "d1")!.kind as { brightnessPercent: number }).brightnessPercent,
      15,
    );
    const dimUndoPromise = app.performUndo();
    await setImmediate();
    await setImmediate();
    await app.applyCommand({ kind: "setLightBrightness", entityId: "light.d1", percent: 40 });
    d2DimGate.resolve(true);
    await Promise.all([dimBatchPromise, dimUndoPromise]);

    assert.equal(
      dimDispatched.some((c) => c.entityId === "light.d1" && c.percent === 80),
      false,
      "d1 received a newer 40% write while Undo waited and must not be overwritten with 80%",
    );
    assert.equal(
      (app.devices.find((d) => d.id === "d1")!.kind as { brightnessPercent: number }).brightnessPercent,
      40,
    );
    assert.equal(
      dimDispatched.some((c) => c.entityId === "light.d2" && c.percent === 80),
      true,
      "untaken d2 must still be restored to 80%",
    );

    const d2ManualUndoGate = deferred<boolean>();
    const manualUndoSent: Array<{ entityId: string; percent: number }> = [];
    app.applyCommand = async (cmd) => {
      if (cmd.kind !== "setLightBrightness") return true;
      manualUndoSent.push({ entityId: cmd.entityId, percent: cmd.percent });
      const target = app.devices.find((d) => `light.${d.id}` === cmd.entityId);
      if (cmd.entityId === "light.d2" && cmd.percent === 15) {
        return d2ManualUndoGate.promise;
      }
      if (target && target.kind.kind === "light") {
        target.kind = { ...target.kind, brightnessPercent: cmd.percent };
      }
      return true;
    };
    const pendingBatchForManual = executeIntents(
      app,
      [
        { targetId: "d1", operation: { kind: "brightness", percent: 15 } },
        { targetId: "d2", operation: { kind: "brightness", percent: 15 } },
      ],
      "调暗两盏灯",
      "一键全关",
    );
    await setImmediate();
    await setImmediate();
    await app.executeSingleCommand(
      d1,
      { kind: "setLightBrightness", entityId: "light.d1", percent: 60 },
      "已将灯一亮度设为 60%",
      { targetId: "d1", operation: { kind: "brightness", percent: 60 } },
    );
    await app.performUndo();
    assert.equal(
      (app.devices.find((d) => d.id === "d1")!.kind as { brightnessPercent: number }).brightnessPercent,
      15,
      "undoing a newer manual single-device command must restore d1 instead of consulting the unrelated pending batch",
    );
    d2ManualUndoGate.resolve(false);
    await pendingBatchForManual;

    const holdSourceSwitch = deferred<boolean>();
    app.applyCommand = async (cmd) => {
      if (cmd.kind === "setLightPower" && cmd.entityId === "light.d1" && !cmd.isOn) {
        return holdSourceSwitch.promise;
      }
      return true;
    };
    const staleBatchPromise = executeIntents(
      app,
      [{ targetId: "d1", operation: { kind: "power", isOn: false } }],
      "即将过期批次",
      "一键全关",
    );
    await setImmediate();
    switchSource(app, "test-source-switch");
    assert.equal(app.lastUndoAction, null);
    holdSourceSwitch.resolve(true);
    await staleBatchPromise;
    assert.equal(
      app.lastUndoAction,
      null,
      "stale batch settling after switchSource must never republish its undo action",
    );

    const lightOk = makeLight("l_ok", "客厅灯", { isOn: true });
    const noUndoLight = makeLight("l_noundo", "走廊灯", { isOn: true });
    if (noUndoLight.kind.kind === "light") {
      noUndoLight.kind.brightnessPercent = null;
    }
    app.devices = [lightOk, noUndoLight];
    app.applyCommand = async (cmd) => {
      if (cmd.kind === "setLightPower") return true;
      return false;
    };
    await executeIntents(
      app,
      [
        { targetId: "l_ok", operation: { kind: "power", isOn: false } },
        { targetId: "l_noundo", operation: { kind: "brightness", percent: 50 } },
      ],
      "关闭客厅灯并调节走廊灯",
      "一键全关",
    );
    const undoAfterPartial = app.lastUndoAction as MenuMijiaWindowsApp["lastUndoAction"];
    assert.equal(undoAfterPartial?.steps.length, 1);
    assert.equal(undoAfterPartial?.steps[0]?.deviceId, "l_ok");

    const holdTimer1 = deferred<boolean>();
    const timerSent: string[] = [];
    const lightExtra = makeLight("l_extra", "阳台灯", { isOn: true });
    app.devices = [lightOk, noUndoLight, lightExtra];
    app.applyCommand = async (cmd) => {
      timerSent.push(`${cmd.kind}:${cmd.entityId}`);
      if (cmd.entityId === "light.l_ok") return holdTimer1.promise;
      return true;
    };
    const nowMs = Date.now();
    app.scheduledCommands = [
      {
        id: "t_due_1",
        command: "关闭客厅灯和阳台灯",
        delaySeconds: 10,
        fireTimestampMs: nowMs - 200,
        reply: "关闭客厅灯和阳台灯",
        intents: [
          { targetId: "l_ok", operation: { kind: "power", isOn: false } },
          { targetId: "l_extra", operation: { kind: "power", isOn: false } },
        ],
      },
      {
        id: "t_due_2",
        command: "打开走廊灯",
        delaySeconds: 10,
        fireTimestampMs: nowMs - 100,
        reply: "打开走廊灯",
        intents: [{ targetId: "l_noundo", operation: { kind: "power", isOn: true } }],
      },
    ];
    runWithScheduledTimerTickExemption(() => processScheduledCommands(app, nowMs));
    await setImmediate();
    assert.equal(timerSent.includes("setLightPower:light.l_ok"), true);
    assert.equal(timerSent.includes("setLightPower:light.l_noundo"), true);
    holdTimer1.resolve(true);
    await setImmediate();
    await setImmediate();
    assert.equal(timerSent.includes("setLightPower:light.l_extra"), true);

    const sceneGate = deferred<boolean>();
    const sceneLight = makeLight("l_scene", "卧室灯", { isOn: true });
    app.devices = [sceneLight];
    app.scenes = [{ id: "scene.dim", name: "微光", entityId: "scene.dim" }];
    app.applyCommand = async (cmd) => {
      if (cmd.kind === "setLightBrightness" && cmd.entityId === "light.l_scene") {
        if (sceneLight.kind.kind === "light") {
          sceneLight.kind.brightnessPercent = cmd.percent;
        }
        return true;
      }
      if (cmd.kind === "activateScene") {
        const ok = await sceneGate.promise;
        if (ok && sceneLight.kind.kind === "light") {
          sceneLight.kind.brightnessPercent = 15;
        }
        return ok;
      }
      return true;
    };
    const sceneBatchPromise = executeIntents(
      app,
      [
        { targetId: "l_scene", operation: { kind: "brightness", percent: 30 } },
        { targetId: "scene.dim", operation: { kind: "activateScene" } },
      ],
      "调暗卧室灯并触发微光",
      "一键全关",
    );
    await setImmediate();
    await setImmediate();
    const sceneUndoPromise = app.performUndo();
    await setImmediate();
    assert.equal(
      (app.devices.find((d) => d.id === "l_scene")!.kind as { brightnessPercent: number }).brightnessPercent,
      30,
      "performUndo must wait for in-flight activateScene before restoring l_scene",
    );
    sceneGate.resolve(true);
    await Promise.all([sceneBatchPromise, sceneUndoPromise]);
    assert.equal(
      (app.devices.find((d) => d.id === "l_scene")!.kind as { brightnessPercent: number }).brightnessPercent,
      80,
      "after in-flight activateScene settles, performUndo restores l_scene to 80%",
    );
  });
});

describe("External URL high-risk confirm & golden corpora (#3, #46)", () => {
  beforeEach(() => {
    setLanguage("zh-Hans");
  });

  function createMockUrlHost(opts: {
    devices: SmartDevice[];
  }): {
    host: AppURLCommandHost;
    executedSingle: Array<{ deviceId: string; command: DeviceCommand; summary: string }>;
    appliedCommands: DeviceCommand[];
  } {
    const executedSingle: Array<{ deviceId: string; command: DeviceCommand; summary: string }> = [];
    const appliedCommands: DeviceCommand[] = [];

    let pendingHighRisk: AppURLCommandHost["pendingHighRisk"] = null;
    let replyBanner: AppURLCommandHost["replyBanner"] = null;

    const host: AppURLCommandHost = {
      devices: opts.devices,
      scenes: [],
      sourceRevision: 1,
      settings: {
        allowDirectURLControl: true,
        blockControlWhileLocked: true,
      },
      layout: { aliases: {}, roomAliases: {} },
      get pendingHighRisk() {
        return pendingHighRisk;
      },
      get replyBanner() {
        return replyBanner;
      },
      expandedDeviceId: null,
      isControlBlockedByScreenLock: async () => false,
      requestExternalUrlConfirmation: async () => false,
      revealPanelForExternalUrl: async () => {},
      setPendingHighRisk: (next) => {
        pendingHighRisk = next;
      },
      clearPendingHighRisk: () => {
        pendingHighRisk = null;
      },
      showExternalToast: (message, isError) => {
        replyBanner = { text: message, source: "URL", isError };
      },
      executeSingleCommand: async (device, command, summary) => {
        executedSingle.push({ deviceId: device.id, command, summary });
        replyBanner = { text: summary, source: "实时控制", isError: false };
      },
      applyCommand: async (command) => {
        appliedCommands.push(command);
        return true;
      },
      executeBuiltInSceneFromUrl: async () => ({ message: "ok", isError: false }),
      focusDeviceFromUrl: (id) => {
        host.expandedDeviceId = id;
        return "focused";
      },
    };

    return {
      host,
      executedSingle,
      appliedCommands,
    };
  }

  it("arms high-risk confirmation on focused panel card for direct URLs and rejects retired token= fail-closed", async () => {
    const heater = makeHighRiskHeater();
    const ctx = createMockUrlHost({ devices: [heater] });

    await onOpenURL("menumijia://power?device=plug.heater&on=true&token=deadbeef", ctx.host);
    assert.equal(ctx.executedSingle.length, 0);
    assert.equal(ctx.host.pendingHighRisk, null);
    assert.equal(ctx.host.replyBanner?.isError, true);
    assert.equal(ctx.host.replyBanner?.text, retiredTokenMessage());

    await onOpenURL("menumijia://power?device=plug.heater&on=true", ctx.host);
    assert.equal(ctx.executedSingle.length, 0);
    assert.ok(ctx.host.pendingHighRisk);
    assert.equal(ctx.host.replyBanner?.isError, true);
    assert.match(ctx.host.replyBanner?.text ?? "", /高风险设备/);

    const app = mountApp();
    const sent: DeviceCommand[] = [];
    app.devices = [makeLight("lamp.study", "书房台灯"), makeHighRiskHeater("plug.heater", "卧室电暖器")];
    app.applyCommand = async (cmd) => {
      sent.push(cmd);
      return true;
    };
    await enqueueIncomingOpenUrl(app, "menumijia://power?device=plug.heater&on=true");
    await setImmediate();
    const confirmRunBtn = document.querySelector<HTMLButtonElement>('[data-high-risk-confirm="plug.heater"]');
    assert.ok(confirmRunBtn, "production high-risk URL must render [data-high-risk-confirm] on focused card");
    confirmRunBtn.click();
    await setImmediate();
    await setImmediate();
    assert.equal(
      sent.some((cmd) => cmd.kind === "setSwitch" && cmd.entityId === "switch.plug.heater" && cmd.isOn === true),
      true,
    );
    if (dom) {
      closeTestWindow(dom);
      dom = null;
    }
  });

  it("matches shared app_url_command_golden.json and control_failure_golden.json corpora (#46)", () => {
    const loadFixture = (name: string) =>
      JSON.parse(readFileSync(fileURLToPath(new URL(`../../Tests/Fixtures/${name}`, import.meta.url)), "utf8"));
    const urlGolden = loadFixture("app_url_command_golden.json");

    for (const item of urlGolden.parseCases) {
      const result = AppURLParser.parseResult(item.url);
      if (item.rejectedReason === "retiredToken") {
        assert.equal(result.kind, "retiredToken", item.url);
        assert.equal(AppURLParser.parse(item.url), null, item.url);
        continue;
      }
      if (!item.expected) {
        assert.equal(result.kind, "invalid", item.url);
        assert.equal(AppURLParser.parse(item.url), null, item.url);
        continue;
      }
      assert.equal(result.kind, "command", item.url);
      const command = result.command;
      assert.equal(appURLCommandControlsDevice(command), item.expected.controlsDevice, item.url);
      assert.equal(command.kind, item.expected.kind, item.url);
      if ("deviceId" in command && item.expected.deviceId !== undefined) assert.equal(command.deviceId, item.expected.deviceId);
      if (command.kind === "scene") assert.equal(command.name, item.expected.name);
      if (command.kind === "power") assert.equal(command.isOn, item.expected.isOn);
      if (command.kind === "brightness") assert.equal(command.percent, item.expected.percent);
      if (command.kind === "colorTemp") assert.equal(command.kelvin, item.expected.kelvin);
      if (command.kind === "temperature") assert.equal(command.celsius, item.expected.celsius);
      if (command.kind === "fan") {
        assert.equal(command.percent, item.expected.percent ?? null);
        assert.equal(command.preset, item.expected.preset ?? null);
      }
      if (command.kind === "coverPosition" || command.kind === "volume") assert.equal(command.percent, item.expected.percent);
      if (command.kind === "mute") assert.equal(command.isMuted, item.expected.isMuted);
    }
    for (const item of urlGolden.builtInSceneCases) assert.equal(BuiltInURLScene.resolve(item.raw), item.expected);
    for (const item of urlGolden.snapTemperatureCases) {
      assert.equal(snapTemperature(item.celsius, item.min, item.max, item.step), item.expected);
    }

    const cfGolden = loadFixture("control_failure_golden.json");
    for (const item of cfGolden.cases) {
      const err =
        item.source === "miCloud" && item.errorKind === "deviceError" ? new MiCloudError("api", item.message ?? "device error", item.code)
        : item.source === "miCloud" && item.errorKind === "http" ? new MiCloudError("http", `HTTP ${item.status}`, item.status)
        : item.source === "miCloud" && item.errorKind === "sessionExpired" ? new MiCloudError("sessionExpired", "session expired")
        : item.source === "miCloud" && item.errorKind === "notLoggedIn" ? new MiCloudError("notLoggedIn", "not logged in")
        : item.source === "homeAssistant" ? Object.assign(new Error(item.message ?? `HTTP ${item.status}`), { status: item.status })
        : new DOMException("The operation was aborted.", "AbortError");
      assert.equal(isCancellationError(err), item.expectedIsCancellation, item.id);
      assert.equal(classifyControlFailure(err, { isDeviceOnline: item.isDeviceOnline })?.kind ?? null, item.expectedBucket, item.id);
      if (item.expectedIsCancellation) {
        assert.equal(controlFailureUserMessage(err, { deviceName: item.deviceNameZh, isDeviceOnline: item.isDeviceOnline, adjustment: item.adjustment }), null);
        continue;
      }
      setLanguage("zh-Hans");
      const zhMsg = controlFailureUserMessage(err, { deviceName: item.deviceNameZh, isDeviceOnline: item.isDeviceOnline, adjustment: item.adjustment }) ?? "";
      if (item.expectedZhSubstring) assert.ok(zhMsg.includes(item.expectedZhSubstring), `${item.id}: ${zhMsg}`);
      setLanguage("en");
      const enMsg = controlFailureUserMessage(err, { deviceName: item.deviceNameEn, isDeviceOnline: item.isDeviceOnline, adjustment: item.adjustment }) ?? "";
      if (item.expectedEnSubstring) assert.ok(enMsg.toLowerCase().includes(item.expectedEnSubstring.toLowerCase()), `${item.id}: ${enMsg}`);
    }
    setLanguage("zh-Hans");
  });
});
