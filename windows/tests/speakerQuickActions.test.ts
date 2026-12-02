import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { closeTestWindow, element, mountTestWindow } from "./uiHarness.js";
import { DeviceDeduplicator, commandTargetBackend } from "../src/core/dualSourceProvider.js";
import { HomeAssistantSynthesizer, parseCachedHAHome } from "../src/core/homeAssistant.js";
import { setLanguage } from "../src/core/i18n.js";
import { MI_ACCOUNT_CAPABILITY_STORAGE_KEY, collectEntityIdsForDevice, miAccountScope } from "../src/core/miAccountControl.js";
import { makeMiAccount, mergeMiAccountSnapshots, miAccountId } from "../src/core/miAccountsStore.js";
import type { HttpTransport, MiSession } from "../src/core/miCloud/session.js";
import { parseMiotDeviceSpec, type MiotDeviceSpec } from "../src/core/miCloud/spec.js";
import { resolveSpeakerActionIds } from "../src/core/miCloud/speakerActions.js";
import { MiotSynthesizer } from "../src/core/miCloud/synthesis.js";
import { MiCloudCrypto } from "../src/core/miCloudCrypto.js";
import { deviceAcceptsControlWrites, hasDetailDrawer, type SmartDevice, type SpeakerSpec } from "../src/core/models.js";
import { cancelDelayedReadBack } from "../src/core/optimisticLock.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { cancelEchoReadBack, deviceOwningEntityId } from "../src/ui/commandDispatch.js";
import { renderDeviceDrawer } from "../src/ui/deviceViews.js";

const soundProFixtureRaw = JSON.parse(
  readFileSync(resolve(process.cwd(), "../Tests/Fixtures/miot/xiaomi.wifispeaker.l17a.json"), "utf8"),
) as unknown;

function loadSoundProSpec(): MiotDeviceSpec {
  const spec = parseMiotDeviceSpec(soundProFixtureRaw);
  assert.ok(spec, "xiaomi.wifispeaker.l17a fixture must parse");
  return spec;
}

const TEST_MI_SESSION: MiSession = {
  userId: "10001", serviceToken: "test-service-token",
  ssecurity: Buffer.alloc(16, 7).toString("base64"), passToken: "", cUserId: "c_10001", region: "cn",
};

function makeSpeakerDevice(overrides: Partial<SpeakerSpec> = {}, deviceOverrides: Partial<SmartDevice> = {}): SmartDevice {
  return {
    id: "sp_pro", name: "客厅小爱", roomId: "room_living", roomName: "客厅",
    model: "xiaomi.wifispeaker.l17a", isOnline: true, ...deviceOverrides,
    kind: {
      kind: "speaker", mediaEntityId: "miot:sp_pro:2", state: "idle", volumePercent: 35, isMuted: false,
      muteSwitchEntityId: "miot:sp_pro:2", sleepModeEntityId: "miot:sp_pro:7", isSleepMode: false, volumeWritable: true,
      ttsActionId: "miot-action:sp_pro:7:3", directiveActionId: "miot-action:sp_pro:7:4",
      playMusicButtonId: "miot-action:sp_pro:7:5", stopAlarmButtonId: "miot-action:sp_pro:6:1",
      ...overrides,
    },
  };
}

function cachedSpeakerPayload(id: string, kindExtra: Record<string, unknown> = {}) {
  return {
    identity: "http://ha.local:8123",
    home: {
      devices: [{
        id, name: "音箱", roomId: "living", roomName: "客厅", model: "xiaomi.wifispeaker.lx06", isOnline: true,
        kind: {
          kind: "speaker", mediaEntityId: "media_player.xiaoai", state: "idle", volumePercent: 30, isMuted: false,
          muteSwitchEntityId: null, sleepModeEntityId: null, isSleepMode: false, volumeWritable: true,
          ...kindExtra,
        },
      }],
      rooms: [{ id: "living", name: "客厅", deviceCount: 1 }],
      environmentReadings: [],
      scenes: [],
    },
  };
}

function decodeMiFormParams(body: string): Record<string, unknown> {
  const form = new URLSearchParams(body);
  const signed = MiCloudCrypto.signedNonce(TEST_MI_SESSION.ssecurity, form.get("_nonce") ?? "");
  return JSON.parse(MiCloudCrypto.decryptResponse(form.get("data") ?? "", signed)) as Record<string, unknown>;
}

function stubMiCloudRuntime(
  app: MenuMijiaWindowsApp,
  specsByModel: Readonly<Record<string, MiotDeviceSpec>>,
  transport: HttpTransport,
): void {
  const mockResolver = {
    resolve: async (rec: { readonly model: string }) => specsByModel[rec.model]!,
    resolveForDevices: async () => ({ ...specsByModel }),
    exportCachedSpecs: () => ({ ...specsByModel }),
    exportKnownModelTypes: () => ({}),
  };
  const runtimeApp = app as unknown as { transport: HttpTransport; specResolver: typeof mockResolver };
  runtimeApp.transport = transport;
  runtimeApp.specResolver = mockResolver;
}

describe("Speaker quick action buttons (playMusicButtonId / stopAlarmButtonId) — core parity", () => {
  it("synthesizes playMusicButtonId and stopAlarmButtonId on MIoT specs only when zero-input actions exist on intelligent-speaker / clock", () => {
    const spec = loadSoundProSpec();
    const record = { did: "sp_pro", name: "客厅小爱音箱", model: "xiaomi.wifispeaker.l17a", isOnline: true, specType: spec.type };
    const values = new Map<string, unknown>([["sp_pro.2.1", 37], ["sp_pro.2.2", false], ["sp_pro.3.1", 1], ["sp_pro.7.3", false]]);
    const home = MiotSynthesizer.synthesize([record], [], { [record.model]: spec }, values);
    const kind = home.devices[0]?.kind;
    assert.ok(kind && kind.kind === "speaker");
    assert.equal(kind.playMusicButtonId, "miot-action:sp_pro:7:5");
    assert.equal(kind.stopAlarmButtonId, "miot-action:sp_pro:6:1");
    assert.deepEqual(MiotSynthesizer.requiredProps(record, spec).map((k) => `${k.siid}.${k.piid}`), ["2.1", "2.2", "3.1", "7.3"]);

    const bareSpec: MiotDeviceSpec = {
      type: "urn:miot-spec-v2:device:speaker:0000A015:test-bare:1",
      services: [{
        iid: 2, type: "urn:miot-spec-v2:service:speaker:0000781C:test-bare:1",
        properties: [{ iid: 1, type: "urn:miot-spec-v2:property:volume:00000013:test-bare:1", format: "uint8", access: ["read", "write"], valueRange: [0, 100, 1] }],
        actions: [],
      }],
    };
    const bareHome = MiotSynthesizer.synthesize(
      [{ did: "sp_bare", name: "Bare", model: "test.speaker.bare", isOnline: true, specType: bareSpec.type }],
      [], { "test.speaker.bare": bareSpec }, new Map(),
    );
    const bareKind = bareHome.devices[0]?.kind;
    assert.ok(bareKind && bareKind.kind === "speaker");
    assert.equal(bareKind.playMusicButtonId, null);
    assert.equal(bareKind.stopAlarmButtonId, null);

    // Actions declaring inputs must not be exposed.
    const inputRequiredSpec: MiotDeviceSpec = {
      ...spec,
      services: spec.services.map((s) =>
        s.iid === 7 ? { ...s, actions: s.actions.map((a) => (a.iid === 5 ? { ...a, in: [1] } : a)) }
          : s.iid === 6 ? { ...s, actions: s.actions.map((a) => (a.iid === 1 ? { ...a, in: [1] } : a)) } : s,
      ),
    };
    const withInputs = resolveSpeakerActionIds("sp_in", inputRequiredSpec);
    assert.equal(withInputs.playMusicButtonId, null);
    assert.equal(withInputs.stopAlarmButtonId, null);

    // Wrong service types (`speaker` for play-music, `intelligent-speaker` for stop-alarm) must not match.
    const wrongServiceSpec: MiotDeviceSpec = {
      type: "urn:miot-spec-v2:device:speaker:0000A015:test-wrong:1",
      services: [
        { iid: 2, type: "urn:miot-spec-v2:service:speaker:0000781C:test-wrong:1", properties: [], actions: [{ iid: 1, type: "urn:miot-spec-v2:action:play-music:00002846:test-wrong:1", in: [] }] },
        { iid: 7, type: "urn:miot-spec-v2:service:intelligent-speaker:0000789B:test-wrong:1", properties: [], actions: [{ iid: 1, type: "urn:miot-spec-v2:action:stop-alarm:00002843:test-wrong:1", in: [] }] },
      ],
    };
    const wrongSvc = resolveSpeakerActionIds("sp_wrong", wrongServiceSpec);
    assert.equal(wrongSvc.playMusicButtonId, null);
    assert.equal(wrongSvc.stopAlarmButtonId, null);
  });

  it("synthesizes playMusicButtonId and stopAlarmButtonId on Home Assistant and consumes them out of 更多设置", () => {
    const home = HomeAssistantSynthesizer.synthesize({
      areas: [{ area_id: "living", name: "客厅" }],
      devices: [{ id: "spk_ha", area_id: "living", name: "小爱音箱 Pro", model: "xiaomi.wifispeaker.lx06" }],
      entities: [
        { entity_id: "media_player.xiaoai_pro", device_id: "spk_ha" },
        { entity_id: "button.xiaoai_pro_play_music", device_id: "spk_ha" },
        { entity_id: "button.xiaoai_pro_stop_alarm", device_id: "spk_ha" },
        { entity_id: "button.xiaoai_pro_turn_on", device_id: "spk_ha" },
      ],
      states: [
        { entity_id: "media_player.xiaoai_pro", state: "idle", attributes: { volume_level: 0.4, supported_features: 4 } },
        { entity_id: "button.xiaoai_pro_play_music", state: "unknown", attributes: { friendly_name: "播放音乐" } },
        { entity_id: "button.xiaoai_pro_stop_alarm", state: "unknown", attributes: { friendly_name: "停止闹钟" } },
        { entity_id: "button.xiaoai_pro_turn_on", state: "unknown", attributes: { friendly_name: "唤醒" } },
      ],
    });
    const spk = home.devices.find((d) => d.id === "spk_ha");
    assert.ok(spk && spk.kind.kind === "speaker");
    assert.equal(spk.kind.playMusicButtonId, "button.xiaoai_pro_play_music");
    assert.equal(spk.kind.stopAlarmButtonId, "button.xiaoai_pro_stop_alarm");

    const facetIds = (home.deviceFacets?.["spk_ha"] ?? []).map((f) => f.id);
    assert.equal(facetIds.includes("button.xiaoai_pro_play_music"), false, "play_music must not repeat in 更多设置");
    assert.equal(facetIds.includes("button.xiaoai_pro_stop_alarm"), false, "stop_alarm must not repeat in 更多设置");
    assert.equal(facetIds.includes("button.xiaoai_pro_turn_on"), true, "unclaimed button stays in 更多设置");
  });

  it("adds +1 each to DeviceDeduplicator.capabilityScore for playMusicButtonId and stopAlarmButtonId", () => {
    const bare = { muteSwitchEntityId: null, sleepModeEntityId: null, ttsActionId: null, directiveActionId: null };
    const baseScore = DeviceDeduplicator.capabilityScore(makeSpeakerDevice({ ...bare, playMusicButtonId: null, stopAlarmButtonId: null }));
    assert.equal(DeviceDeduplicator.capabilityScore(makeSpeakerDevice({ ...bare, stopAlarmButtonId: null })), baseScore + 1);
    assert.equal(DeviceDeduplicator.capabilityScore(makeSpeakerDevice(bare)), baseScore + 2);
  });

  it("parses old cached HA snapshots without the new fields and preserves them when present", () => {
    const legacy = parseCachedHAHome(cachedSpeakerPayload("spk_old"));
    assert.ok(legacy && legacy.home.devices[0]?.kind.kind === "speaker");
    assert.equal(legacy.home.devices[0].kind.playMusicButtonId, undefined);
    assert.equal(legacy.home.devices[0].kind.stopAlarmButtonId, undefined);

    const fresh = parseCachedHAHome(cachedSpeakerPayload("spk_new", {
      playMusicButtonId: "button.xiaoai_play_music", stopAlarmButtonId: "button.xiaoai_stop_alarm",
    }));
    assert.ok(fresh && fresh.home.devices[0]?.kind.kind === "speaker");
    assert.equal(fresh.home.devices[0].kind.playMusicButtonId, "button.xiaoai_play_music");
    assert.equal(fresh.home.devices[0].kind.stopAlarmButtonId, "button.xiaoai_stop_alarm");

    assert.equal(parseCachedHAHome(cachedSpeakerPayload("spk_bad", { playMusicButtonId: 12345 })), null);
  });

  it("wires playMusicButtonId and stopAlarmButtonId into owner resolution, entity lists, multi-account ownership, writeability, and dual-source routing", () => {
    const playOnly = makeSpeakerDevice({
      mediaEntityId: "miot:sp_only:2", muteSwitchEntityId: null, sleepModeEntityId: null,
      ttsActionId: null, directiveActionId: null, volumeWritable: false,
      playMusicButtonId: "miot-action:sp_only_aux:7:5", stopAlarmButtonId: "miot-action:sp_only_clk:6:1",
    }, { id: "sp_only" });

    assert.equal(deviceAcceptsControlWrites(playOnly), true);
    assert.equal(hasDetailDrawer(playOnly), true);
    const collected = collectEntityIdsForDevice(playOnly);
    assert.ok(collected.includes("miot-action:sp_only_aux:7:5") && collected.includes("miot-action:sp_only_clk:6:1"));
    assert.equal(deviceOwningEntityId([playOnly], {}, "miot-action:sp_only_aux:7:5"), "sp_only");
    assert.equal(deviceOwningEntityId([playOnly], {}, "miot-action:sp_only_clk:6:1"), "sp_only");
    assert.equal(commandTargetBackend({ kind: "pressButton", entityId: "miot-action:sp_only_aux:7:5" }), "xiaomiCloud");
    assert.equal(commandTargetBackend({ kind: "pressButton", entityId: "button.xiaoai_stop_alarm" }), "homeAssistant");

    const acc = makeMiAccount(TEST_MI_SESSION);
    const merged = mergeMiAccountSnapshots([acc], {
      [acc.id]: {
        account: acc, home: { devices: [playOnly], rooms: [], environmentReadings: [], scenes: [] },
        homes: [], rawDevices: [], allDevices: [], allRooms: [], specs: {}, lightGroupOwners: new Map(),
        status: { kind: "connected" }, tokenStatus: { kind: "valid" },
      },
    });
    assert.deepEqual(merged.deviceOwners["sp_only_aux"], [acc.id]);
    assert.deepEqual(merged.deviceOwners["sp_only_clk"], [acc.id]);
  });
});

describe("Speaker quick action buttons (放歌 / 停闹钟) — UI, dispatch, and safety gates", () => {
  let dom: Window | null = null;

  beforeEach(() => {
    setLanguage("zh-Hans");
    dom = mountTestWindow();
    localStorage.setItem("menumijia.windows.update.v1", JSON.stringify({ lastCheckedAtMs: Date.now(), release: null }));
  });

  afterEach(async () => {
    setLanguage("zh-Hans");
    if (dom) { await closeTestWindow(dom); dom = null; }
  });

  async function mountSpeakerApp(devices: SmartDevice[], specsByModel: Record<string, MiotDeviceSpec>, settingsExtra: Record<string, unknown> = {}) {
    const actionCalls: Array<Record<string, unknown>> = [];
    const transport: HttpTransport = async (req) => {
      const dataJson = decodeMiFormParams(req.body ?? "");
      if (req.url.endsWith("/miotspec/action")) {
        actionCalls.push(dataJson.params as Record<string, unknown>);
        return { status: 200, headers: {}, body: JSON.stringify({ code: 0, result: { code: 0, out: [] } }) };
      }
      return { status: 200, headers: {}, body: JSON.stringify({ code: 0, result: [] }) };
    };
    localStorage.setItem("menumijia.windows.settings.v2", JSON.stringify({
      connectionMode: "xiaomiCloud", hasCompletedOnboarding: true, miSession: TEST_MI_SESSION,
      cachedXiaomiDevices: devices, ...settingsExtra,
    }));
    const app = new MenuMijiaWindowsApp(element("#app"));
    app.refreshDevices = async () => {};
    stubMiCloudRuntime(app, specsByModel, transport);
    await setImmediate();
    await setImmediate();
    app.settings.miSession = TEST_MI_SESSION;
    app.devices = structuredClone(devices);
    app.expandedDeviceId = devices[0]?.id ?? null;
    app.render();
    await setImmediate();
    return { app, actionCalls };
  }

  it("renders buttons below volume and above the text box in macOS order, localizes in 3 languages, and dispatches pressButton with no optimistic state or undo", async () => {
    const spec = loadSoundProSpec();
    const { app, actionCalls } = await mountSpeakerApp([makeSpeakerDevice()], { "xiaomi.wifispeaker.l17a": spec });

    const html = element(".cc-tile-drawer").innerHTML;
    const volumeIdx = html.indexOf("data-volume=");
    const actionsIdx = html.indexOf("data-speaker-actions=");
    const playIdx = html.indexOf("data-speakerplaymusic=");
    const stopIdx = html.indexOf("data-speakerstopalarm=");
    const inputIdx = html.indexOf("data-speaker-command-wrap=");
    assert.ok(volumeIdx >= 0 && actionsIdx > volumeIdx && playIdx > actionsIdx && stopIdx > playIdx && inputIdx > stopIdx);

    const playBtn = element<HTMLButtonElement>('[data-speakerplaymusic="sp_pro"]');
    const stopBtn = element<HTMLButtonElement>('[data-speakerstopalarm="sp_pro"]');
    assert.equal(playBtn.textContent, "放歌");
    assert.equal(stopBtn.textContent, "停闹钟");

    const beforeKind = structuredClone(app.devices[0]!.kind);
    playBtn.click();
    await setImmediate();
    await setImmediate();
    assert.equal(actionCalls.length, 1);
    assert.deepEqual(actionCalls[0], { did: "sp_pro", siid: 7, aiid: 5, in: [] });
    assert.deepEqual(app.devices[0]!.kind, beforeKind);
    assert.equal(app.lastUndoAction, null);
    assert.equal(app.replyBanner?.text, "已触发：播放音乐");

    element<HTMLButtonElement>('[data-speakerstopalarm="sp_pro"]').click();
    await setImmediate();
    await setImmediate();
    assert.equal(actionCalls.length, 2);
    assert.deepEqual(actionCalls[1], { did: "sp_pro", siid: 6, aiid: 1, in: [] });
    assert.deepEqual(app.devices[0]!.kind, beforeKind);
    assert.equal(app.lastUndoAction, null);
    assert.equal(app.replyBanner?.text, "已触发：停止闹钟");

    setLanguage("zh-Hant");
    app.render();
    assert.equal(element('[data-speakerplaymusic="sp_pro"]').textContent, "放歌");
    assert.equal(element('[data-speakerstopalarm="sp_pro"]').textContent, "停鬧鐘");

    setLanguage("en");
    app.render();
    assert.equal(element('[data-speakerplaymusic="sp_pro"]').textContent, "Music");
    assert.equal(element('[data-speakerstopalarm="sp_pro"]').textContent, "Stop Alarm");

    element<HTMLButtonElement>('[data-speakerplaymusic="sp_pro"]').click();
    await setImmediate();
    await setImmediate();
    assert.equal(actionCalls.length, 3);
    assert.equal(app.replyBanner?.text, "Triggered: Play Music");

    cancelDelayedReadBack(app); cancelEchoReadBack(app); app.dispose();
  });

  it("renders only present buttons, omits missing ids, escapes device id attributes, and disables/hides buttons on offline or non-writable speakers", () => {
    const esc = (v: string) => v.replace(/&/g, "&amp;").replace(/"/g, "&quot;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
    const noBtnsHtml = renderDeviceDrawer(makeSpeakerDevice({ playMusicButtonId: null, stopAlarmButtonId: null }), esc);
    assert.equal(noBtnsHtml.includes("data-speakerplaymusic") || noBtnsHtml.includes("data-speakerstopalarm") || noBtnsHtml.includes("data-speaker-actions"), false);

    const onlyStopHtml = renderDeviceDrawer(makeSpeakerDevice({ playMusicButtonId: null, stopAlarmButtonId: "miot-action:sp_esc:6:1" }, { id: 'sp"<b>&1' }), esc);
    assert.equal(onlyStopHtml.includes("data-speakerplaymusic"), false);
    assert.equal(onlyStopHtml.includes('data-speakerstopalarm="sp&quot;&lt;b&gt;&amp;1"'), true);

    const offlineHtml = renderDeviceDrawer(makeSpeakerDevice({}, { isOnline: false }), esc);
    assert.match(offlineHtml, /data-speakerplaymusic="sp_pro"\s+disabled\s+aria-disabled="true"/);
    assert.match(offlineHtml, /data-speakerstopalarm="sp_pro"\s+disabled\s+aria-disabled="true"/);

    const nonWritable = makeSpeakerDevice({
      volumeWritable: false, muteSwitchEntityId: null, sleepModeEntityId: null,
      ttsActionId: null, directiveActionId: null, playMusicButtonId: null, stopAlarmButtonId: null,
    });
    assert.equal(hasDetailDrawer(nonWritable), false);
    assert.equal(renderDeviceDrawer(nonWritable, esc), "");
  });

  it("blocks pressButton when the owning Xiaomi account is disabled or the workstation is locked", async () => {
    const spec = loadSoundProSpec();
    const accId = miAccountId(TEST_MI_SESSION);
    const speaker = makeSpeakerDevice({}, { accountId: accId });

    let lockChecks = 0;
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      configurable: true,
      value: { invoke: async (cmd: string) => (cmd === "is_workstation_locked" ? ((lockChecks += 1), true) : null) },
    });
    const lockedRun = await mountSpeakerApp([speaker], { "xiaomi.wifispeaker.l17a": spec }, { blockControlWhileLocked: true });
    element<HTMLButtonElement>('[data-speakerplaymusic="sp_pro"]').click();
    await setImmediate();
    await setImmediate();
    assert.ok(lockChecks >= 1);
    assert.equal(lockedRun.actionCalls.length, 0);
    cancelDelayedReadBack(lockedRun.app); cancelEchoReadBack(lockedRun.app); lockedRun.app.dispose();

    Object.defineProperty(window, "__TAURI_INTERNALS__", { configurable: true, value: undefined });
    localStorage.setItem(MI_ACCOUNT_CAPABILITY_STORAGE_KEY, JSON.stringify({
      migrationComplete: true, disabledAccountIds: [miAccountScope(accId)], disabledHaScopes: [],
      knownDisabledDevices: [], knownDisabledScenes: [], knownDisabledHaDevices: [], knownDisabledHaScenes: [],
    }));
    const disabledRun = await mountSpeakerApp([speaker], { "xiaomi.wifispeaker.l17a": spec });
    element<HTMLButtonElement>('[data-speakerstopalarm="sp_pro"]').click();
    await setImmediate();
    await setImmediate();
    assert.equal(disabledRun.actionCalls.length, 0);
    assert.equal(disabledRun.app.replyBanner?.isError, true);
    cancelDelayedReadBack(disabledRun.app); cancelEchoReadBack(disabledRun.app); disabledRun.app.dispose();
  });

  it("dispatches HA button.press on click and blocks offline speaker presses via executeSingleCommand", async () => {
    const haCalls: Array<Record<string, unknown>> = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      configurable: true,
      value: { invoke: async (cmd: string, args?: Record<string, unknown>) => { if (cmd === "ha_execute") haCalls.push(args ?? {}); return null; } },
    });
    const haSpeaker = makeSpeakerDevice({
      mediaEntityId: "media_player.xiaoai_ha", muteSwitchEntityId: null, sleepModeEntityId: null,
      ttsActionId: null, directiveActionId: null, playMusicButtonId: "button.xiaoai_ha_play_music", stopAlarmButtonId: "button.xiaoai_ha_stop_alarm",
    }, { id: "spk_ha", name: "客厅小爱 HA", model: "xiaomi.wifispeaker.lx06" });
    localStorage.setItem("menumijia.windows.settings.v2", JSON.stringify({
      connectionMode: "homeAssistant", hasCompletedOnboarding: true, haBaseURL: "https://ha.example.test", haToken: "tok",
    }));
    const app = new MenuMijiaWindowsApp(element("#app"));
    app.refreshDevices = async () => {};
    await setImmediate(); await setImmediate();
    app.settings.haBaseURL = "https://ha.example.test"; app.settings.haToken = "tok";
    app.devices = [structuredClone(haSpeaker)]; app.expandedDeviceId = "spk_ha";
    app.render(); await setImmediate();

    element<HTMLButtonElement>('[data-speakerplaymusic="spk_ha"]').click();
    await setImmediate(); await setImmediate();
    assert.equal(haCalls.length, 1);
    assert.deepEqual(haCalls[0]?.command, { domain: "button", service: "press", entity_id: "button.xiaoai_ha_play_music", data: {} });
    assert.equal(app.lastUndoAction, null);

    app.devices = [{ ...app.devices[0]!, isOnline: false }];
    await app.executeSingleCommand(app.devices[0]!, { kind: "pressButton", entityId: "button.xiaoai_ha_stop_alarm" }, "已触发：停止闹钟");
    assert.equal(haCalls.length, 1);
    assert.equal(app.replyBanner?.isError, true);
    cancelDelayedReadBack(app); cancelEchoReadBack(app); app.dispose();
  });
});
