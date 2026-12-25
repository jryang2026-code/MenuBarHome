import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import {
  LOCAL_LIGHT_GROUPS_STORAGE_KEY,
  LOCAL_LIGHT_GROUP_ID_PREFIX,
  LOCAL_LIGHT_GROUP_MAX_MEMBERS,
  adoptLocalLightGroupMemberIds,
  isEligibleLocalLightGroupMember,
  loadLocalLightGroups,
  mergeAndFoldLocalLightGroups,
  normalizeLocalLightGroup,
  resolveLocalLightGroupState,
  saveLocalLightGroups,
  validateLocalLightGroupInput,
} from "../src/core/localLightGroup.js";
import { SWITCH_LIGHT_MARKS_STORAGE_KEY, markSwitchAsLight, unmarkSwitchAsLight } from "../src/core/switchLightMarks.js";
import type { SmartDevice } from "../src/core/models.js";
import {
  clickElement as click,
  closeTestWindow,
  element,
  mountHADevices,
  mountTestWindow,
  suppressDailyUpdateCheck,
} from "./uiHarness.js";
import { ManualControlPolicy } from "../src/core/assistant.js";
import { kindChips } from "../src/ui/listCut.js";
import { setLocalLightGroupBrightness, toggleLocalLightGroupPower } from "../src/ui/localLightGroupControl.js";
import { eligibleLocalLightGroupMembersForHost } from "../src/ui/localLightGroupViews.js";
import { isDevicePinned, togglePinnedDevice } from "../src/ui/panelPrefs.js";
import { buildInactiveTabCacheKey, type SettingsViewContext } from "../src/ui/settingsViews.js";
import { makeLightDevice, makePlugDevice } from "./helpers/fixtures.js";

let dom: Window;

function makeLight(
  id: string,
  name: string,
  opts: {
    roomId?: string;
    roomName?: string;
    isOnline?: boolean;
    isOn?: boolean;
    brightnessPercent?: number | null;
    brightnessWritable?: boolean;
    colorTempKelvin?: number | null;
    colorWritable?: boolean;
    minKelvin?: number;
    maxKelvin?: number;
    sourceBackend?: "homeAssistant" | "xiaomiCloud";
  } = {},
): SmartDevice {
  return makeLightDevice({
    id,
    name,
    roomId: opts.roomId ?? "living",
    roomName: opts.roomName ?? "客厅",
    isOnline: opts.isOnline ?? true,
    ...(opts.sourceBackend ? { sourceBackend: opts.sourceBackend } : {}),
    entityId: `light.${id}`,
    isOn: opts.isOn ?? false,
    brightnessPercent: opts.brightnessPercent === undefined ? 60 : opts.brightnessPercent,
    colorTempKelvin: opts.colorTempKelvin === undefined ? 4000 : opts.colorTempKelvin,
    minKelvin: opts.minKelvin ?? 2700,
    maxKelvin: opts.maxKelvin ?? 6500,
    availableEffects: [],
    brightnessWritable: opts.brightnessWritable ?? true,
    colorWritable: opts.colorWritable ?? true,
  });
}

function makeWallSwitch(
  id: string,
  name: string,
  opts: { roomId?: string; roomName?: string; isOnline?: boolean; isOn?: boolean } = {},
): SmartDevice {
  return makePlugDevice({
    id,
    name,
    model: "lumi.switch.b2nacn02",
    roomId: opts.roomId ?? "living",
    roomName: opts.roomName ?? "客厅",
    isOnline: opts.isOnline ?? true,
    switchEntityId: `switch.${id}`,
    isOn: opts.isOn ?? false,
    powerWatts: null,
  });
}

beforeEach(() => {
  dom = mountTestWindow();
  suppressDailyUpdateCheck();
  window.localStorage.removeItem(SWITCH_LIGHT_MARKS_STORAGE_KEY);
  window.localStorage.removeItem(LOCAL_LIGHT_GROUPS_STORAGE_KEY);
});

afterEach(async () => {
  window.localStorage.removeItem(SWITCH_LIGHT_MARKS_STORAGE_KEY);
  await closeTestWindow(dom);
});

describe("Local Light Groups — Core Aggregation, Validation & Persistence", () => {
  it("computes on/online counts, lit-only brightness average, CT intersection, and shared room", () => {
    const l1 = makeLight("l1", "主灯", {
      roomId: "living",
      roomName: "客厅",
      isOn: true,
      brightnessPercent: 40,
      colorTempKelvin: 3500,
      minKelvin: 2700,
      maxKelvin: 6000,
    });
    const l2 = makeLight("l2", "射灯", {
      roomId: "living",
      roomName: "客厅",
      isOn: true,
      brightnessPercent: 80,
      colorTempKelvin: 4500,
      minKelvin: 3000,
      maxKelvin: 6500,
    });
    const l3 = makeLight("l3", "筒灯", {
      roomId: "living",
      roomName: "客厅",
      isOn: false,
      brightnessPercent: 100,
      minKelvin: 2700,
      maxKelvin: 5000,
    });
    const group = normalizeLocalLightGroup({
      id: `${LOCAL_LIGHT_GROUP_ID_PREFIX}g1`,
      name: "客厅全灯",
      memberIds: ["l1", "l2", "l3"],
    });
    const state = resolveLocalLightGroupState(group, [l1, l2, l3], new Set());
    assert.equal(state.isAvailable, true);
    assert.equal(state.isOn, true);
    assert.equal(state.onCount, 2);
    assert.equal(state.onlineCount, 3);
    // Average of lit dimmable members only: (40 + 80) / 2 = 60 (ignores off l3=100)
    assert.equal(state.brightnessPercent, 60);
    // Intersection of online CT ranges: [max(2700,3000,2700), min(6000,6500,5000)] = [3000, 5000]
    assert.deepEqual(state.colorTempRange, { min: 3000, max: 5000 });
    assert.equal(state.colorTempKelvin, 4000);
    assert.equal(state.sharedRoomId, "living");
    assert.equal(state.sharedRoomName, "客厅");
  });

  it("hides color temperature when online members have disjoint CT ranges and marks cross-room groups", () => {
    const warm = makeLight("warm", "暖光灯", {
      roomId: "living",
      roomName: "客厅",
      isOn: true,
      minKelvin: 2200,
      maxKelvin: 3000,
    });
    const cool = makeLight("cool", "冷光灯", {
      roomId: "study",
      roomName: "书房",
      isOn: true,
      minKelvin: 4000,
      maxKelvin: 6500,
    });
    const group = normalizeLocalLightGroup({ name: "跨房灯组", memberIds: ["warm", "cool"] });
    const state = resolveLocalLightGroupState(group, [warm, cool], new Set());
    assert.equal(state.supportsColorTemp, false);
    assert.equal(state.colorTempRange, null);
    assert.equal(state.sharedRoomId, null);
  });

  it("handles wall switches marked as lights and detects revoked marks", () => {
    const light = makeLight("l1", "吸顶灯", { isOn: true });
    const wallSwitch = makeWallSwitch("sw1", "客厅左键", { isOn: false });
    assert.equal(isEligibleLocalLightGroupMember(wallSwitch, new Set()), false);
    assert.equal(isEligibleLocalLightGroupMember(wallSwitch, new Set(["sw1"])), true);

    const group = normalizeLocalLightGroup({ name: "客厅组合", memberIds: ["l1", "sw1"] });
    const withMark = resolveLocalLightGroupState(group, [light, wallSwitch], new Set(["sw1"]));
    assert.equal(withMark.members.length, 2);
    assert.equal(withMark.ineligibleMemberIds.length, 0);

    // Revoking the mark turns sw1 into an ineligible member while preserving its ID.
    const withoutMark = resolveLocalLightGroupState(group, [light, wallSwitch], new Set());
    assert.equal(withoutMark.members.length, 1);
    assert.deepEqual(withoutMark.ineligibleMemberIds, ["sw1"]);
  });

  it("validates name, min/max member counts, ineligible devices, and preserves missing IDs on edit", () => {
    const lights = Array.from({ length: 13 }, (_, i) => makeLight(`l${i}`, `灯${i}`));
    const plug = makePlugDevice({ id: "plug1", name: "咖啡机插座" });
    const all = [...lights, plug];

    assert.equal(
      validateLocalLightGroupInput({ name: "   ", memberIds: ["l0", "l1"], devices: all, markedLightIds: new Set() }).ok,
      false,
    );
    assert.equal(
      validateLocalLightGroupInput({ name: "组", memberIds: ["l0"], devices: all, markedLightIds: new Set() }).ok,
      false,
    );
    assert.equal(
      validateLocalLightGroupInput({
        name: "组",
        memberIds: lights.map((l) => l.id),
        devices: all,
        markedLightIds: new Set(),
      }).ok,
      false,
    );
    assert.equal(
      validateLocalLightGroupInput({ name: "组", memberIds: ["l0", "plug1"], devices: all, markedLightIds: new Set() }).ok,
      false,
    );
    assert.equal(LOCAL_LIGHT_GROUP_MAX_MEMBERS, 12);

    // Editing preserves a temporarily missing member ID from another home/account.
    const editValid = validateLocalLightGroupInput({
      name: "跨家庭灯组",
      memberIds: ["l0", "other_home_light"],
      devices: all,
      markedLightIds: new Set(),
      preservedMissingIds: new Set(["other_home_light"]),
    });
    assert.equal(editValid.ok, true);
    if (editValid.ok) {
      assert.deepEqual(editValid.value, ["l0", "other_home_light"]);
    }
  });

  it("persists to localStorage and adopts member IDs across dual-source merges", () => {
    const g = normalizeLocalLightGroup({
      id: `${LOCAL_LIGHT_GROUP_ID_PREFIX}persist1`,
      name: "卧室灯组",
      memberIds: ["mi_light_1", "mi_light_2"],
      hideMembers: false,
    });
    saveLocalLightGroups([g]);
    const loaded = loadLocalLightGroups();
    assert.equal(loaded.length, 1);
    assert.equal(loaded[0]?.name, "卧室灯组");
    assert.equal(loaded[0]?.hideMembers, false);
    assert.deepEqual(loaded[0]?.memberIds, ["mi_light_1", "mi_light_2"]);

    // Reported as canonical -> orphaned.
    const adoptions = { ha_light_1: "mi_light_1" };
    const adopted = adoptLocalLightGroupMemberIds(loaded, adoptions);
    assert.equal(adopted.changed, true);
    assert.deepEqual(adopted.groups[0]?.memberIds, ["ha_light_1", "mi_light_2"]);

    // Every refresh repeats the report; canonical members must stay as they are.
    const repeated = adoptLocalLightGroupMemberIds(adopted.groups, adoptions);
    assert.equal(repeated.changed, false);
    assert.deepEqual(repeated.groups[0]?.memberIds, ["ha_light_1", "mi_light_2"]);
  });
});

describe("Local Light Groups — Power Fan-Out, Brightness/CT Control & Single-Action Undo", () => {
  it("toggles lit members off when any are on, turns all online on when all off, and supports single-action Undo", async () => {
    const l1 = makeLight("l1", "灯1", { isOn: true, brightnessPercent: 70 });
    const l2 = makeLight("l2", "灯2", { isOn: false, brightnessPercent: 50 });
    const l3 = makeLight("l3", "灯3", { isOnline: false, isOn: false });
    const { app, serviceCalls } = await mountHADevices([l1, l2, l3]);

    const created = app.createLocalLightGroup({ name: "客厅灯组", memberIds: ["l1", "l2", "l3"] });
    assert.equal(created.ok, true);
    if (!created.ok) return;
    const groupId = created.value.id;

    // 1. One member is on -> power toggle turns OFF only l1 (not l2 or offline l3).
    click(`[data-tile-id="${groupId}"] [data-toggle-device="${groupId}"]`);
    await setImmediate();
    await setImmediate();
    assert.deepEqual(
      serviceCalls.map((c) => `${c.domain}.${c.service}:${c.entity_id}`),
      ["light.turn_off:light.l1"],
    );
    assert.equal(app.lastUndoAction !== null, true);

    // 2. Now all online members are off -> power toggle turns ON both online members (l1 & l2), skipping offline l3.
    serviceCalls.length = 0;
    click(`[data-tile-id="${groupId}"] [data-toggle-device="${groupId}"]`);
    await setImmediate();
    await setImmediate();
    assert.deepEqual(
      serviceCalls.map((c) => `${c.domain}.${c.service}:${c.entity_id}`),
      ["light.turn_on:light.l1", "light.turn_on:light.l2"],
    );

    // 3. Single-action Undo restores both l1 and l2 back to off in one batch.
    serviceCalls.length = 0;
    await app.performUndo();
    assert.deepEqual(
      serviceCalls.map((c) => `${c.domain}.${c.service}:${c.entity_id}`).sort(),
      ["light.turn_off:light.l1", "light.turn_off:light.l2"],
    );
  });

  it("brightness slider wakes online members when all are off, adjusts only lit members when some are on, and turns off at 0%", async () => {
    const l1 = makeLight("l1", "灯1", { isOn: false, brightnessPercent: 40 });
    const l2 = makeLight("l2", "灯2", { isOn: false, brightnessPercent: 40 });
    const { app, serviceCalls } = await mountHADevices([l1, l2]);

    const created = app.createLocalLightGroup({ name: "书房灯组", memberIds: ["l1", "l2"] });
    assert.equal(created.ok, true);
    if (!created.ok) return;
    const groupId = created.value.id;

    // Expand group drawer
    app.expandedDeviceId = groupId;
    app.render();

    // Drag brightness to 55% while all are off -> wakes both l1 & l2 to 55%
    const slider = element<HTMLInputElement>(`[data-group-brightness="${groupId}"]`);
    slider.value = "55";
    slider.dispatchEvent(new Event("change", { bubbles: true }));
    await setImmediate();
    await setImmediate();
    assert.deepEqual(
      serviceCalls.map((c) => `${c.domain}.${c.service}:${c.entity_id}:${c.data.brightness_pct}`),
      ["light.turn_on:light.l1:55", "light.turn_on:light.l2:55"],
    );

    // Turn l2 off individually; now only l1 is lit
    serviceCalls.length = 0;
    const l2State = app.devices.find((d) => d.id === "l2");
    if (l2State && l2State.kind.kind === "light") l2State.kind.isOn = false;
    app.render();

    // Adjust brightness to 80% -> only lit l1 receives the command
    const slider2 = element<HTMLInputElement>(`[data-group-brightness="${groupId}"]`);
    slider2.value = "80";
    slider2.dispatchEvent(new Event("change", { bubbles: true }));
    await setImmediate();
    await setImmediate();
    assert.deepEqual(
      serviceCalls.map((c) => `${c.domain}.${c.service}:${c.entity_id}:${c.data.brightness_pct}`),
      ["light.turn_on:light.l1:80"],
    );

    // Drag brightness to 0% -> turns off lit l1
    serviceCalls.length = 0;
    const slider3 = element<HTMLInputElement>(`[data-group-brightness="${groupId}"]`);
    slider3.value = "0";
    slider3.dispatchEvent(new Event("change", { bubbles: true }));
    await setImmediate();
    await setImmediate();
    assert.deepEqual(
      serviceCalls.map((c) => `${c.domain}.${c.service}:${c.entity_id}`),
      ["light.turn_off:light.l1"],
    );
  });

  /** Four unlit grouped lights whose service calls stay in flight until `settle()`. */
  async function mountSlowGroup() {
    const ids = ["l1", "l2", "l3", "l4"];
    const { app, serviceCalls } = await mountHADevices(
      ids.map((id) => makeLight(id, id, { isOn: false, brightnessPercent: 40 })),
    );
    const created = app.createLocalLightGroup({ name: "慢灯组", memberIds: ids });
    assert.ok(created.ok);
    const internals = (window as unknown as { __TAURI_INTERNALS__: { invoke: (c: string, a?: unknown) => Promise<unknown> } })
      .__TAURI_INTERNALS__;
    const invoke = internals.invoke;
    const inFlight: Array<() => void> = [];
    internals.invoke = async (command, args) => {
      const result = await invoke(command, args);
      if (command === "ha_execute") await new Promise<void>((resolve) => inFlight.push(resolve));
      return result;
    };
    const tick = async () => {
      for (let i = 0; i < 5; i += 1) await setImmediate();
    };
    const settle = async () => {
      await tick();
      while (inFlight.length > 0) {
        inFlight.shift()!();
        await tick();
      }
    };
    const sent = () => serviceCalls.map((c) => `${c.service}:${c.entity_id}:${c.data.brightness_pct ?? ""}`);
    return { app, groupId: created.value.id, tick, settle, sent };
  }

  it("finishes waking every light before a later brightness change, and sends only the latest value", async () => {
    const { app, groupId, tick, settle, sent } = await mountSlowGroup();
    const results = [setLocalLightGroupBrightness(app, groupId, 30)];
    await tick();
    results.push(setLocalLightGroupBrightness(app, groupId, 50), setLocalLightGroupBrightness(app, groupId, 70));
    await settle();
    assert.deepEqual(await Promise.all(results), [true, false, true]);
    assert.deepEqual(sent(), [30, 70].flatMap((p) => ["l1", "l2", "l3", "l4"].map((id) => `turn_on:light.${id}:${p}`)));
  });

  it("drops a queued brightness change when a power tap follows it", async () => {
    const { app, groupId, tick, settle, sent } = await mountSlowGroup();
    const wake = setLocalLightGroupBrightness(app, groupId, 30);
    await tick();
    const queued = setLocalLightGroupBrightness(app, groupId, 70);
    const tap = toggleLocalLightGroupPower(app, groupId);
    assert.equal(await queued, false);
    await settle();
    assert.deepEqual(await Promise.all([wake, tap]), [false, true]);
    // Nothing was confirmed lit yet, so the tap turns every member on and the queued 70% never goes out.
    assert.deepEqual(sent(), [
      "turn_on:light.l1:30",
      "turn_on:light.l2:30",
      ...["l1", "l2", "l3", "l4"].map((id) => `turn_on:light.${id}:`),
    ]);
  });

  for (const laterValue of [null, 90]) {
    it(`orders slider values around a power tap still in its lock-screen check (later value: ${laterValue})`, async () => {
      const { app, groupId, tick, settle, sent } = await mountSlowGroup();
      const wake = setLocalLightGroupBrightness(app, groupId, 30);
      await tick();
      const stale = setLocalLightGroupBrightness(app, groupId, 70);
      const execute = app.executeIntents.bind(app);
      let unlock!: () => void;
      const lockCheck = new Promise<void>((resolve) => (unlock = resolve));
      app.executeIntents = async (...args) => {
        app.executeIntents = execute;
        await lockCheck;
        return execute(...args);
      };
      const tap = toggleLocalLightGroupPower(app, groupId);
      assert.equal(await stale, false);
      if (laterValue === null) {
        // The wake finishes during the check, so the tap has nothing left to preempt.
        await settle();
        assert.equal(await wake, true);
        unlock();
        await settle();
        assert.equal(await tap, true);
        assert.equal(sent().filter((call) => call.endsWith(":70")).length, 0);
      } else {
        // A value chosen after the tap survives the tap preempting the wake.
        const later = setLocalLightGroupBrightness(app, groupId, laterValue);
        unlock();
        await settle();
        assert.deepEqual(await Promise.all([wake, tap, later]), [false, true, true]);
        assert.deepEqual(sent().slice(-4), ["l1", "l2", "l3", "l4"].map((id) => `turn_on:light.${id}:90`));
      }
    });
  }

  it("color-temperature slider clamps to online intersection and only adjusts lit members", async () => {
    const l1 = makeLight("l1", "灯1", {
      isOn: true,
      colorTempKelvin: 3500,
      minKelvin: 3000,
      maxKelvin: 5000,
    });
    const l2 = makeLight("l2", "灯2", {
      isOn: false,
      colorTempKelvin: 4000,
      minKelvin: 2700,
      maxKelvin: 6500,
    });
    const { app, serviceCalls } = await mountHADevices([l1, l2]);

    const created = app.createLocalLightGroup({ name: "色温灯组", memberIds: ["l1", "l2"] });
    assert.equal(created.ok, true);
    if (!created.ok) return;
    const groupId = created.value.id;

    app.expandedDeviceId = groupId;
    app.render();

    const ctSlider = element<HTMLInputElement>(`[data-group-colortemp="${groupId}"]`);
    assert.equal(ctSlider.min, "3000");
    assert.equal(ctSlider.max, "5000");
    ctSlider.value = "4200";
    ctSlider.dispatchEvent(new Event("change", { bubbles: true }));
    await setImmediate();
    await setImmediate();
    assert.deepEqual(
      serviceCalls.map((c) => `${c.domain}.${c.service}:${c.entity_id}:${c.data.color_temp_kelvin}`),
      ["light.turn_on:light.l1:4200"],
    );
  });
});

describe("Local Light Groups — Folding, Search, All Off & UI Editor", () => {
  it("folds member cards when hideMembers is true, keeps them searchable and included in All Off, and never puts virtual group in All Off", async () => {
    const l1 = makeLight("l1", "客厅左射灯", { isOn: true });
    const l2 = makeLight("l2", "客厅右射灯", { isOn: true });
    const l3 = makeLight("l3", "书房台灯", { roomId: "study", roomName: "书房", isOn: true });
    const { app } = await mountHADevices([l1, l2, l3]);

    const created = app.createLocalLightGroup({
      name: "客厅射灯组",
      memberIds: ["l1", "l2"],
      hideMembers: true,
    });
    assert.equal(created.ok, true);
    if (!created.ok) return;
    const groupId = created.value.id;

    // Default view: group card is shown, folded members l1 & l2 are hidden, unrelated l3 stays visible
    const shownIds = app.presentationDevices.map((d) => d.id);
    assert.equal(shownIds.includes(groupId), true);
    assert.equal(shownIds.includes("l1"), false);
    assert.equal(shownIds.includes("l2"), false);
    assert.equal(shownIds.includes("l3"), true);

    // Search unfolds folded members AND can also match the group card itself
    app.panelSearch.query = "左射灯";
    assert.equal(app.presentationDevices.some((d) => d.id === "l1"), true);

    app.panelSearch.query = "射灯组";
    assert.equal(app.presentationDevices.some((d) => d.id === groupId), true);
    app.panelSearch.query = "";

    // All Off covers folded real members l1 & l2 and NEVER includes the virtual group card
    const allOffIds = app.allOffTargets.map((d) => d.id);
    assert.equal(allOffIds.includes("l1"), true);
    assert.equal(allOffIds.includes("l2"), true);
    assert.equal(allOffIds.includes(groupId), false);

    // Unfolding via hideMembers = false reveals l1 and l2 alongside the group card
    app.setLocalLightGroupHideMembers(groupId, false);
    const unfoldedIds = app.presentationDevices.map((d) => d.id);
    assert.equal(unfoldedIds.includes(groupId), true);
    assert.equal(unfoldedIds.includes("l1"), true);
    assert.equal(unfoldedIds.includes("l2"), true);
  });

  it("supports creating, editing, and deleting a local light group via the editor modal and Settings", async () => {
    const l1 = makeLight("l1", "床头左灯", { roomId: "bed", roomName: "卧室", isOn: true });
    const sw1 = makeWallSwitch("sw1", "卧室左键", { roomId: "bed", roomName: "卧室", isOn: false });
    markSwitchAsLight("sw1");
    const { app } = await mountHADevices([l1, sw1]);

    // Open create editor preselecting l1
    app.openLocalLightGroupEditor({ kind: "create", preselectedDeviceId: "l1" });
    const nameInput = element<HTMLInputElement>("#group-editor-name");
    nameInput.value = "卧室组合";
    nameInput.dispatchEvent(new Event("input", { bubbles: true }));

    // Select light-marked wall switch sw1
    click(`[data-group-editor-member="sw1"]`);
    click("[data-group-editor-save]");

    assert.equal(app.prompt, null);
    assert.equal(app.localLightGroups.length, 1);
    const groupId = app.localLightGroups[0]!.id;
    assert.equal(app.localLightGroups[0]!.name, "卧室组合");
    assert.deepEqual(app.localLightGroups[0]!.memberIds, ["l1", "sw1"]);

    // Settings General tab renders the Local Light Groups section
    app.openSettingsSheet("general");
    assert.ok(document.querySelector(`[data-settings-anchor="localLightGroups"]`));
    assert.ok(document.querySelector(`[data-edit-local-group="${groupId}"]`));

    // Delete from Settings asks first: groups have no undo
    click(`[data-delete-local-group="${groupId}"]`);
    assert.equal(app.localLightGroups.length, 1, "one tap must not delete the group");
    click("[data-group-editor-cancel-delete]");
    click("[data-prompt-cancel]");
    assert.equal(app.localLightGroups.length, 1);
    click(`[data-delete-local-group="${groupId}"]`);
    click(`[data-group-editor-confirm-delete="${groupId}"]`);
    assert.equal(app.localLightGroups.length, 0);
    assert.equal(app.prompt, null);
    unmarkSwitchAsLight("sw1");
  });

  it("mergeAndFoldLocalLightGroups keeps order stable and avoids duplicate IDs", () => {
    const l1 = makeLight("l1", "灯1");
    const l2 = makeLight("l2", "灯2");
    const l3 = makeLight("l3", "灯3");
    const g = normalizeLocalLightGroup({ name: "组", memberIds: ["l1", "l2"], hideMembers: true });
    const state = resolveLocalLightGroupState(g, [l1, l2, l3], new Set());
    const merged = mergeAndFoldLocalLightGroups([state], [l1, l2, l3], { foldMembers: true });
    assert.deepEqual(merged.map((d) => d.id), [g.id, "l3"]);
  });

  it("prunes deleted localgroup:* ID from layout.pinnedDeviceIds on group deletion", async () => {
    const l1 = makeLight("l1", "灯1");
    const l2 = makeLight("l2", "灯2");
    const { app } = await mountHADevices([l1, l2]);

    const created = app.createLocalLightGroup({ name: "置顶灯组", memberIds: ["l1", "l2"] });
    assert.equal(created.ok, true);
    if (!created.ok) return;
    const groupId = created.value.id;

    togglePinnedDevice(groupId, app.layout);
    app.saveLayout();
    assert.equal(isDevicePinned(groupId, app.layout), true);

    app.deleteLocalLightGroup(groupId);
    assert.equal(isDevicePinned(groupId, app.layout), false);
    assert.equal((app.layout.pinnedDeviceIds ?? []).includes(groupId), false);
  });

  it("preserves #group-editor-name DOM node, focus, and IME composition after emptyName error", async () => {
    const l1 = makeLight("l1", "灯1");
    const l2 = makeLight("l2", "灯2");
    const { app } = await mountHADevices([l1, l2]);

    app.openLocalLightGroupEditor({ kind: "create", preselectedDeviceId: "l1" });
    click(`[data-group-editor-member="l2"]`);
    // Trigger emptyName validation error
    click("[data-group-editor-save]");
    assert.ok(document.querySelector(".cc-group-editor-error"));

    const inputBefore = element<HTMLInputElement>("#group-editor-name");
    inputBefore.focus();
    assert.equal(document.activeElement, inputBefore);

    // First keystroke clears the validation error in place without re-rendering or dropping focus
    inputBefore.value = "客";
    inputBefore.dispatchEvent(new Event("input", { bubbles: true }));
    assert.equal(element<HTMLInputElement>("#group-editor-name"), inputBefore);
    assert.equal(document.activeElement, inputBefore);
    assert.equal(document.querySelector(".cc-group-editor-error"), null);

    // Enter while composing (IME candidate confirmation) does not submit the modal
    const composingEnter = new window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true });
    Object.defineProperty(composingEnter, "isComposing", { value: true });
    inputBefore.dispatchEvent(composingEnter);
    assert.notEqual(app.prompt, null);
    assert.equal(app.localLightGroups.length, 0);
  });

  it("surfaces user-facing feedback when confirmation-gated members are skipped (partial and full)", async () => {
    const l1 = makeLight("l1", "普通灯", { isOn: false });
    const l2 = makeLight("l2", "受控灯", { isOn: false });
    const { app, serviceCalls } = await mountHADevices([l1, l2]);

    const created = app.createLocalLightGroup({ name: "混合灯组", memberIds: ["l1", "l2"] });
    assert.equal(created.ok, true);
    if (!created.ok) return;
    const groupId = created.value.id;

    const origRequiresConfirmation = ManualControlPolicy.requiresConfirmation;
    try {
      // Partial block: l2 requires confirmation, l1 executes -> banner notes skipped member
      ManualControlPolicy.requiresConfirmation = (intent) => intent.targetId === "l2";
      click(`[data-tile-id="${groupId}"] [data-toggle-device="${groupId}"]`);
      await setImmediate();
      await setImmediate();
      assert.deepEqual(
        serviceCalls.map((c) => `${c.domain}.${c.service}:${c.entity_id}`),
        ["light.turn_on:light.l1"],
      );
      assert.ok(app.replyBanner?.text.includes("已跳过 1 盏需二次确认的成员"));

      // Full block: all targeted members require confirmation -> error banner shown, no commands sent
      serviceCalls.length = 0;
      ManualControlPolicy.requiresConfirmation = () => true;
      click(`[data-tile-id="${groupId}"] [data-toggle-device="${groupId}"]`);
      await setImmediate();
      await setImmediate();
      assert.equal(serviceCalls.length, 0);
      assert.equal(app.replyBanner?.isError, true);
      assert.ok(app.replyBanner?.text.includes("需要二次确认，未执行"));
    } finally {
      ManualControlPolicy.requiresConfirmation = origRequiresConfirmation;
    }
  });

  it("includes .light filter chip when a visible local light group exists without native light devices", async () => {
    const sw1 = makeWallSwitch("sw1", "客厅左键", { isOn: false });
    const sw2 = makeWallSwitch("sw2", "客厅右键", { isOn: true });
    markSwitchAsLight("sw1");
    markSwitchAsLight("sw2");
    try {
      // Pure unit check on kindChips
      assert.deepEqual(kindChips([sw1, sw2], { kind: "all" }, false), ["plug"]);
      assert.deepEqual(
        kindChips([sw1, sw2], { kind: "all" }, false, { hasVisibleLocalLightGroup: true }),
        ["light", "plug"],
      );

      // Integration check via app.renderKindBar()
      const { app } = await mountHADevices([sw1, sw2]);
      assert.equal(app.hasAnyVisibleLocalLightGroup, false);
      const created = app.createLocalLightGroup({ name: "开关灯组", memberIds: ["sw1", "sw2"] });
      assert.equal(created.ok, true);
      assert.equal(app.hasAnyVisibleLocalLightGroup, true);
      assert.ok(app.renderKindBar().includes('data-kind="light"'));
    } finally {
      unmarkSwitchAsLight("sw1");
      unmarkSwitchAsLight("sw2");
    }
  });

  it("invalidates Settings general tab cache key when local light group member online or power state changes", async () => {
    const l1 = makeLight("l1", "灯1", { isOnline: true, isOn: false });
    const l2 = makeLight("l2", "灯2", { isOnline: true, isOn: false });
    const { app } = await mountHADevices([l1, l2]);
    const created = app.createLocalLightGroup({ name: "缓存测试组", memberIds: ["l1", "l2"] });
    assert.equal(created.ok, true);

    const makeCtx = (): SettingsViewContext => ({
      settings: app.settings,
      layout: app.layout,
      devices: app.devices,
      localLightGroups: app.localLightGroups,
      activeTab: "connection",
      availableUpdate: null,
      isCheckingUpdate: false,
      isInstallingUpdate: false,
      updateStatusMessage: null,
      updateProgress: null,
      panelAnchor: "auto",
      isRecordingHotkey: false,
      hotkeyNeedsHint: false,
      hotkeyRegistrationError: null,
      escapeHtml: (s: string) => s,
    } as unknown as SettingsViewContext);

    const keyInitial = buildInactiveTabCacheKey(makeCtx(), "general");

    // Power state change on member l1 -> cache key must change
    const liveL1 = app.devices.find((d) => d.id === "l1");
    if (liveL1 && liveL1.kind.kind === "light") liveL1.kind.isOn = true;
    const keyAfterPowerOn = buildInactiveTabCacheKey(makeCtx(), "general");
    assert.notEqual(keyAfterPowerOn, keyInitial);

    // Online state change on member l2 -> cache key must change
    const liveL2 = app.devices.find((d) => d.id === "l2") as { isOnline: boolean } | undefined;
    if (liveL2) liveL2.isOnline = false;
    const keyAfterOffline = buildInactiveTabCacheKey(makeCtx(), "general");
    assert.notEqual(keyAfterOffline, keyAfterPowerOn);
  });

  it("updates group drawer brightness (0-100%) and color-temp readouts live on input and sets pointerIsDown", async () => {
    const l1 = makeLight("l1", "主灯", {
      isOn: true,
      brightnessPercent: 60,
      colorTempKelvin: 4000,
      minKelvin: 2700,
      maxKelvin: 6500,
    });
    const l2 = makeLight("l2", "射灯", {
      isOn: true,
      brightnessPercent: 80,
      colorTempKelvin: 4400,
      minKelvin: 3000,
      maxKelvin: 6000,
    });
    const { app } = await mountHADevices([l1, l2]);
    const root = app.root;
    app.applyCommand = async () => true;
    const created = app.createLocalLightGroup({ name: "客厅灯组", memberIds: ["l1", "l2"] });
    assert.equal(created.ok, true);
    if (!created.ok) return;

    app.expandedDeviceId = created.value.id;
    app.render();

    const briSlider = root.querySelector<HTMLInputElement>(`[data-group-brightness="${created.value.id}"]`);
    const ctSlider = root.querySelector<HTMLInputElement>(`[data-group-colortemp="${created.value.id}"]`);
    assert.ok(briSlider, "group brightness slider should render in expanded drawer");
    assert.ok(ctSlider, "group color-temp slider should render in expanded drawer");

    const briGroup = briSlider.closest(".cc-slider-group");
    const briStrong = briGroup?.querySelector<HTMLElement>(".cc-slider-label strong");
    const briReadout = briGroup?.querySelector<HTMLElement>(".cc-liquid-readout");
    assert.equal(briStrong?.textContent, "70%");

    // Drag brightness to 0% (must allow 0%, not clamp to 1%)
    briSlider.value = "0";
    briSlider.dispatchEvent(new Event("input", { bubbles: true }));
    assert.equal(app.pointerIsDown, true, "dragging group brightness slider should set pointerIsDown");
    assert.equal(briStrong?.textContent, "0%");
    assert.equal(briReadout?.textContent, "0%");
    assert.equal(briSlider.getAttribute("aria-valuenow"), "0");
    assert.equal(briSlider.getAttribute("aria-valuetext"), "0%");

    // Drag brightness to 42%
    briSlider.value = "42";
    briSlider.dispatchEvent(new Event("input", { bubbles: true }));
    assert.equal(briStrong?.textContent, "42%");
    assert.equal(briReadout?.textContent, "42%");
    assert.equal(briSlider.getAttribute("aria-valuenow"), "42");
    assert.equal(briSlider.getAttribute("aria-valuetext"), "42%");

    // Commit change clears pointerIsDown
    briSlider.dispatchEvent(new Event("change", { bubbles: true }));
    assert.equal(app.pointerIsDown, false);

    // Drag color temperature slider live
    const ctGroup = ctSlider.closest(".cc-slider-group");
    const ctStrong = ctGroup?.querySelector<HTMLElement>(".cc-slider-label strong");
    const ctReadout = ctGroup?.querySelector<HTMLElement>(".cc-liquid-readout");
    ctSlider.value = "5200";
    ctSlider.dispatchEvent(new Event("input", { bubbles: true }));
    assert.equal(app.pointerIsDown, true, "dragging group color-temp slider should set pointerIsDown");
    assert.equal(ctStrong?.textContent, "5200K");
    assert.equal(ctReadout?.textContent, "5200K");
    assert.equal(ctSlider.getAttribute("aria-valuenow"), "5200");
    assert.equal(ctSlider.getAttribute("aria-valuetext"), "5200K");

    ctSlider.dispatchEvent(new Event("change", { bubbles: true }));
    assert.equal(app.pointerIsDown, false);
  });

  it("invalidates reconciler deviceFastStateKey when expanded drawer member state swaps with equal onCount or alias changes", async () => {
    const l1 = makeLight("l1", "灯A", { isOnline: true, isOn: true });
    const l2 = makeLight("l2", "灯B", { isOnline: true, isOn: false });
    const { app } = await mountHADevices([l1, l2]);
    const root = app.root;
    const created = app.createLocalLightGroup({ name: "客厅灯组", memberIds: ["l1", "l2"] });
    assert.equal(created.ok, true);
    if (!created.ok) return;

    const groupId = created.value.id;
    app.expandedDeviceId = groupId;
    app.render();

    const pipeline = (app as unknown as {
      pipeline: { deviceFastStateKey(host: typeof app, device: SmartDevice, span: number): string };
    }).pipeline;
    const findCard = (): SmartDevice => {
      const card = app.presentationDevices.find((d) => d.id === groupId);
      assert.ok(card, "group card should be present");
      return card;
    };

    const keyBefore = pipeline.deviceFastStateKey(app, findCard(), 2);
    assert.equal(
      root.querySelector(`[data-group-member-toggle="l1"]`)?.classList.contains("is-active"),
      true,
    );
    assert.equal(
      root.querySelector(`[data-group-member-toggle="l2"]`)?.classList.contains("is-active"),
      false,
    );

    // Swap power states: l1 off, l2 on (onCount remains 1/2!)
    const liveL1 = app.devices.find((d) => d.id === "l1");
    const liveL2 = app.devices.find((d) => d.id === "l2");
    if (liveL1 && liveL1.kind.kind === "light") liveL1.kind.isOn = false;
    if (liveL2 && liveL2.kind.kind === "light") liveL2.kind.isOn = true;

    const keyAfterSwap = pipeline.deviceFastStateKey(app, findCard(), 2);
    assert.notEqual(
      keyAfterSwap,
      keyBefore,
      "deviceFastStateKey must change when member active states swap even with equal onCount",
    );

    app.render();
    assert.equal(
      root.querySelector(`[data-group-member-toggle="l1"]`)?.classList.contains("is-active"),
      false,
    );
    assert.equal(
      root.querySelector(`[data-group-member-toggle="l2"]`)?.classList.contains("is-active"),
      true,
    );

    // Change member alias
    app.layout.aliases.l1 = "沙发射灯";
    const keyAfterAlias = pipeline.deviceFastStateKey(app, findCard(), 2);
    assert.notEqual(
      keyAfterAlias,
      keyAfterSwap,
      "deviceFastStateKey must change when a member alias changes",
    );
  });

  it("uses aliased device names consistently for wall-switch eligibility across picker, context menu, and validation", async () => {
    const l1 = makeLight("l1", "吸顶灯");
    const plainSwitch = makeWallSwitch("sw_plain", "客厅开关");
    const lightSwitch = makeWallSwitch("sw_light", "筒灯开关");
    const { app } = await mountHADevices([l1, plainSwitch, lightSwitch]);
    const root = app.root;

    // Initially (unmarked): sw_plain has no light keyword -> ineligible; sw_light has "灯" -> eligible
    let eligibleIds = eligibleLocalLightGroupMembersForHost(app).map((d) => d.id);
    assert.equal(eligibleIds.includes("sw_plain"), false);
    assert.equal(eligibleIds.includes("sw_light"), true);

    // Alias sw_plain to include "灯", and alias sw_light to a hazardous appliance name
    app.layout.aliases.sw_plain = "客厅主灯";
    app.layout.aliases.sw_light = "热水器";
    app.render();

    eligibleIds = eligibleLocalLightGroupMembersForHost(app).map((d) => d.id);
    assert.equal(
      eligibleIds.includes("sw_plain"),
      true,
      "wall switch aliased to include 灯 should be eligible in picker",
    );
    assert.equal(
      eligibleIds.includes("sw_light"),
      false,
      "wall switch aliased to a hazardous name should be ineligible in picker",
    );

    // Context menu for sw_plain shows "创建灯组…"
    app.ctxMenu = { deviceId: "sw_plain", x: 10, y: 10 };
    app.render();
    assert.ok(
      root.querySelector('[data-create-local-group="sw_plain"]'),
      "context menu should offer Create Light Group for wall switch aliased as a light",
    );

    // Context menu for sw_light (aliased to 热水器) hides "创建灯组…"
    app.ctxMenu = { deviceId: "sw_light", x: 10, y: 10 };
    app.render();
    assert.equal(
      root.querySelector('[data-create-local-group="sw_light"]'),
      null,
      "context menu should not offer Create Light Group for wall switch aliased to hazardous name",
    );

    // Validation agrees with picker & context menu
    const okRes = app.createLocalLightGroup({ name: "别名灯组", memberIds: ["l1", "sw_plain"] });
    assert.equal(okRes.ok, true);

    const badRes = app.createLocalLightGroup({ name: "危险别名组", memberIds: ["l1", "sw_light"] });
    assert.equal(badRes.ok, false);
    if (!badRes.ok) {
      assert.equal(badRes.error.kind, "ineligibleMember");
    }
  });

  it("finds a group in search when its members are only eligible through aliases", async () => {
    const { app } = await mountHADevices([
      makeWallSwitch("sw_a", "左键", { isOn: true }),
      makeWallSwitch("sw_b", "右键"),
    ]);
    app.layout.aliases.sw_a = "客厅主灯";
    app.layout.aliases.sw_b = "客厅筒灯";
    const created = app.createLocalLightGroup({ name: "氛围组合", memberIds: ["sw_a", "sw_b"] });
    assert.ok(created.ok);

    app.panelSearch.query = "氛围组合";
    app.render();
    const card = app.presentationDevices.find((device) => device.id === created.value.id);
    assert.ok(card, "search must resolve members with the same aliases as the panel");
    assert.equal(card.isOnline, true);
    assert.ok(card.kind.kind === "light" && card.kind.isOn);
  });

  it("pins the popover while the editor is open and releases it on save, cancel, and delete", async () => {
    const { app } = await mountHADevices([makeLight("l1", "主灯"), makeLight("l2", "射灯")]);
    const pins: unknown[] = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: (cmd: string, args?: Record<string, unknown>) => {
          if (cmd === "set_pin_popover") pins.push(args?.pin);
          return Promise.resolve(null);
        },
      },
      configurable: true,
    });
    const typeName = (): void => {
      const input = element<HTMLInputElement>("#group-editor-name");
      input.value = "组合";
      input.dispatchEvent(new Event("input", { bubbles: true }));
    };

    app.openLocalLightGroupEditor({ kind: "create", preselectedDeviceId: "l1" });
    assert.equal(pins.at(-1), true, "a focus change while naming the group must not hide the panel");
    typeName();
    click('[data-group-editor-member="l2"]');
    click("[data-group-editor-save]");
    assert.equal(pins.at(-1), false);

    const groupId = app.localLightGroups[0]!.id;
    app.openLocalLightGroupEditor({ kind: "edit", groupId });
    assert.equal(pins.at(-1), true);
    click("[data-prompt-cancel]");
    assert.equal(pins.at(-1), false);

    app.openLocalLightGroupEditor({ kind: "edit", groupId }, { confirmingDelete: true });
    click(`[data-group-editor-confirm-delete="${groupId}"]`);
    assert.equal(pins.at(-1), false);
    assert.equal(app.localLightGroups.length, 0);
  });

  it("styles only with custom properties that exist", () => {
    const css = readFileSync(new URL("../src/ui/styles.css", import.meta.url), "utf8");
    const defined = new Set([...css.matchAll(/(--[\w-]+)\s*:/g)].map((match) => match[1]));
    const section = css.slice(css.indexOf("Local Light Groups (drawer"));
    const missing = [...section.matchAll(/var\((--[\w-]+)\)/g)].map((match) => match[1]).filter((name) => !defined.has(name));
    assert.deepEqual([...new Set(missing)], []);
  });
});
