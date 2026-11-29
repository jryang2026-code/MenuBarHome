import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { closeTestWindow, element, installCssEscape, mountTestWindow } from "./uiHarness.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { setLanguage } from "../src/core/i18n.js";
import type { DeviceCommand, SmartDevice } from "../src/core/models.js";
import {
  AppURLParser,
  BuiltInURLScene,
  URLDirectControl,
  onOpenURL,
  retiredTokenMessage,
} from "../src/core/appUrlCommand.js";
import { SCHEDULED_COMMANDS_STORAGE_KEY } from "../src/core/scheduledCommands.js";
import {
  isSwitchMarkedAsLight,
  setSwitchLightMarkStorage,
} from "../src/core/switchLightMarks.js";
import { switchSource } from "../src/ui/sourceSwitch.js";
import {
  clearUndoHoverPause,
  enqueueIncomingOpenUrl,
  formatDynamicTraySummary,
  runWithScheduledTimerTickExemption,
} from "../src/ui/speechGuard.js";
import { renderReleaseNotesMarkdown } from "../src/ui/settingsViews.js";
import { confirmMissedScheduledCommand, processScheduledCommands } from "../src/ui/scheduledCommands.js";

interface TauriCall {
  readonly cmd: string;
  readonly args?: Record<string, unknown>;
}

let dom: Window;
let tauriCalls: TauriCall[] = [];
let workstationLocked = false;
let failLaunchAtLogin = false;
let pendingStartupUrls: string[] = [];
/** When set, `is_workstation_locked` stays pending until the test releases it. */
let lockProbeGate: Promise<void> | null = null;

function installTauriStub(): void {
  tauriCalls = [];
  workstationLocked = false;
  failLaunchAtLogin = false;
  pendingStartupUrls = [];
  lockProbeGate = null;
  (window as unknown as Record<string, unknown>).__TAURI_INTERNALS__ = {
    invoke: async (cmd: string, args?: Record<string, unknown>) => {
      tauriCalls.push({ cmd, args });
      if (cmd === "is_workstation_locked") {
        if (lockProbeGate) await lockProbeGate;
        return workstationLocked;
      }
      if (cmd === "set_launch_at_login" && failLaunchAtLogin) {
        throw new Error("registry write denied");
      }
      if (cmd === "drain_pending_open_urls") {
        const drained = [...pendingStartupUrls];
        pendingStartupUrls = [];
        return drained;
      }
      return null;
    },
  };
}

function field(selector: string): HTMLInputElement {
  return element(selector) as HTMLInputElement;
}

async function flushAsync(): Promise<void> {
  await setImmediate();
  await setImmediate();
  await setImmediate();
}

/** Reads the armed confirmation's device without inheriting earlier null narrowing. */
function pendingHighRiskDeviceId(app: MenuMijiaWindowsApp): string | null {
  return app.pendingHighRisk?.deviceId ?? null;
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
  dom = mountTestWindow({ stubInterval: true });
  installCssEscape();
  installTauriStub();
  setLanguage("zh-Hans");
  localStorage.setItem(
    "menumijia.windows.update.v1",
    JSON.stringify({ lastCheckedAtMs: Date.now(), release: null }),
  );
});

afterEach(async () => {
  await closeTestWindow(dom);
});

describe("AppURLParser, BuiltInURLScene & URLDirectControl", () => {
  it("parses supported menumijia:// routes, fails closed on retired token=, removes ask, and enforces strict bounds", () => {
    assert.equal(typeof onOpenURL, "function");
    const token = "a".repeat(64);
    assert.deepEqual(AppURLParser.parseResult("menumijia://toggle?device=dev_1"), {
      kind: "command",
      command: { kind: "toggle", deviceId: "dev_1" },
    });
    assert.deepEqual(AppURLParser.parseResult(`menumijia://toggle?device=dev_1&token=${token}`), {
      kind: "retiredToken",
    });
    assert.deepEqual(AppURLParser.parseResult("menubarhome://power?device=dev_1&on=true&TOKEN="), {
      kind: "retiredToken",
    });
    assert.equal(AppURLParser.parse(`menumijia://toggle?device=dev_1&token=${token}`), null);
    assert.equal(AppURLParser.parse("menumijia://ask?text=24%2B1%20degrees"), null);
    assert.deepEqual(AppURLParser.parse("menumijia://scene?name=quick%3AlightsOff"), {
      kind: "scene",
      name: "quick:lightsOff",
    });
    assert.deepEqual(AppURLParser.parse("menumijia://power?device=dev_1&on=false"), {
      kind: "power",
      deviceId: "dev_1",
      isOn: false,
    });
    assert.deepEqual(AppURLParser.parse("menumijia://brightness?device=dev_1&percent=65"), {
      kind: "brightness",
      deviceId: "dev_1",
      percent: 65,
    });
    assert.deepEqual(AppURLParser.parse("menumijia://color-temp?device=dev_1&kelvin=4200"), {
      kind: "colorTemp",
      deviceId: "dev_1",
      kelvin: 4200,
    });
    assert.deepEqual(AppURLParser.parse("menumijia://temperature?device=dev_ac&celsius=25.5"), {
      kind: "temperature",
      deviceId: "dev_ac",
      celsius: 25.5,
    });
    assert.deepEqual(AppURLParser.parse("menumijia://temperature?device=dev_wh&celsius=75"), {
      kind: "temperature",
      deviceId: "dev_wh",
      celsius: 75,
    });
    assert.deepEqual(AppURLParser.parse("menumijia://fan?device=dev_fan&percent=80"), {
      kind: "fan",
      deviceId: "dev_fan",
      percent: 80,
      preset: null,
    });
    assert.deepEqual(AppURLParser.parse("menumijia://fan?device=dev_fan&preset=%E8%87%AA%E7%84%B6%E9%A3%8E"), {
      kind: "fan",
      deviceId: "dev_fan",
      percent: null,
      preset: "自然风",
    });
    assert.deepEqual(AppURLParser.parse("menumijia://focus?device=dev_1"), {
      kind: "focus",
      deviceId: "dev_1",
    });

    // Reject out-of-range, ambiguous, or malformed URLs.
    assert.equal(AppURLParser.parse("https://example.com/toggle?device=dev_1"), null);
    assert.equal(AppURLParser.parse("menumijia://brightness?device=dev_1&percent=101"), null);
    assert.equal(AppURLParser.parse("menumijia://color-temp?device=dev_1&kelvin=500"), null);
    assert.equal(AppURLParser.parse("menumijia://temperature?device=dev_1&celsius=101"), null);
    assert.equal(AppURLParser.parse("menumijia://fan?device=dev_fan&percent=50&preset=Auto"), null);
    assert.equal(AppURLParser.parse("menumijia://fan?device=dev_fan"), null);

    // Built-in scene resolution & direct-control gate.
    assert.equal(BuiltInURLScene.resolve("quick:lightsOff"), "lightsOff");
    assert.equal(BuiltInURLScene.resolve("柔和夜灯"), "softNightLight");
    assert.equal(BuiltInURLScene.resolve("一键全关"), "allOff");
    assert.equal(BuiltInURLScene.resolve("撤销"), "undo");

    assert.equal(URLDirectControl.requiresConfirmation({ allowDirectControl: false }), true);
    assert.equal(URLDirectControl.requiresConfirmation({ allowDirectControl: true }), false);
  });
});

describe("menumijia:// execution, confirmation lifecycle & high-risk guard", () => {
  it("executes low-risk command directly when allowDirectURLControl is on, and rejects retired token= fail-closed", async () => {
    const app = startDemoApp({ allowDirectURLControl: true });
    await flushAsync();

    const light = app.devices.find((d) => d.kind.kind === "light" && d.isOnline)!;
    assert.ok(light, "demo home has an online light");
    const beforeOn = light.kind.kind === "light" ? light.kind.isOn : false;

    // Retired token= fails closed even when allowDirectURLControl is enabled.
    await enqueueIncomingOpenUrl(
      app,
      `menumijia://power?device=${encodeURIComponent(light.id)}&on=${!beforeOn}&token=${"a".repeat(64)}`,
    );
    await flushAsync();
    assert.equal((app.devices.find((d) => d.id === light.id)!.kind as { isOn: boolean }).isOn, beforeOn);
    assert.equal(app.replyBanner?.isError, true);
    assert.equal(app.replyBanner?.text, retiredTokenMessage());

    // Direct URL without token= executes without prompt when allowDirectURLControl is on.
    await enqueueIncomingOpenUrl(
      app,
      `menumijia://power?device=${encodeURIComponent(light.id)}&on=${!beforeOn}`,
    );
    await flushAsync();

    assert.equal(document.querySelector(".cc-prompt"), null, "allowDirectURLControl skips URL prompt");
    const updated = app.devices.find((d) => d.id === light.id)!;
    assert.equal(updated.kind.kind === "light" ? updated.kind.isOn : beforeOn, !beforeOn);
    assert.equal(Boolean(app.replyBanner?.isError), false);
  });

  it("prompts on external URL when direct control is off, clears on backend switch / panel hide, and runs once on confirm", async () => {
    const app = startDemoApp({ allowDirectURLControl: false });
    await flushAsync();
    const light = app.devices.find((d) => d.kind.kind === "light" && d.isOnline)!;
    const initialOn = light.kind.kind === "light" ? light.kind.isOn : false;

    // 1) Shows confirmation dialog and clears cleanly on backend switch / clearUndoHoverPause (§13).
    const firstRun = enqueueIncomingOpenUrl(
      app,
      `menumijia://toggle?device=${encodeURIComponent(light.id)}`,
    );
    await flushAsync();
    assert.ok(document.querySelector(".cc-prompt"), "external URL confirmation prompt shown");

    clearUndoHoverPause(app);
    app.render();
    await firstRun;
    await flushAsync();
    assert.equal(document.querySelector(".cc-prompt"), null, "prompt cleared on backend reset");
    assert.equal(
      app.devices.find((d) => d.id === light.id)?.kind.kind === "light"
        ? (app.devices.find((d) => d.id === light.id)!.kind as { isOn: boolean }).isOn
        : initialOn,
      initialOn,
      "cancelled URL did not toggle device",
    );

    // 2) Clicking #btn-url-confirm-run executes once.
    const secondRun = enqueueIncomingOpenUrl(
      app,
      `menumijia://toggle?device=${encodeURIComponent(light.id)}`,
    );
    await flushAsync();
    element("#btn-url-confirm-run").click();
    await secondRun;
    await flushAsync();

    const afterConfirm = app.devices.find((d) => d.id === light.id)!;
    assert.equal(afterConfirm.kind.kind === "light" ? afterConfirm.kind.isOn : initialOn, !initialOn);
    assert.equal(Boolean(app.replyBanner?.isError), false);
  });

  it("still enforces ManualControlPolicy high-risk confirmation even when allowDirectURLControl is on", async () => {
    const app = startDemoApp({ allowDirectURLControl: true });
    await flushAsync();

    const plug = app.devices.find((d) => d.kind.kind === "plug" && d.isOnline)!;
    assert.ok(plug, "demo home has an online smart plug");
    // Ensure the plug starts OFF so turning it ON triggers ManualControlPolicy hazard confirmation.
    const idx = app.devices.findIndex((d) => d.id === plug.id);
    if (plug.kind.kind === "plug" && plug.kind.isOn) {
      app.devices[idx] = { ...plug, kind: { ...plug.kind, isOn: false } };
    }

    await enqueueIncomingOpenUrl(
      app,
      `menumijia://power?device=${encodeURIComponent(plug.id)}&on=true`,
    );
    await flushAsync();

    // Plug power-on requires ManualControlPolicy confirmation; first dispatch arms pendingHighRisk instead of turning on!
    const plugAfterFirst = app.devices.find((d) => d.id === plug.id)!;
    assert.equal(
      plugAfterFirst.kind.kind === "plug" ? plugAfterFirst.kind.isOn : true,
      false,
      "high-risk plug did not actuate without second confirmation",
    );
    assert.equal(app.pendingHighRisk?.deviceId, plug.id);
    assert.equal(app.replyBanner?.isError, true);

    // S1 regression: firing a second external URL within 8s must NEVER consume pendingHighRisk or bypass panel confirmation.
    await enqueueIncomingOpenUrl(
      app,
      `menumijia://power?device=${encodeURIComponent(plug.id)}&on=true`,
    );
    await flushAsync();
    const plugAfterRepeatUrl = app.devices.find((d) => d.id === plug.id)!;
    assert.equal(
      plugAfterRepeatUrl.kind.kind === "plug" ? plugAfterRepeatUrl.kind.isOn : true,
      false,
      "repeated external URL within 8s must not bypass panel confirmation",
    );
    assert.equal(app.pendingHighRisk?.deviceId, plug.id);
    assert.equal(app.replyBanner?.isError, true);

    // Confirming directly inside the panel executes the armed high-risk action and clears pendingHighRisk.
    const confirmBtn = document.querySelector<HTMLButtonElement>(`[data-high-risk-confirm="${plug.id}"]`);
    assert.ok(confirmBtn, "panel renders explicit high-risk confirmation button on the focused card");
    confirmBtn.click();
    await flushAsync();
    const plugAfterPanelConfirm = app.devices.find((d) => d.id === plug.id)!;
    assert.equal(
      plugAfterPanelConfirm.kind.kind === "plug" ? plugAfterPanelConfirm.kind.isOn : false,
      true,
      "panel confirmation executes the armed high-risk action",
    );
    assert.equal(app.pendingHighRisk, null);
  });

  it("treats a plug aliased to a switched light (左键 -> 厨房灯) as low-risk across URL and panel toggle", async () => {
    const app = startDemoApp({ allowDirectURLControl: true });
    await flushAsync();

    const wallSwitch: SmartDevice = {
      id: "sw_kitchen_key",
      name: "左键",
      roomId: "kitchen",
      roomName: "厨房",
      model: "lumi.switch.b1nacn02",
      isOnline: true,
      kind: {
        kind: "plug",
        switchEntityId: "switch.kitchen_left",
        isOn: false,
        powerWatts: null,
        childLockEntityId: null,
        isChildLocked: false,
      },
    };
    app.devices.unshift(wallSwitch);
    app.layout.aliases[wallSwitch.id] = "厨房灯";
    app.render();
    await flushAsync();

    // 1) onOpenURL executes directly without pendingHighRisk when aliased to 厨房灯
    await enqueueIncomingOpenUrl(
      app,
      `menumijia://power?device=${encodeURIComponent(wallSwitch.id)}&on=true`,
    );
    await flushAsync();
    assert.equal(app.pendingHighRisk, null, "aliased switched light skips URL high-risk arming");
    assert.equal(
      (app.devices.find((d) => d.id === wallSwitch.id)?.kind as { isOn: boolean }).isOn,
      true,
      "aliased switched light turned on directly via URL",
    );
    assert.equal(Boolean(app.replyBanner?.isError), false);

    // 2) Manual panel toggle executes directly without pendingHighRisk when aliased to 厨房灯
    const toggleBtn = document.querySelector<HTMLElement>(`[data-toggle-device="${wallSwitch.id}"]`);
    assert.ok(toggleBtn, "toggle button rendered for aliased switched light");
    toggleBtn.click();
    await flushAsync();
    assert.equal(app.pendingHighRisk, null, "manual panel toggle on aliased switched light does not arm high risk");
    assert.equal(
      (app.devices.find((d) => d.id === wallSwitch.id)?.kind as { isOn: boolean }).isOn,
      false,
      "aliased switched light toggled off directly from panel",
    );
  });

  it("marks a wall switch as a light from the confirmation banner and the device menu (#104)", async () => {
    const app = startDemoApp({ allowDirectURLControl: true });
    await flushAsync();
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
      const wallSwitch: SmartDevice = {
        id: "sw_mark_left",
        name: "左键",
        roomId: "kitchen",
        roomName: "厨房",
        model: "lumi.switch.b1nacn02",
        isOnline: true,
        kind: {
          kind: "plug",
          switchEntityId: "switch.kitchen_mark_left",
          isOn: false,
          powerWatts: null,
          childLockEntityId: null,
          isChildLocked: false,
        },
      };
      app.devices.unshift(wallSwitch);
      app.render();
      await flushAsync();

      // 0) External URL confirmation never offers the mark-as-light pill.
      await enqueueIncomingOpenUrl(
        app,
        `menumijia://power?device=${encodeURIComponent(wallSwitch.id)}&on=true`,
      );
      await flushAsync();
      assert.equal(pendingHighRiskDeviceId(app), wallSwitch.id, "external URL arms high risk");
      assert.equal(document.querySelector("[data-mark-switch-light]"), null, "URL confirmation offers no mark pill");
      app.clearPendingHighRisk();
      app.render();

      // 1) Unmarked: the manual primary-power toggle arms confirmation and offers the mark pill.
      const toggleBtn = document.querySelector<HTMLElement>(`[data-toggle-device="${wallSwitch.id}"]`);
      assert.ok(toggleBtn, "toggle button rendered for the wall switch");
      toggleBtn.click();
      await flushAsync();
      assert.equal(app.pendingHighRisk?.deviceId, wallSwitch.id, "unmarked wall switch arms high risk");
      const markPill = document.querySelector<HTMLElement>("[data-mark-switch-light]");
      assert.ok(markPill, "confirmation banner offers the mark-as-light pill");
      assert.equal(markPill!.dataset.markSwitchLight, wallSwitch.id);

      // 2) Tapping the pill marks the device and executes once.
      markPill!.click();
      await flushAsync();
      assert.equal(isSwitchMarkedAsLight(wallSwitch.id), true, "pill persisted the mark");
      assert.equal(
        (app.devices.find((d) => d.id === wallSwitch.id)?.kind as { isOn: boolean }).isOn,
        true,
        "marking also turned the light on",
      );
      assert.equal(app.pendingHighRisk, null);

      // 3) The marked switch toggles directly afterwards.
      toggleBtn.click();
      await flushAsync();
      assert.equal(app.pendingHighRisk, null, "marked wall switch never arms again");
      assert.equal(
        (app.devices.find((d) => d.id === wallSwitch.id)?.kind as { isOn: boolean }).isOn,
        false,
        "marked wall switch toggled off directly",
      );

      // 4) The device menu offers only the undo entry, and unmarking restores confirmation.
      app.ctxMenu = { x: 20, y: 20, deviceId: wallSwitch.id };
      app.render();
      assert.equal(document.querySelector("[data-mark-switch-light]"), null);
      const undoItem = document.querySelector<HTMLElement>("[data-unmark-switch-light]");
      assert.ok(undoItem, "device menu offers the unmark entry for a marked switch");
      assert.equal(undoItem!.dataset.unmarkSwitchLight, wallSwitch.id);
      undoItem!.click();
      await flushAsync();
      assert.equal(isSwitchMarkedAsLight(wallSwitch.id), false);
      toggleBtn.click();
      await flushAsync();
      // A helper read dodges the earlier `pendingHighRisk === null` narrowing.
      assert.equal(pendingHighRiskDeviceId(app), wallSwitch.id, "unmarked switch asks again");
    } finally {
      setSwitchLightMarkStorage(undefined);
    }
  });

  it("focuses a device without confirmation via menumijia://focus", async () => {
    const app = startDemoApp({ allowDirectURLControl: false });
    await flushAsync();
    const target = app.devices.find((d) => d.kind.kind === "climate") ?? app.devices[0]!;

    window.dispatchEvent(
      new window.CustomEvent("menumijia:open-url", {
        detail: `menumijia://focus?device=${encodeURIComponent(target.id)}`,
      }),
    );
    await flushAsync();

    assert.equal(app.expandedDeviceId, target.id);
    assert.equal(app.panelSearch.selectedDeviceId, target.id);
  });

  it("enforces fan percentage / preset parity, temperature step-snapping, color-temp clamping, cover power direction, and sensor focus", async () => {
    const app = startDemoApp({ allowDirectURLControl: true });
    await flushAsync();

    // 1) Fan percent=60 sends setFanPercentage, not setFanPresetMode
    const fan = app.devices.find((d) => d.kind.kind === "fan" && d.isOnline)!;
    assert.ok(fan, "demo home has fan");
    const fanCommands: DeviceCommand[] = [];
    const origApplyCommand = app.applyCommand.bind(app);
    app.applyCommand = async (cmd) => {
      fanCommands.push(cmd);
      return origApplyCommand(cmd);
    };

    await enqueueIncomingOpenUrl(
      app,
      `menumijia://fan?device=${encodeURIComponent(fan.id)}&percent=60`,
    );
    await flushAsync();
    assert.ok(
      fanCommands.some((c) => c.kind === "setFanPercentage" && (c as { percent: number }).percent === 60),
      "fan percent=60 sends setFanPercentage",
    );
    assert.equal(
      fanCommands.some((c) => c.kind === "setFanPresetMode" && (c as { presetMode: string }).presetMode === "60"),
      false,
      "does not send literal presetMode 60",
    );

    // 2) Fan preset matches case-insensitively
    fanCommands.length = 0;
    await enqueueIncomingOpenUrl(
      app,
      `menumijia://fan?device=${encodeURIComponent(fan.id)}&preset=level%201`,
    );
    await flushAsync();
    assert.ok(
      fanCommands.some((c) => c.kind === "setFanPresetMode"),
      "fan preset dispatches setFanPresetMode",
    );

    // 3) Temperature step-snapping (25.3 -> 25.5 on step 0.5)
    const climate = app.devices.find((d) => d.kind.kind === "climate" && d.isOnline)!;
    assert.ok(climate, "demo home has climate");
    const climateCommands: DeviceCommand[] = [];
    app.applyCommand = async (cmd) => {
      climateCommands.push(cmd);
      return origApplyCommand(cmd);
    };
    await enqueueIncomingOpenUrl(
      app,
      `menumijia://temperature?device=${encodeURIComponent(climate.id)}&celsius=25.3`,
    );
    await flushAsync();
    const tempCmd = climateCommands.find((c) => c.kind === "setClimateTemperature");
    assert.ok(tempCmd, "setClimateTemperature dispatched");
    assert.equal((tempCmd as { temperature: number }).temperature, 25.5, "snapped 25.3 to 25.5");

    // 4) Color-temp clamping
    const light = app.devices.find((d) => d.kind.kind === "light" && d.isOnline)!;
    assert.ok(light, "demo home has light");
    const lightCommands: DeviceCommand[] = [];
    app.applyCommand = async (cmd) => {
      lightCommands.push(cmd);
      return origApplyCommand(cmd);
    };
    await enqueueIncomingOpenUrl(
      app,
      `menumijia://color-temp?device=${encodeURIComponent(light.id)}&kelvin=2000`,
    );
    await flushAsync();
    const ctCmd = lightCommands.find((c) => c.kind === "setLightColorTemp");
    assert.ok(ctCmd, "setLightColorTemp dispatched");
    const spec = light.kind as { minKelvin: number; maxKelvin: number };
    assert.equal((ctCmd as { kelvin: number }).kelvin, spec.minKelvin, "clamped to minKelvin");

    // 5) Cover power?on=false while opening sends closeDescription (not pauseDescription!)
    const cover: SmartDevice = {
      id: "cover.living_curtain",
      name: "客厅窗帘",
      roomId: "r1",
      roomName: "客厅",
      model: "lumi.curtain.acn002",
      isOnline: true,
      kind: {
        kind: "cover",
        subtype: "curtain",
        entityId: "cover.living_curtain",
        positionPercent: 40,
        positionWritable: false,
        openDescription: "open",
        closeDescription: "close",
        pauseDescription: "pause",
        batteryPercent: 100,
        faultText: null,
        motion: "opening",
      },
    };
    app.devices.push(cover);
    const coverCommands: DeviceCommand[] = [];
    app.applyCommand = async (cmd) => {
      coverCommands.push(cmd);
      return origApplyCommand(cmd);
    };
    await enqueueIncomingOpenUrl(
      app,
      `menumijia://power?device=${encodeURIComponent(cover.id)}&on=false`,
    );
    await flushAsync();
    const coverCmd = coverCommands.find((c) => c.kind === "setSelectOption");
    assert.ok(coverCmd, "cover command sent");
    assert.equal(
      (coverCmd as { option: string }).option,
      (cover.kind as { closeDescription: string }).closeDescription,
      "closing while opening sends closeDescription, not pause",
    );

    // 6) Focus on a sensor card leaves expandedDeviceId === null (hasDetailDrawer === false)
    const sensor = app.devices.find((d) => d.kind.kind === "sensor")!;
    assert.ok(sensor, "demo home has sensor");
    app.expandedDeviceId = "something_else";
    window.dispatchEvent(
      new window.CustomEvent("menumijia:open-url", {
        detail: `menumijia://focus?device=${encodeURIComponent(sensor.id)}`,
      }),
    );
    await flushAsync();
    assert.equal(app.expandedDeviceId, null, "sensor card has no detail drawer so expandedDeviceId is null");
  });
});

describe("Desktop shell polish: Lock-screen guard, Launch at Login, Tray tooltip & Updater UI", () => {
  it("blocks manual and direct URL controls while workstation is locked, but exempts scheduled timer ticks", async () => {
    const app = startDemoApp({
      allowDirectURLControl: true,
      blockControlWhileLocked: true,
    });
    await flushAsync();
    const light = app.devices.find((d) => d.kind.kind === "light" && d.isOnline)!;
    const initialOn = light.kind.kind === "light" ? light.kind.isOn : false;

    workstationLocked = true;

    // 1) Manual command is blocked while locked.
    await app.executeSingleCommand(
      light,
      { kind: "setLightPower", entityId: light.id, isOn: !initialOn },
      "测试开关",
      { targetId: light.id, operation: { kind: "power", isOn: !initialOn } },
    );
    assert.equal(
      (app.devices.find((d) => d.id === light.id)!.kind as { isOn: boolean }).isOn,
      initialOn,
      "manual command blocked while locked",
    );
    assert.match(app.replyBanner?.text ?? "", /屏幕已锁定/);

    // 2) Direct URL command is ALSO blocked while locked.
    await enqueueIncomingOpenUrl(
      app,
      `menumijia://power?device=${encodeURIComponent(light.id)}&on=${!initialOn}`,
    );
    await flushAsync();
    assert.equal(
      (app.devices.find((d) => d.id === light.id)!.kind as { isOn: boolean }).isOn,
      initialOn,
      "URL command blocked while locked",
    );
    assert.equal(app.replyBanner?.isError, true);

    // 3) Clicking "Run Now" on a missed timer is blocked while locked and retains the missed entry.
    const missedItem = {
      id: "missed_1",
      command: `关闭${light.name}`,
      delaySeconds: 60,
      fireTimestampMs: Date.now() - 120_000,
      reply: "已错过",
      intents: [{ targetId: light.id, operation: { kind: "power" as const, isOn: !initialOn } }],
    };
    app.missedScheduledCommands = [missedItem];
    confirmMissedScheduledCommand(app, "missed_1");
    await flushAsync();
    assert.equal(
      (app.devices.find((d) => d.id === light.id)!.kind as { isOn: boolean }).isOn,
      initialOn,
      "missed timer Run Now blocked while locked",
    );
    assert.equal(app.missedScheduledCommands.length, 1, "missed timer kept in queue while locked");

    // 4) Due timer firing on schedule in startTimerLoop stays exempt while workstation is locked!
    const nowMs = Date.now();
    app.scheduledCommands = [
      {
        id: "due_1",
        command: `切换${light.name}`,
        delaySeconds: 10,
        fireTimestampMs: nowMs - 500,
        reply: "定时触发",
        intents: [{ targetId: light.id, operation: { kind: "power" as const, isOn: !initialOn } }],
      },
    ];
    runWithScheduledTimerTickExemption(() => processScheduledCommands(app, nowMs));
    await flushAsync();
    assert.equal(
      (app.devices.find((d) => d.id === light.id)!.kind as { isOn: boolean }).isOn,
      !initialOn,
      "scheduled timer tick executes even while workstation is locked",
    );
  });

  it("toggles Launch at Login via Tauri immediately and rolls back on failure, updates dynamic tray tooltip", async () => {
    const app = startDemoApp();
    await flushAsync();

    const tooltipCall = tauriCalls.find((c) => c.cmd === "set_tray_tooltip");
    assert.ok(tooltipCall, "dynamic tray tooltip synced on render");
    const expectedSummary = formatDynamicTraySummary(app.computedEnvironmentReadings, app.devices);
    assert.equal(tooltipCall.args?.summary, expectedSummary);
    assert.ok(expectedSummary && expectedSummary.includes("°C"));

    element("#btn-settings").click();
    await flushAsync();

    const launchInput = field("#settings-launch-at-login");
    assert.equal(launchInput.checked, false);

    // Toggle ON -> invokes set_launch_at_login(true).
    tauriCalls = [];
    launchInput.checked = true;
    launchInput.dispatchEvent(new window.Event("change", { bubbles: true }));
    await flushAsync();
    assert.equal(app.settings.launchAtLogin, true);
    assert.deepEqual(
      tauriCalls.find((c) => c.cmd === "set_launch_at_login")?.args,
      { enabled: true },
    );

    // Simulate OS error -> rolls back setting and surfaces error banner.
    failLaunchAtLogin = true;
    field("#settings-launch-at-login").checked = false;
    field("#settings-launch-at-login").dispatchEvent(new window.Event("change", { bubbles: true }));
    await flushAsync();
    assert.equal(app.settings.launchAtLogin, true, "rolled back on registry write failure");
    assert.equal(app.replyBanner?.isError, true);
  });

  it("renders streaming update download progress and XSS-safe Markdown release notes", async () => {
    const html = renderReleaseNotesMarkdown(
      [
        "## 新功能",
        "- 支持 `menumijia://` **外部链接** 控制",
        "- 拦截 `<script>alert(1)</script>` 与 <img src=x onerror=alert(1)>",
        "",
        "普通说明段落",
      ].join("\n"),
    );
    assert.ok(html.includes('<h5 class="cc-md-heading">新功能</h5>'));
    assert.ok(html.includes("<code>menumijia://</code>"));
    assert.ok(html.includes("<strong>外部链接</strong>"));
    assert.ok(!html.includes("<script>"), "raw <script> tag must be escaped");
    assert.ok(!html.includes("<img "), "raw <img> tag must be escaped");
    assert.ok(html.includes("&lt;img src=x onerror=alert(1)&gt;"));

    const app = startDemoApp();
    app.availableUpdate = {
      version: "9.9.0",
      tag: "v9.9.0",
      htmlURL: "https://github.com/jryang2026-code/MenuBarHome/releases/tag/v9.9.0",
      notes: "### 更新项\n- 分块进度显示",
      installerAsset: {
        name: "MenuBarHome_9.9.0_x64-setup.exe",
        downloadUrl: "https://github.com/jryang2026-code/MenuBarHome/releases/download/v9.9.0/setup.exe",
        sizeBytes: 10 * 1024 * 1024,
        manifestUrl: "https://github.com/jryang2026-code/MenuBarHome/releases/download/v9.9.0/manifest.json",
      },
    };
    app.isInstallingUpdate = true;
    app.activeSheet = "settings";
    app.settingsTab = "about";
    app.render();

    window.dispatchEvent(
      new window.CustomEvent("menumijia:update-progress", {
        detail: {
          downloadedBytes: 5 * 1024 * 1024,
          totalBytes: 10 * 1024 * 1024,
          bytesPerSec: 2.5 * 1024 * 1024,
        },
      }),
    );
    await flushAsync();

    const progressWrap = element("[data-update-progress]");
    const bar = progressWrap.querySelector("progress");
    assert.equal(bar?.getAttribute("value"), "50");
    assert.match(progressWrap.textContent ?? "", /5\.0 MB \/ 10\.0 MB \(50%\)/);
    assert.match(progressWrap.textContent ?? "", /2\.5 MB\/s/);
    assert.ok(element(".cc-update-notes").querySelector("ul.cc-md-list"));
  });
});

describe("Queued external URLs: data-source switch, hidden panel & lock probes", () => {
  it("drops a queued link when the data source switches, even with direct URL control enabled", async () => {
    const app = startDemoApp({ allowDirectURLControl: false });
    await flushAsync();
    const light = app.devices.find((d) => d.kind.kind === "light" && d.isOnline)!;
    const initialOn = light.kind.kind === "light" ? light.kind.isOn : false;

    // 1) The first link parks on the confirmation modal and holds the queue.
    const firstRun = enqueueIncomingOpenUrl(
      app,
      `menumijia://power?device=${encodeURIComponent(light.id)}&on=${!initialOn}`,
    );
    await flushAsync();
    assert.ok(document.querySelector(".cc-prompt"), "the first link is waiting on the prompt");

    // 2) The second link arrives behind it with direct control enabled: it must not run against the new home.
    app.settings.allowDirectURLControl = true;
    const secondRun = enqueueIncomingOpenUrl(
      app,
      `menumijia://power?device=${encodeURIComponent(light.id)}&on=${!initialOn}`,
    );
    await flushAsync();

    switchSource(app, "test-source-switch");
    app.render();
    await firstRun;
    await secondRun;
    await flushAsync();

    assert.equal(document.querySelector(".cc-prompt"), null, "the prompt is cleared by the switch");
    assert.equal(
      (app.devices.find((d) => d.id === light.id)!.kind as { isOn: boolean }).isOn,
      initialOn,
      "neither queued link touched the device after the source switch",
    );
  });

  it("refuses to park a confirmation prompt while the panel is already hidden", async () => {
    const app = startDemoApp({ allowDirectURLControl: false });
    await flushAsync();
    const light = app.devices.find((d) => d.kind.kind === "light" && d.isOnline)!;
    const initialOn = light.kind.kind === "light" ? light.kind.isOn : false;

    const firstRun = enqueueIncomingOpenUrl(
      app,
      `menumijia://power?device=${encodeURIComponent(light.id)}&on=${!initialOn}`,
    );
    const secondRun = enqueueIncomingOpenUrl(
      app,
      `menumijia://toggle?device=${encodeURIComponent(light.id)}`,
    );
    await flushAsync();
    assert.ok(document.querySelector(".cc-prompt"), "the first link is waiting on the prompt");

    // The panel goes away: the on-screen prompt and the link queued behind it both have to stop.
    Object.defineProperty(document, "visibilityState", { value: "hidden", configurable: true });
    document.dispatchEvent(new window.Event("visibilitychange"));
    app.render();
    await firstRun;
    await secondRun;
    await flushAsync();

    assert.equal(document.querySelector(".cc-prompt"), null, "no prompt survives the hidden panel");
    assert.equal(
      (app.devices.find((d) => d.id === light.id)!.kind as { isOn: boolean }).isOn,
      initialOn,
      "a link that needs confirmation never runs while the panel is hidden",
    );

    // A link arriving while the panel is *already* hidden must be refused outright rather than
    // parked offscreen waiting for an answer that can never come.
    const lateRun = enqueueIncomingOpenUrl(
      app,
      `menumijia://power?device=${encodeURIComponent(light.id)}&on=${!initialOn}`,
    );
    await flushAsync();
    assert.equal(document.querySelector(".cc-prompt"), null, "the late link never opened a prompt");
    await lateRun;
    await flushAsync();
    assert.equal(document.querySelector(".cc-prompt"), null, "the late link left no prompt behind");
    assert.equal(
      (app.devices.find((d) => d.id === light.id)!.kind as { isOn: boolean }).isOn,
      initialOn,
      "the late link did not control a device behind an invisible prompt",
    );
  });

  it("keeps a missed timer on screen and on disk while the lock probe is in flight or locked", async () => {
    const app = startDemoApp({
      blockControlWhileLocked: true,
    });
    await flushAsync();
    const light = app.devices.find((d) => d.kind.kind === "light" && d.isOnline)!;
    const initialOn = light.kind.kind === "light" ? light.kind.isOn : false;

    app.missedScheduledCommands = [
      {
        id: "missed_gate",
        command: `关闭${light.name}`,
        delaySeconds: 60,
        fireTimestampMs: Date.now() - 120_000,
        reply: "已错过",
        intents: [{ targetId: light.id, operation: { kind: "power" as const, isOn: !initialOn } }],
      },
    ];
    assert.equal(app.scheduledCommandStore.persist(), true);
    const persistedBefore = localStorage.getItem(SCHEDULED_COMMANDS_STORAGE_KEY);
    assert.ok(persistedBefore?.includes("missed_gate"), "the timer starts persisted");

    // 1) The lock probe never answers: nothing may be removed while it is still in flight.
    let releaseLockProbe: () => void = () => {};
    lockProbeGate = new Promise<void>((resolve) => {
      releaseLockProbe = resolve;
    });
    const pendingConfirm = confirmMissedScheduledCommand(app, "missed_gate");
    await flushAsync();
    assert.equal(app.missedScheduledCommands.length, 1, "still listed while the probe hangs");
    assert.equal(
      localStorage.getItem(SCHEDULED_COMMANDS_STORAGE_KEY),
      persistedBefore,
      "still on disk while the probe hangs",
    );

    // 2) The probe answers "locked": the run is refused and the entry survives for a retry.
    workstationLocked = true;
    releaseLockProbe();
    lockProbeGate = null;
    await pendingConfirm;
    await flushAsync();
    assert.equal(app.missedScheduledCommands.map((c) => c.id).join(), "missed_gate");
    assert.equal(
      localStorage.getItem(SCHEDULED_COMMANDS_STORAGE_KEY),
      persistedBefore,
      "a locked refusal does not rewrite the stored timer away",
    );
    assert.equal(
      (app.devices.find((d) => d.id === light.id)!.kind as { isOn: boolean }).isOn,
      initialOn,
      "a locked refusal never actuates the device",
    );

    // 3) Unlocked, the very same entry runs and leaves both the list and the disk.
    workstationLocked = false;
    await confirmMissedScheduledCommand(app, "missed_gate");
    await flushAsync();
    assert.equal(app.missedScheduledCommands.length, 0, "the confirmed timer is consumed");
    assert.equal(
      (app.devices.find((d) => d.id === light.id)!.kind as { isOn: boolean }).isOn,
      !initialOn,
      "confirming after unlock runs the timer",
    );
    assert.equal(
      localStorage.getItem(SCHEDULED_COMMANDS_STORAGE_KEY)?.includes("missed_gate") ?? false,
      false,
      "the consumed timer is gone from disk too",
    );
  });

  it("URL scene=allOff excludes garage door and curtain covers even when legacy allOffOverrides has true", async () => {
    const app = startDemoApp({
      allowDirectURLControl: true,
      allOffOverrides: {
        "cover.garage_door": true,
        "cover.curtain": true,
      },
    });
    await flushAsync();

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
        positionPercent: 80,
        positionWritable: true,
        openDescription: "Open",
        closeDescription: "Close",
        pauseDescription: "Pause",
        batteryPercent: null,
        faultText: null,
        motion: "stopped",
      },
    };
    const lamp: SmartDevice = {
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
        brightnessPercent: 75,
        colorTempKelvin: 4000,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      },
    };
    app.devices = [garageDoor, curtain, lamp];
    app.render();
    await flushAsync();

    await enqueueIncomingOpenUrl(
      app,
      "menumijia://scene?name=allOff",
    );
    await flushAsync();

    const updatedGarage = app.devices.find((d) => d.id === "cover.garage_door")!;
    const updatedCurtain = app.devices.find((d) => d.id === "cover.curtain")!;
    const updatedLamp = app.devices.find((d) => d.id === "light.living")!;
    assert.equal(updatedGarage.kind.kind === "cover" ? updatedGarage.kind.positionPercent : null, 100);
    assert.equal(updatedCurtain.kind.kind === "cover" ? updatedCurtain.kind.positionPercent : null, 80);
    assert.equal(updatedLamp.kind.kind === "light" ? updatedLamp.kind.isOn : true, false);
    assert.equal(app.settings.allOffOverrides["cover.garage_door"], true, "old override is preserved");
  });

  it("dispatches cover-position (confirming garage/window even at 0%) and media controls", async () => {
    const app = startDemoApp({ allowDirectURLControl: true });
    await flushAsync();
    const mkCover = (id: string, name: string, subtype: "curtain" | "garage-door" | "window-opener", pos: number): SmartDevice => ({
      id, name, roomId: "living", roomName: "客厅", model: `lumi.${subtype}`, isOnline: true,
      kind: { kind: "cover", entityId: id, subtype, positionPercent: pos, positionWritable: true, openDescription: "Open", closeDescription: "Close", pauseDescription: null, batteryPercent: null, faultText: null, motion: "stopped" },
    });
    const tv: SmartDevice = { id: "tv.living", name: "客厅电视", roomId: "living", roomName: "客厅", model: "xiaomi.tv.s1", isOnline: true, kind: { kind: "tv", mediaEntityId: "media_player.tv", remoteEntityId: null, state: "on", volumePercent: 40, volumeWritable: true, isMuted: false, muteSwitchEntityId: "switch.tv_mute", currentSource: null, availableSources: [], turnOnButtonId: null, isScreenOff: false, playback: { state: "paused", title: null, subtitle: null, appName: null, artworkURL: null, durationSec: null, positionSec: null, positionUpdatedAt: null, playbackRate: 1, canPlayPause: true, canSeek: false, canSkipTrack: false } } };
    app.devices = [mkCover("cover.curtain", "客厅窗帘", "curtain", 80), mkCover("cover.garage", "车库门", "garage-door", 100), mkCover("cover.window", "书房开窗器", "window-opener", 60), tv];
    app.render(); await flushAsync();

    await enqueueIncomingOpenUrl(app, "menumijia://cover-position?device=cover.curtain&percent=45");
    await flushAsync();
    assert.equal(app.devices[0]?.kind.kind === "cover" ? app.devices[0].kind.positionPercent : null, 45);
    for (const hazardousId of ["cover.garage", "cover.window"]) {
      await enqueueIncomingOpenUrl(app, `menumijia://cover-position?device=${hazardousId}&percent=0`);
      await flushAsync();
      assert.equal(pendingHighRiskDeviceId(app), hazardousId);
      assert.equal(app.replyBanner?.isError, true);
      app.pendingHighRisk = null;
    }

    const sent: DeviceCommand[] = [];
    const origApply = app.applyCommand.bind(app);
    app.applyCommand = async (cmd: DeviceCommand, readBack?: boolean) => { sent.push(cmd); return origApply(cmd, readBack); };
    await enqueueIncomingOpenUrl(app, "menumijia://volume?device=tv.living&percent=35");
    await enqueueIncomingOpenUrl(app, "menumijia://mute?device=tv.living&muted=true");
    const afterMute = sent.length;
    await enqueueIncomingOpenUrl(app, "menumijia://mute?device=tv.living&muted=true");
    assert.equal(sent.length, afterMute, "repeat mute is an idempotent no-op");
    await enqueueIncomingOpenUrl(app, "menumijia://media-play-pause?device=tv.living");
    assert.ok(sent.some((c) => c.kind === "mediaSetVolume" && Math.abs(c.level - 0.35) < 1e-6));
    assert.ok(sent.some((c) => c.kind === "setSwitch" && c.entityId === "switch.tv_mute" && c.isOn === true));
    assert.ok(sent.some((c) => c.kind === "mediaPlayPause" && c.entityId === "media_player.tv"));
  });
});
