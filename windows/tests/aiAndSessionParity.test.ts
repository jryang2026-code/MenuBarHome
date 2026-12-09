import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import {
  clickElement as click,
  closeTestWindow,
  deferred,
  element,
  installCssEscape,
  mountTestWindow,
  suppressDailyUpdateCheck,
} from "./uiHarness.js";
import {
  makeClimateDevice,
  makeLightDevice,
  makeVacuumDevice,
  type ClimateFixtureOptions,
  type LightFixtureOptions,
} from "./helpers/fixtures.js";
import {
  IntentValidator,
} from "../src/core/assistant.js";
import { inverseCommands } from "../src/core/commandEffects.js";
import {
  HomeAssistantSynthesizer,
  homeAssistantIdentity,
  parseCachedHAHome,
} from "../src/core/homeAssistant.js";
import { setLanguage } from "../src/core/i18n.js";
import { MiAccountLogin, isTrustedXiaomiLoginRedirect, regionCodeFromLoginLocation } from "../src/core/miCloud/accountLogin.js";
import { MiCloudError, MI_SESSION_WARNING_LEAD_MS, miSessionExpiryState, type HttpResponse } from "../src/core/miCloud/session.js";
import type { DeviceCommand, SmartDevice } from "../src/core/models.js";
import { availableQuickActions, planQuickAction } from "../src/core/quickActions.js";
import { CredentialVault, parseMiSession, serializeMiSession } from "../src/core/secureStore.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { assertMissing } from "./dom.js";

let dom: Window;

const makeLight = (overrides: LightFixtureOptions = {}): SmartDevice =>
  makeLightDevice({
    name: "书房吸顶灯",
    model: "yeelink.light.ceiling22",
    entityId: `light.${overrides.id ?? "study"}`,
    colorTempKelvin: 4200,
    availableEffects: ["Day", "Night", "Reading"],
    brightnessWritable: true,
    colorWritable: true,
    ...overrides,
  });

const makeClimate = (
  overrides: Omit<ClimateFixtureOptions, "availableModes"> & { availableModes?: readonly string[] } = {},
): SmartDevice => {
  const { availableModes, ...rest } = overrides;
  return makeClimateDevice({
    entityId: overrides.id ?? "climate.bedroom",
    availableModes: availableModes ? [...availableModes] : ["off", "cool", "heat", "dry", "fan_only", "auto"],
    ...rest,
  });
};

const makeVacuum = (status: string): SmartDevice =>
  makeVacuumDevice({ entityId: "vacuum.main", status, battery: 92, currentMode: null, availableModes: [] });

beforeEach(() => {
  dom = mountTestWindow();
  installCssEscape();
  setLanguage("zh-Hans");
  suppressDailyUpdateCheck();
});

afterEach(async () => {
  await closeTestWindow(dom);
});

describe("Real-mode built-in QuickActions & bidirectional undo (#1)", () => {
  it("renders built-in QuickActions in xiaomiCloud and homeAssistant modes (with HA scenes) scoped to controllable devices", () => {
    const light = makeLight({ id: "l1", roomId: "study", roomName: "书房", isOn: false });
    const ac = makeClimate({ id: "c1", roomId: "bed", roomName: "主卧", isOn: true });
    assert.deepEqual(
      availableQuickActions([light, ac]).map((a) => a.id),
      ["lightsOff", "softNightLight", "climateSleepOff"],
    );
    assert.deepEqual(
      availableQuickActions([makeLight({ brightnessWritable: false, colorWritable: false })]).map(
        (a) => a.id,
      ),
      ["lightsOff"],
    );

    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "homeAssistant",
        hasCompletedOnboarding: true,
        showQuickActionsBar: true,
      }),
    );
    const app = new MenuMijiaWindowsApp(element("#app"));
    app.refreshDevices = async () => {};
    app.refreshHADevices = async () => {};
    app.devices = [light, ac];
    app.scenes = [{ id: "scene.movie", name: "观影模式", entityId: "scene.movie" }];
    app.render();

    const sceneCmds = [...document.querySelectorAll<HTMLElement>("[data-scene-cmd]")].map(
      (el) => el.dataset.sceneCmd,
    );
    assert.deepEqual(sceneCmds, ["quick:lightsOff", "quick:softNightLight", "quick:climateSleepOff"]);
    assert.ok(document.querySelector('[data-ha-scene="scene.movie"]'));

    // Scoping to the study room hides climateSleepOff because the AC lives in the bedroom.
    app.selectRoom("study", "书房");
    app.render();
    const studyCmds = [...document.querySelectorAll<HTMLElement>("[data-scene-cmd]")].map(
      (el) => el.dataset.sceneCmd,
    );
    assert.deepEqual(studyCmds, ["quick:lightsOff", "quick:softNightLight"]);
  });

  it("executes softNightLight on a previously-off preferred light and restores its exact pre-action state on undo", async () => {
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "xiaomiCloud",
        hasCompletedOnboarding: true,
        miSession: {
          userId: "88880001",
          cUserId: "",
          ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
          serviceToken: "tok",
          passToken: "",
          region: "cn",
        },
      }),
    );
    const app = new MenuMijiaWindowsApp(element("#app"));
    const firstOff = makeLight({
      id: "l1",
      name: "客厅主灯",
      isOn: false,
      brightnessPercent: 90,
      colorTempKelvin: 5600,
    });
    const preferredOff = makeLight({
      id: "l2",
      name: "床头夜灯",
      isOn: false,
      brightnessPercent: 65,
      colorTempKelvin: 4800,
    });
    app.devices = [firstOff, preferredOff];
    app.lastManuallyUsedLightId = "l2";

    const sent: DeviceCommand[] = [];
    app.applyCommand = async (cmd) => {
      sent.push(cmd);
      const target = app.devices.find((d) => d.kind.kind === "light" && d.kind.entityId === cmd.entityId);
      if (target && target.kind.kind === "light") {
        if (cmd.kind === "setLightBrightness") {
          target.kind = { ...target.kind, isOn: true, brightnessPercent: cmd.percent };
        } else if (cmd.kind === "setLightColorTemp") {
          target.kind = { ...target.kind, isOn: true, colorTempKelvin: cmd.kelvin };
        } else if (cmd.kind === "setLightPower") {
          target.kind = { ...target.kind, isOn: cmd.isOn };
        }
      }
      return true;
    };
    app.render();

    await click('[data-scene-cmd="quick:softNightLight"]');
    await setImmediate();

    assert.deepEqual(sent, [
      { kind: "setLightBrightness", entityId: "light.l2", percent: 15 },
      { kind: "setLightColorTemp", entityId: "light.l2", kelvin: 2700 },
    ]);
    assert.ok(app.devices[1]!.kind.kind === "light" && app.devices[1]!.kind.isOn);
    assert.equal(app.devices[1]!.kind.brightnessPercent, 15);
    assert.ok(document.querySelector("#btn-undo"));

    sent.length = 0;
    await click("#btn-undo");
    await setImmediate();

    assert.deepEqual(sent, [{ kind: "setLightPower", entityId: "light.l2", isOn: false }]);
    assert.ok(app.devices[1]!.kind.kind === "light");
    assert.equal(app.devices[1]!.kind.isOn, false);
    assert.equal(app.devices[1]!.kind.brightnessPercent, 65);
    assert.equal(app.devices[1]!.kind.colorTempKelvin, 4800);
  });

  it("undoes only reported night light settings and restores the prior effect last", async () => {
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "demo", hasCompletedOnboarding: true }));
    const app = new MenuMijiaWindowsApp(element("#app"));
    app.devices = [makeLight({ id: "l1", brightnessPercent: null, colorTempKelvin: 4200, currentEffect: "Reading" })];
    const { executeBuiltInQuickAction } = await import("../src/ui/speechGuard.js");

    const sent: DeviceCommand[] = [];
    app.applyCommand = async (cmd) => {
      sent.push(cmd);
      const target = app.devices[0]!;
      if (target.kind.kind === "light") {
        if (cmd.kind === "setLightBrightness") target.kind.brightnessPercent = cmd.percent;
        if (cmd.kind === "setLightColorTemp") {
          target.kind.colorTempKelvin = cmd.kelvin;
          target.kind.currentEffect = null;
        }
        if (cmd.kind === "setLightEffect") target.kind.currentEffect = cmd.effect;
      }
      return true;
    };

    await executeBuiltInQuickAction(app, "softNightLight");
    assert.match(app.replyBanner?.text ?? "", /原值未知/);
    assert.ok(app.lastUndoAction);
    sent.length = 0;
    await app.performUndo();
    assert.deepEqual(sent, [
      { kind: "setLightColorTemp", entityId: "light.l1", kelvin: 4200 },
      { kind: "setLightEffect", entityId: "light.l1", effect: "Reading" },
    ]);
    assert.ok(app.devices[0]!.kind.kind === "light");
    assert.equal(app.devices[0]!.kind.brightnessPercent, 15, "do not fake the unknown previous brightness on the card");
    assert.equal(app.devices[0]!.kind.currentEffect, "Reading");
    assert.match(app.replyBanner?.text ?? "", /原值已知/);
  });

  it("offers no night light undo when both prior settings are unknown, and undoes only accepted writes", async () => {
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "demo", hasCompletedOnboarding: true }));
    const app = new MenuMijiaWindowsApp(element("#app"));
    app.devices = [makeLight({ id: "l1", brightnessPercent: null, colorTempKelvin: null })];
    const { executeBuiltInQuickAction } = await import("../src/ui/speechGuard.js");
    app.applyCommand = async () => true;
    app.lastUndoAction = {
      summary: "older action",
      steps: [{ deviceId: "l1", commands: [{ kind: "setLightPower", entityId: "light.l1", isOn: false }] }],
      expiresAtMs: Date.now() + 10_000,
    };
    await executeBuiltInQuickAction(app, "softNightLight");
    const unsupportedUndo = app.lastUndoAction;
    assert.equal(unsupportedUndo, null, "an older action's undo must not stay next to this result");
    assert.match(app.replyBanner?.text ?? "", /原值未知/);

    app.devices = [makeLight({ id: "l1", brightnessPercent: 55, colorTempKelvin: 4200, currentEffect: "Reading" })];
    app.applyCommand = async (cmd) => cmd.kind !== "setLightColorTemp";
    await executeBuiltInQuickAction(app, "softNightLight");
    assert.deepEqual(app.lastUndoAction?.steps[0]?.commands, [
      { kind: "setLightBrightness", entityId: "light.l1", percent: 55 },
    ]);
  });

  it("gates Home Assistant Soft Night Light on advertised supported_color_modes and preserves cached capability flags", async () => {
    const baseSnapshot = {
      areas: [{ area_id: "living", name: "客厅" }],
      devices: [
        { id: "ha_onoff", name: "玄关筒灯", area_id: "living", model: "ha.light.onoff" },
        { id: "ha_dim", name: "走廊调光灯", area_id: "living", model: "ha.light.dim" },
        { id: "ha_rgb", name: "氛围灯带", area_id: "living", model: "ha.light.rgb" },
      ],
      entities: [
        { entity_id: "light.entry_onoff", device_id: "ha_onoff" },
        { entity_id: "light.hall_dim", device_id: "ha_dim" },
        { entity_id: "light.strip_rgb", device_id: "ha_rgb" },
      ],
      states: [
        {
          entity_id: "light.entry_onoff",
          state: "on",
          attributes: { supported_color_modes: ["onoff"], color_mode: "onoff" } as Record<string, unknown>,
        },
        {
          entity_id: "light.hall_dim",
          state: "on",
          attributes: {
            supported_color_modes: ["brightness"],
            color_mode: "brightness",
            brightness: 204,
          },
        },
        {
          entity_id: "light.strip_rgb",
          state: "on",
          attributes: {
            supported_color_modes: ["hs"],
            color_mode: "hs",
            brightness: 180,
          },
        },
      ],
    };

    const incapableHome = HomeAssistantSynthesizer.synthesize(baseSnapshot);
    const [onOffLight, dimLight, rgbLight] = incapableHome.devices;
    assert.ok(onOffLight?.kind.kind === "light");
    assert.equal(onOffLight.kind.brightnessWritable, false);
    assert.equal(onOffLight.kind.colorWritable, false);
    assert.ok(dimLight?.kind.kind === "light");
    assert.equal(dimLight.kind.brightnessWritable, undefined);
    assert.equal(dimLight.kind.colorWritable, false);
    // HA emulates `color_temp_kelvin` on hs/xy/rgb lights, so an RGB-only strip keeps its
    // colour-temperature control and can take Soft Night Light.
    assert.ok(rgbLight?.kind.kind === "light");
    assert.equal(rgbLight.kind.brightnessWritable, undefined);
    assert.equal(rgbLight.kind.colorWritable, undefined);
    assert.deepEqual(
      planQuickAction("softNightLight", incapableHome.devices).targets.map((t) => t.deviceId),
      ["ha_rgb"],
    );

    // On/off-only and brightness-only lights cannot take a colour temperature at all.
    const incapableOnly = incapableHome.devices.filter((d) => d.id !== "ha_rgb");
    assert.deepEqual(
      availableQuickActions(incapableOnly).map((a) => a.id),
      ["lightsOff"],
    );
    assert.equal(planQuickAction("softNightLight", incapableOnly).targets.length, 0);

    // Add a tunable-white HA light (currently OFF while incapable lights are ON).
    // Only the on/off and brightness-only lights stay on here; the RGB strip can take Soft Night
    // Light and is covered above.
    const mixedSnapshot = structuredClone(baseSnapshot);
    mixedSnapshot.devices = mixedSnapshot.devices.filter((d) => d.id !== "ha_rgb");
    mixedSnapshot.entities = mixedSnapshot.entities.filter((e) => e.device_id !== "ha_rgb");
    mixedSnapshot.states = mixedSnapshot.states.filter((s) => s.entity_id !== "light.strip_rgb");
    mixedSnapshot.devices.push({
      id: "ha_ct",
      name: "床头护眼灯",
      area_id: "living",
      model: "ha.light.ct",
    });
    mixedSnapshot.entities.push({ entity_id: "light.bedside_ct", device_id: "ha_ct" });
    mixedSnapshot.states.push({
      entity_id: "light.bedside_ct",
      state: "off",
      attributes: {
        supported_color_modes: ["color_temp", "hs"],
        min_color_temp_kelvin: 2700,
        max_color_temp_kelvin: 6500,
      },
    });

    const mixedHome = HomeAssistantSynthesizer.synthesize(mixedSnapshot);
    const identity = homeAssistantIdentity("http://localhost:8123", "ha-tok");
    assert.ok(identity);
    assert.deepEqual(parseCachedHAHome({ identity, home: mixedHome }), {
      identity,
      home: mixedHome,
    });
    assert.equal(
      parseCachedHAHome({
        identity,
        home: {
          ...mixedHome,
          devices: [
            {
              ...mixedHome.devices[0]!,
              kind: { ...mixedHome.devices[0]!.kind, brightnessWritable: "nope" },
            },
          ],
        },
      }),
      null,
    );

    assert.deepEqual(
      availableQuickActions(mixedHome.devices).map((a) => a.id),
      ["lightsOff", "softNightLight"],
    );
    const planned = planQuickAction("softNightLight", mixedHome.devices);
    assert.deepEqual(
      planned.targets.map((t) => t.deviceId),
      ["ha_ct"],
      "softNightLight must skip active incapable lights and pick the tunable-white light",
    );

    // End-to-end Home Assistant app execution + failed quick-action undo preservation.
    const executedCalls: Array<Record<string, unknown>> = [];
    let failWrites = false;
    const invoke = async (command: string, args: Record<string, unknown> = {}) => {
      if (command === "secure_store_get") {
        return args.name === "ha_token" ? "ha-tok" : null;
      }
      if (command === "ha_snapshot") {
        return structuredClone(mixedSnapshot);
      }
      if (command === "ha_execute") {
        if (failWrites) throw new Error("HA write rejected");
        executedCalls.push(args.command as Record<string, unknown>);
        return null;
      }
      return null;
    };
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: { invoke },
      configurable: true,
    });
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "homeAssistant",
        haBaseURL: "http://localhost:8123",
        hasCompletedOnboarding: true,
        showQuickActionsBar: true,
      }),
    );

    const app = new MenuMijiaWindowsApp(element("#app"));
    for (let i = 0; i < 6 && !document.querySelector('[data-scene-cmd="quick:softNightLight"]'); i += 1) {
      await setImmediate();
    }
    assert.ok(document.querySelector('[data-scene-cmd="quick:softNightLight"]'));

    await click('[data-scene-cmd="quick:softNightLight"]');
    await setImmediate();

    assert.deepEqual(executedCalls, [
      {
        domain: "light",
        service: "turn_on",
        entity_id: "light.bedside_ct",
        data: { brightness_pct: 15 },
      },
      {
        domain: "light",
        service: "turn_on",
        entity_id: "light.bedside_ct",
        data: { color_temp_kelvin: 2700 },
      },
    ]);
    const savedUndo = app.lastUndoAction;
    assert.ok(savedUndo);

    // If a subsequent QuickAction completely fails, the earlier valid undo action stays intact.
    failWrites = true;
    await click('[data-scene-cmd="quick:lightsOff"]');
    await setImmediate();
    assert.equal(app.lastUndoAction, savedUndo);
  });
});

describe("IntentValidator alias normalization (#2)", () => {
  it("normalizes Chinese light-effect aliases, HVAC mode aliases, and unknown brightness step base 100", () => {
    const lamp = makeLight({
      isOn: true,
      brightnessPercent: null,
      availableEffects: ["Day", "Night"],
    });
    assert.deepEqual(
      IntentValidator.normalize({ kind: "lightEffect", effect: "月光" }, lamp),
      { kind: "lightEffect", effect: "Night" },
    );
    assert.deepEqual(
      IntentValidator.normalize({ kind: "lightEffect", effect: "日光模式" }, lamp),
      { kind: "lightEffect", effect: "Day" },
    );
    // HA lights advertising literal "Moonlight" / "Daylight" keep their advertised effect names.
    const haLamp = makeLight({
      isOn: true,
      availableEffects: ["Moonlight", "Daylight"],
    });
    assert.deepEqual(
      IntentValidator.normalize({ kind: "lightEffect", effect: "Moonlight" }, haLamp),
      { kind: "lightEffect", effect: "Moonlight" },
    );
    assert.deepEqual(
      IntentValidator.normalize({ kind: "lightEffect", effect: "Daylight" }, haLamp),
      { kind: "lightEffect", effect: "Daylight" },
    );
    assert.deepEqual(
      IntentValidator.normalize({ kind: "brightnessStep", delta: -20 }, lamp),
      { kind: "brightness", percent: 80 },
    );

    const ac = makeClimate({ isOn: true, hvacMode: "cool" });
    assert.deepEqual(
      IntentValidator.normalize({ kind: "hvacMode", mode: "fan" }, ac),
      { kind: "hvacMode", mode: "fan_only" },
    );
    assert.deepEqual(
      IntentValidator.normalize({ kind: "hvacMode", mode: "heat_cool" }, ac),
      { kind: "hvacMode", mode: "auto" },
    );
    const haAc = makeClimate({
      isOn: true,
      hvacMode: "cool",
      availableModes: ["off", "cool", "heat_cool", "fan"],
    });
    assert.deepEqual(
      IntentValidator.normalize({ kind: "hvacMode", mode: "fan" }, haAc),
      { kind: "hvacMode", mode: "fan" },
    );
    assert.deepEqual(
      IntentValidator.normalize({ kind: "hvacMode", mode: "heat_cool" }, haAc),
      { kind: "hvacMode", mode: "heat_cool" },
    );
  });
});

describe("Concurrent multi-device intent execution & vacuum undo (#2)", () => {
  it("dispatches multi-device intents concurrently via Promise.allSettled and populates vacuum undo", async () => {
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({ connectionMode: "demo", hasCompletedOnboarding: true }),
    );
    const app = new MenuMijiaWindowsApp(element("#app"));
    const l1 = makeLight({ id: "l1", name: "书房灯", isOn: true });
    const vac = makeVacuum("docked");
    app.devices = [l1, vac];

    assert.deepEqual(
      inverseCommands(vac, { kind: "vacuumAction", entityId: "vacuum.main", action: "start" }),
      [{ kind: "vacuumAction", entityId: "vacuum.main", action: "returnToBase" }],
    );
    assert.deepEqual(
      inverseCommands(makeVacuum("cleaning"), {
        kind: "vacuumAction",
        entityId: "vacuum.main",
        action: "returnToBase",
      }),
      [{ kind: "vacuumAction", entityId: "vacuum.main", action: "start" }],
    );

    const secondStarted = deferred<void>();
    const releaseFirst = deferred<void>();
    const startedOrder: string[] = [];

    app.applyCommand = async (cmd) => {
      startedOrder.push(cmd.entityId);
      if (cmd.entityId === "light.l1") {
        // Would deadlock under serial for..of if vacuum.main had not started concurrently!
        await secondStarted.promise;
        await releaseFirst.promise;
      } else if (cmd.entityId === "vacuum.main") {
        secondStarted.resolve();
      }
      return true;
    };

    const execPromise = app.executeIntents(
      [
        { targetId: "l1", operation: { kind: "power", isOn: false } },
        { targetId: "vacuum.main", operation: { kind: "power", isOn: true } },
      ],
      "已联动书房灯与扫地机",
      "Jev SystemOne",
    );

    await secondStarted.promise;
    assert.deepEqual(startedOrder, ["light.l1", "vacuum.main"]);
    releaseFirst.resolve();

    const ok = await execPromise;
    assert.equal(ok, true);
    assert.ok(app.lastUndoAction);
    assert.equal(app.lastUndoAction.steps.length, 2);
    assert.deepEqual(app.lastUndoAction.steps[0]?.commands, [
      { kind: "vacuumAction", entityId: "vacuum.main", action: "returnToBase" },
    ]);

    // Scene activations act as ordering barriers so subsequent device adjustments never race the scene.
    app.scenes = [{ id: "scene.movie", name: "观影", entityId: "scene.movie" }];
    const releaseScene = deferred<void>();
    const barrierOrder: string[] = [];
    app.applyCommand = async (cmd) => {
      barrierOrder.push(`start:${cmd.entityId}`);
      if (cmd.kind === "activateScene") {
        await releaseScene.promise;
      }
      barrierOrder.push(`end:${cmd.entityId}`);
      return true;
    };
    const scenePromise = app.executeIntents(
      [
        { targetId: "scene.movie", operation: { kind: "activateScene" } },
        { targetId: "l1", operation: { kind: "power", isOn: false } },
      ],
      "观影后关灯",
      "Jev SystemOne",
    );
    await setImmediate();
    assert.deepEqual(barrierOrder, ["start:scene.movie"]);
    releaseScene.resolve();
    assert.equal(await scenePromise, true);
    assert.deepEqual(barrierOrder, [
      "start:scene.movie",
      "end:scene.movie",
      "start:light.l1",
      "end:light.l1",
    ]);
  });
});

describe("Proactive favorites/aliases, collapsed assistant bar & missed timers (#2)", () => {
  it("applies custom aliases in recently-used suggestions inside the top notification island", () => {
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "demo",
        hasCompletedOnboarding: true,
        panelTheme: "fluent",
      }),
    );
    const app = new MenuMijiaWindowsApp(element("#app"));
    app.devices = [
      makeLight({ id: "l1", name: "原始灯名", isOn: false }),
      makeLight({ id: "l2", name: "次要灯", isOn: false }),
    ];
    app.layout.aliases["l1"] = "老杨阅读灯";
    app.settings.habitEntries = [
      { targetId: "l1", operationKey: "power:on", count: 3, lastRecordedAtMs: Date.now() },
    ];
    app.render();

    const barChips = [...document.querySelectorAll<HTMLElement>(".cc-classic-upper-stack [data-proactive-bar] [data-proactive-id]")];
    assert.ok(barChips.length > 0);
    assert.equal(barChips[0]?.dataset.proactiveId, "recent:l1:power:on");
    assert.match(barChips[0]?.textContent ?? "", /老杨阅读灯/);
    assertMissing(document.querySelector(".cc-grok-stage"));
    assertMissing(document.querySelector(".cc-grok-sidebar"));
  });
});

describe("Mi session Set-Cookie expiry, 3-day warning & Sign Out (#3)", () => {
  it("parses serviceToken Max-Age / Expires, keeps undated sessions valid, and round-trips expiresAt in CredentialVault", async () => {
    const nowMs = Date.UTC(2026, 10, 11, 12, 0, 0);
    const fromMaxAge = MiAccountLogin.parseServiceTokenCookie(
      {
        "Set-Cookie":
          "serviceToken=tok_abc; Path=/; Max-Age=7200; Expires=Wed, 01-Jan-2099 00:00:00 GMT; Secure",
      },
      nowMs,
    );
    assert.deepEqual(fromMaxAge, { token: "tok_abc", expiresAt: nowMs + 7_200_000 });

    const fromExpires = MiAccountLogin.parseServiceTokenCookie(
      {
        "set-cookie": "userId=100; Path=/\nserviceToken=tok_exp; Expires=Thu, 12-Nov-2026 12:00:00 GMT; Path=/",
      },
      nowMs,
    );
    assert.deepEqual(fromExpires, {
      token: "tok_exp",
      expiresAt: Date.UTC(2026, 10, 12, 12, 0, 0),
    });

    // native_http joins repeated Set-Cookie headers with "; " on a single line.
    const fromFlattened = MiAccountLogin.parseServiceTokenCookie(
      {
        "set-cookie":
          "userId=100; Max-Age=60; Path=/; serviceToken=tok_flat; Max-Age=3600; Path=/; cUserId=abc; Max-Age=10",
      },
      nowMs,
    );
    assert.deepEqual(fromFlattened, { token: "tok_flat", expiresAt: nowMs + 3_600_000 });
    assert.deepEqual(
      MiAccountLogin.parseServiceTokenCookie(
        { "set-cookie": "userId=100; Path=/; serviceToken=tok_bare; Path=/" },
        nowMs,
      ),
      { token: "tok_bare" },
    );

    const undated = parseMiSession({
      userId: "100",
      cUserId: "",
      ssecurity: "sec",
      serviceToken: "tok",
      passToken: "",
      region: "cn",
    });
    assert.ok(undated);
    assert.equal(undated.expiresAt, undefined);
    assert.deepEqual(miSessionExpiryState(undated, nowMs), { kind: "valid" });

    const expiringSession = { ...undated, expiresAt: nowMs + MI_SESSION_WARNING_LEAD_MS - 1_000 };
    assert.deepEqual(miSessionExpiryState(expiringSession, nowMs), {
      kind: "expiringSoon",
      expiresAtMs: expiringSession.expiresAt,
    });
    const roundTripped = parseMiSession(JSON.parse(serializeMiSession(expiringSession)));
    assert.equal(roundTripped?.expiresAt, expiringSession.expiresAt);

    const vaultMap = new Map<string, string>();
    const vault = new CredentialVault(async <T>(cmd: string, args: Record<string, unknown>): Promise<T | null> => {
      const name = String(args["name"] ?? "");
      if (cmd === "secure_store_get") return (vaultMap.get(name) ?? null) as T | null;
      if (cmd === "secure_store_set") vaultMap.set(name, String(args["value"] ?? ""));
      if (cmd === "secure_store_delete") vaultMap.delete(name);
      return null;
    });
    await vault.persist({ miSession: expiringSession, haToken: "" });
    const loaded = await vault.load();
    assert.equal(loaded.miSession?.expiresAt, expiringSession.expiresAt);
  });

  it("renders 3-day expiry warning banner and clears memory, localStorage, and CredentialVault on Sign Out", async () => {
    const deletedSecrets: string[] = [];
    const invoke = async (name: string, args: Record<string, unknown> = {}): Promise<unknown> => {
      if (name === "secure_store_delete") deletedSecrets.push(String(args["name"] ?? ""));
      if (name === "native_http") {
        return { status: 200, headers: {}, body: JSON.stringify({ code: 0, result: { list: [], homelist: [] } }) };
      }
      return null;
    };
    Object.defineProperty(window, "__TAURI_INTERNALS__", { value: { invoke }, configurable: true });

    const camDevice: SmartDevice = {
      id: "cam-1",
      name: "玄关摄像机",
      roomId: "room_entry",
      roomName: "玄关",
      model: "chuangmi.camera.ipc019",
      isOnline: true,
      kind: {
        kind: "camera",
        entityId: "camera.cam_1",
        isOn: true,
        nightShot: "auto",
        availableNightShots: ["auto", "off", "on"],
        motionDetectionEntityId: null,
        isMotionDetectionOn: null,
        streamEntityId: null,
        supportsLiveView: false,
      },
    };
    const soonMs = Date.now() + 24 * 3600 * 1000;
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "xiaomiCloud",
        hasCompletedOnboarding: true,
        cachedXiaomiDevices: [makeLight({ id: "cached-1" }), camDevice],
      }),
    );
    const app = new MenuMijiaWindowsApp(element("#app"));
    app.settings.miSession = {
      userId: "98765432",
      cUserId: "",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok_soon",
      passToken: "",
      region: "cn",
      expiresAt: soonMs,
    };
    app.devices = [makeLight({ id: "cached-1" }), camDevice];
    app.lastManuallyUsedLightId = "cached-1";
    app.lastUndoAction = {
      summary: "已关灯",
      steps: [{ deviceId: "cached-1", commands: [{ kind: "setLightPower", entityId: "light.cached-1", isOn: true }] }],
      expiresAtMs: Date.now() + 60_000,
    };
    app.render();

    assert.ok(document.querySelector("[data-mi-expiry-warning]"), "3-day expiry banner should show");

    await click("#btn-settings");
    await click('[data-settings-tab="connection"]');
    assert.ok(document.querySelector("#btn-signout-mi"));
    await click("#btn-signout-mi");
    await setImmediate();

    assert.equal(app.settings.miSession, null);
    assert.equal(app.devices.length, 0);
    assert.equal(app.settings.cachedXiaomiDevices.length, 0);
    assert.equal(app.lastUndoAction, null);
    assert.equal(app.lastManuallyUsedLightId, null);
    assert.equal(app.cameraLive.activeLiveCameraId, null);
    assert.equal(app.cameraLive.liveCameraHidden, false);
    assert.ok(deletedSecrets.includes("mi_session"));
    const stored = JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "{}") as Record<string, unknown>;
    assert.equal(stored["miSession"], undefined);
    assert.deepEqual(stored["cachedXiaomiDevices"], []);

    // Signing out of a stored Mi session while running in demo/HA mode preserves active source undo state.
    app.settings.connectionMode = "demo";
    app.settings.miSession = {
      userId: "98765432",
      cUserId: "",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok_again",
      passToken: "",
      region: "cn",
    };
    const demoUndo = {
      summary: "演示模式操作",
      steps: [{ deviceId: "light.study_desk", commands: [{ kind: "setLightPower" as const, entityId: "light.study_desk", isOn: true }] }],
      expiresAtMs: Date.now() + 60_000,
    };
    app.lastUndoAction = demoUndo;
    app.signOutXiaomiAccount();
    assert.equal(app.settings.miSession, null);
    assert.equal(app.lastUndoAction, demoUndo);
  });

  it("keeps Sign Out retryable and blocks auto-rehydration when vault deletion fails", async () => {
    let failDelete = true;
    let deleteAttempts = 0;
    const retainedVaultSession = serializeMiSession({
      userId: "98765432",
      cUserId: "",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok_retained",
      passToken: "",
      region: "cn",
    });
    const invoke = async (name: string, args: Record<string, unknown> = {}): Promise<unknown> => {
      if (name === "secure_store_get" && args["name"] === "mi_session") {
        return failDelete ? retainedVaultSession : null;
      }
      if (name === "secure_store_delete" && args["name"] === "mi_session") {
        deleteAttempts += 1;
        if (failDelete) throw new Error("Vault busy");
      }
      return null;
    };
    Object.defineProperty(window, "__TAURI_INTERNALS__", { value: { invoke }, configurable: true });
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({ connectionMode: "xiaomiCloud", hasCompletedOnboarding: true }),
    );

    const app = new MenuMijiaWindowsApp(element("#app"));
    await setImmediate();
    await setImmediate();
    assert.ok(app.settings.miSession);

    await click("#btn-settings");
    await click('[data-settings-tab="connection"]');
    await click("#btn-signout-mi");
    await setImmediate();
    await setImmediate();

    assert.equal(app.settings.miSession, null);
    assert.equal(app.replyBanner?.isError, true);
    assert.ok(document.querySelector("#btn-signout-mi"), "retry Sign Out button must stay available");

    // A restart while vault deletion is still failing must NOT auto-sign back in from the retained secret.
    document.body.innerHTML = '<div id="app"></div>';
    const restarted = new MenuMijiaWindowsApp(element("#app"));
    await setImmediate();
    await setImmediate();
    assert.equal(restarted.settings.miSession, null);

    // Once the vault recovers, clicking the retry button removes the secret and hides the retry button.
    failDelete = false;
    await click("#btn-settings");
    await click('[data-settings-tab="connection"]');
    assert.ok(document.querySelector("#btn-signout-mi"));
    await click("#btn-signout-mi");
    await setImmediate();
    await setImmediate();

    assert.ok(deleteAttempts >= 3);
    assertMissing(document.querySelector("#btn-signout-mi"));
  });
});

describe("Demo offline guard, credential error banner, mic pin guard & hover pause (#3)", () => {
  it("skips GitHub update network requests in demo mode and surfaces credential persistence failures", async () => {
    let httpCalls = 0;
    let rejectSecretWrite = false;
    const invoke = async (name: string): Promise<unknown> => {
      if (name === "native_http") {
        httpCalls += 1;
        return { status: 200, headers: {}, body: "{}" };
      }
      if (name === "secure_store_set" && rejectSecretWrite) {
        throw new Error("Vault locked");
      }
      return null;
    };
    Object.defineProperty(window, "__TAURI_INTERNALS__", { value: { invoke }, configurable: true });
    localStorage.removeItem("menumijia.windows.update.v1");
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({ connectionMode: "demo", hasCompletedOnboarding: true }),
    );

    const app = new MenuMijiaWindowsApp(element("#app"));
    await setImmediate();
    assert.equal(httpCalls, 0, "startup auto-check must not hit network in demo mode");

    await app.checkForAppUpdate(true);
    assert.equal(httpCalls, 0, "manual check must not hit network in demo mode");
    assert.match(app.updateStatusMessage?.text ?? "", /演示模式/);

    rejectSecretWrite = true;
    app.settings.haToken = "secret-ha-token";
    app.saveSettings();
    await setImmediate();
    await setImmediate();

    assert.equal(app.replyBanner?.isError, true);
    assert.match(app.replyBanner?.text ?? "", /凭据/);
    const storedRaw = localStorage.getItem(STORAGE_KEY) ?? "";
    assert.doesNotMatch(storedRaw, /secret-ha-token/);
  });

  it("pauses undo countdown while pointer hovers .cc-live-banner and always resumes on leave or blur", async () => {
    const realNow = Date.now;
    let fakeNow = 1_700_000_000_000;
    Date.now = () => fakeNow;
    try {
      localStorage.setItem(
        STORAGE_KEY,
        JSON.stringify({ connectionMode: "demo", hasCompletedOnboarding: true }),
      );
      const app = new MenuMijiaWindowsApp(element("#app"));
      app.replyBanner = { text: "已关闭书房吸顶灯", source: "实时控制" };
      app.lastUndoAction = {
        summary: "已关闭书房吸顶灯",
        steps: [
          {
            deviceId: "light.study_desk",
            commands: [{ kind: "setLightPower", entityId: "light.study_desk", isOn: true }],
          },
        ],
        expiresAtMs: fakeNow + 10 * 60 * 1000,
      };
      app.render();
      assert.ok(document.querySelector("#btn-undo"));

      // Advance 4 seconds (6s left on 10s banner), then hover .cc-live-banner.
      fakeNow += 4_000;
      const banner = element(".cc-live-banner");
      banner.dispatchEvent(new window.Event("pointerenter"));

      // Stay hovered for 12 minutes (past both the 10s banner and the 10m undo window!).
      fakeNow += 12 * 60 * 1000;
      app.render();
      assert.ok(document.querySelector("#btn-undo"), "undo button stays visible while banner is hovered");

      // Leaving the banner shifts deadlines to fakeNow + remaining (6s banner, 9m56s action).
      element(".cc-live-banner").dispatchEvent(new window.Event("pointerleave"));
      fakeNow += 5_000;
      assert.equal(app.undoButtonVisible(fakeNow), true, "still within remaining 6s after leave");
      fakeNow += 2_000;
      assert.equal(app.undoButtonVisible(fakeNow), false, "expires once remaining 6s elapses");
      assert.ok(app.lastUndoAction && app.lastUndoAction.expiresAtMs > fakeNow);

      // Re-hovering and losing window focus (blur) also resumes the countdown cleanly.
      app.lastUndoAction = {
        summary: "第二次操作",
        steps: [
          {
            deviceId: "light.study_desk",
            commands: [{ kind: "setLightPower", entityId: "light.study_desk", isOn: true }],
          },
        ],
        expiresAtMs: fakeNow + 10 * 60 * 1000,
      };
      app.render();
      element(".cc-live-banner").dispatchEvent(new window.Event("pointerenter"));
      fakeNow += 20_000;
      window.dispatchEvent(new window.Event("blur"));
      assert.equal(app.undoButtonVisible(fakeNow + 5_000), true);
      assert.equal(app.undoButtonVisible(fakeNow + 11_000), false);
    } finally {
      Date.now = realNow;
    }
  });

  it("enforces https Xiaomi domains without userinfo on MiAccountLogin Location hops", async () => {
    assert.equal(isTrustedXiaomiLoginRedirect("https://sts.api.io.mi.com/sts?d=1"), true);
    assert.equal(isTrustedXiaomiLoginRedirect("https://account.xiaomi.com/pass/serviceLogin"), true);
    assert.equal(isTrustedXiaomiLoginRedirect("https://xiaomi.com/sts"), true);
    assert.equal(isTrustedXiaomiLoginRedirect("https://mi.com/sts"), true);
    assert.equal(isTrustedXiaomiLoginRedirect("http://sts.api.io.mi.com/sts"), false);
    assert.equal(isTrustedXiaomiLoginRedirect("https://user:pass@account.xiaomi.com/sts"), false);
    assert.equal(isTrustedXiaomiLoginRedirect("https://xiaomi.com.evil.example/sts"), false);
    assert.equal(isTrustedXiaomiLoginRedirect("https://notxiaomi.com/sts"), false);

    const ticket = {
      qrImageURL: "https://qr.example/img",
      loginURL: "https://login.example/qr",
      longPollURL: "https://lp.example/poll",
      timeout: 30,
    };

    const okLogin = new MiAccountLogin(async (req): Promise<HttpResponse> => {
      if (req.url === "https://lp.example/poll") {
        return {
          status: 200,
          headers: {},
          body: '&&&START&&&{"userId":88,"ssecurity":"c3M=","cUserId":"c","passToken":"p","location":"https://account.xiaomi.com/sts?step=1"}',
        };
      }
      if (req.url === "https://account.xiaomi.com/sts?step=1") {
        return {
          status: 302,
          headers: { Location: "https://sts.api.io.mi.com/sts?step=2" },
          body: "",
        };
      }
      if (req.url === "https://sts.api.io.mi.com/sts?step=2") {
        return {
          status: 200,
          headers: { "Set-Cookie": "serviceToken=hop-ok; Path=/" },
          body: "ok",
        };
      }
      return { status: 404, headers: {}, body: "" };
    });
    const okSession = await okLogin.waitForScan(ticket);
    assert.equal(okSession.serviceToken, "hop-ok");

    for (const badHop of [
      "https://evil.example/steal",
      "http://sts.api.io.mi.com/sts",
      "https://user@sts.api.io.mi.com/sts",
    ]) {
      const seenUrls: string[] = [];
      const badLogin = new MiAccountLogin(async (req): Promise<HttpResponse> => {
        seenUrls.push(req.url);
        if (req.url === "https://lp.example/poll") {
          return {
            status: 200,
            headers: {},
            body: '&&&START&&&{"userId":88,"ssecurity":"c3M=","cUserId":"c","passToken":"p","location":"https://account.xiaomi.com/sts?step=1"}',
          };
        }
        if (req.url === "https://account.xiaomi.com/sts?step=1") {
          return { status: 302, headers: { Location: badHop }, body: "" };
        }
        assert.fail(`Unexpected request to untrusted redirect ${req.url}`);
      });
      await assert.rejects(
        () => badLogin.waitForScan(ticket),
        (err: unknown) => err instanceof MiCloudError && err.kind === "badResponse",
      );
      assert.equal(seenUrls.length, 2);
    }

    for (const badInitial of [
      "https://evil.example/steal",
      "http://sts.api.io.mi.com/sts",
      "https://user@sts.api.io.mi.com/sts",
    ]) {
      const seenUrls: string[] = [];
      const badInitialLogin = new MiAccountLogin(async (req): Promise<HttpResponse> => {
        seenUrls.push(req.url);
        if (req.url === "https://lp.example/poll") {
          return {
            status: 200,
            headers: {},
            body: `&&&START&&&{"userId":88,"ssecurity":"c3M=","cUserId":"c","passToken":"p","location":"${badInitial}"}`,
          };
        }
        assert.fail(`Unexpected request to untrusted initial location ${req.url}`);
      });
      await assert.rejects(
        () => badInitialLogin.waitForScan(ticket),
        (err: unknown) => err instanceof MiCloudError && err.kind === "badResponse",
      );
      assert.equal(seenUrls.length, 1);
    }
  });

  it("uses the region proven by the QR login location instead of the hand-picked one (#9)", async () => {
    assert.equal(regionCodeFromLoginLocation("https://sts.api.io.mi.com/sts?d=wb_1&p_ur=AT&p_idc=Europe"), "de");
    assert.equal(regionCodeFromLoginLocation("https://sts.api.io.mi.com/sts?d=wb_1&p_ur=CN&p_idc=China"), "cn");
    assert.equal(regionCodeFromLoginLocation("https://sts.api.io.mi.com/sts?d=wb_1&p_ur=IN&p_idc=India"), "i2");
    assert.equal(regionCodeFromLoginLocation("https://sts.api.io.mi.com/sts?d=wb_1&p_ur=SG&p_idc=Singapore"), "sg");
    assert.equal(regionCodeFromLoginLocation("https://sts.api.io.mi.com/sts?d=wb_1&p_ur=US&p_idc=America"), "us");
    assert.equal(regionCodeFromLoginLocation("https://sts.api.io.mi.com/sts?d=wb_1&p_ur=RU&p_idc=Russia"), "ru");
    assert.equal(regionCodeFromLoginLocation("https://sts.api.io.mi.com/sts?d=wb_1&p_ur=DE"), "de");
    assert.equal(regionCodeFromLoginLocation("https://sts.api.io.mi.com/sts?d=wb_1&p_ur=GB&p_idc=Europe"), "de");
    for (const untrusted of [
      "https://evil.example/sts?p_ur=DE&p_idc=Europe",
      "https://xiaomi.com.evil.example/sts?p_ur=DE&p_idc=Europe",
      "http://sts.api.io.mi.com/sts?p_ur=DE&p_idc=Europe",
      "https://sts.api.io.mi.com/sts?d=wb_1",
      "https://sts.api.io.mi.com/sts?d=wb_1&p_ur=XX&p_idc=Unknown",
    ]) {
      assert.equal(regionCodeFromLoginLocation(untrusted), null, untrusted);
    }

    const ticket = {
      qrImageURL: "https://qr.example/img",
      loginURL: "https://login.example/qr",
      longPollURL: "https://lp.example/poll",
      timeout: 30,
    };
    const transport = async (req: { url: string }): Promise<HttpResponse> => {
      if (req.url === "https://lp.example/poll") {
        return {
          status: 200,
          headers: {},
          body: '&&&START&&&{"userId":88,"ssecurity":"c3M=","cUserId":"c","passToken":"p","location":"https://sts.api.io.mi.com/sts?d=wb_1&p_ur=DE&p_idc=Europe"}',
        };
      }
      if (req.url.startsWith("https://sts.api.io.mi.com/sts")) {
        return { status: 200, headers: { "Set-Cookie": "serviceToken=tok-de; Path=/" }, body: "ok" };
      }
      return { status: 404, headers: {}, body: "" };
    };
    const proven = await new MiAccountLogin(transport, "cn").waitForScan(ticket);
    assert.equal(proven.region, "de", "the location's data centre wins over the picked region");

    const unknownLocation = new MiAccountLogin(async (req: { url: string }): Promise<HttpResponse> => {
      if (req.url === "https://lp.example/poll") {
        return {
          status: 200,
          headers: {},
          body: '&&&START&&&{"userId":88,"ssecurity":"c3M=","cUserId":"c","passToken":"p","location":"https://sts.api.io.mi.com/sts?d=wb_1&p_ur=XX&p_idc=Unknown"}',
        };
      }
      if (req.url.startsWith("https://sts.api.io.mi.com/sts")) {
        return { status: 200, headers: { "Set-Cookie": "serviceToken=tok-sg; Path=/" }, body: "ok" };
      }
      return { status: 404, headers: {}, body: "" };
    }, "sg");
    const kept = await unknownLocation.waitForScan(ticket);
    assert.equal(kept.region, "sg", "an unrecognized region hint keeps the picked region");
  });
});
