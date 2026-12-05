import assert from "node:assert/strict";
import { describe, it } from "node:test";

import type { SmartDevice } from "../src/core/models.js";
import { isActiveDevice } from "../src/core/models.js";
import {
  filterByListCut,
  foldGroupedLights,
  kindChips,
  memberGroupOwners,
  showsKindRow,
  type DeviceKindTag,
  type DeviceListCut,
} from "../src/ui/listCut.js";
import {
  makeClimateDevice,
  makeCoverDevice,
  makeFanDevice,
  makeLightDevice,
  makeSensorDevice,
  makeSpeakerDevice,
  makeTvDevice,
} from "./helpers/fixtures.js";

const light = (id: string, roomName: string, isOnline = true, isOn = true): SmartDevice =>
  makeLightDevice({
    id,
    name: id,
    roomId: roomName,
    roomName,
    model: "m",
    isOnline,
    entityId: id,
    isOn,
    brightnessPercent: null,
    colorTempKelvin: null,
  });

const climate = (id: string, name: string, roomName: string, hvacMode = "heat"): SmartDevice =>
  makeClimateDevice({
    id,
    name,
    roomId: roomName,
    roomName,
    model: "m",
    entityId: id,
    hvacMode,
    availableModes: ["heat", "off"],
    targetTemperature: 22,
    currentTemperature: null,
    fanMode: null,
    availableFanModes: [],
  });

const fan = (id: string, name: string, roomName: string): SmartDevice =>
  makeFanDevice({
    id,
    name,
    roomId: roomName,
    roomName,
    model: "m",
    entityId: id,
    percentage: 40,
    presetMode: null,
    availablePresetModes: [],
  });

const sensor = (id: string, roomName: string): SmartDevice =>
  makeSensorDevice({ id, name: id, roomId: roomName, roomName, model: "m", temperature: 22, humidity: 40, battery: 90 });

const heater = climate("climate.heater", "电暖器", "客厅");
const purifier = fan("fan.purifier", "净化器", "书房");
const living = light("light.living", "客厅");
const study = light("light.study", "书房");
const offline = light("light.offline", "书房", false);

describe("device list cut", () => {
  it("keeps online lights from every room and drops the other kinds", () => {
    const cut: DeviceListCut = { kind: "deviceKind", tag: "light" };
    const shown = filterByListCut([purifier, study, heater, living, offline], cut, true);
    assert.deepEqual(shown.map((dev) => dev.id), ["light.study", "light.living"]);
  });

  it("keeps a heater on climate and a purifier on fan", () => {
    const devices = [purifier, heater, living];
    assert.deepEqual(
      filterByListCut(devices, { kind: "deviceKind", tag: "climate" }, true).map((dev) => dev.name),
      ["电暖器"],
    );
    assert.deepEqual(
      filterByListCut(devices, { kind: "deviceKind", tag: "fan" }, true).map((dev) => dev.name),
      ["净化器"],
    );
  });

  it("compares the room arm by room id, not the display name", () => {
    const cnLiving = { ...living, roomId: "account-cn/ke_ting" };
    const deLiving = { ...light("light.de_living", "客厅"), roomId: "account-de/ke_ting" };
    const shown = filterByListCut(
      [cnLiving, deLiving, study],
      { kind: "room", roomId: "account-cn/ke_ting", roomName: "客厅" },
      false,
    );
    assert.deepEqual(shown.map((dev) => dev.id), ["light.living"]);
  });

  it("orders chips by rank, and keeps a selected tag that has no device", () => {
    assert.deepEqual(
      kindChips([purifier, living, heater], { kind: "all" }, false),
      ["climate", "light", "fan"],
    );
    const selected: DeviceListCut = { kind: "deviceKind", tag: "plug" };
    assert.deepEqual(
      kindChips([sensor("sensor.living", "客厅"), heater], selected, true),
      ["climate", "plug", "sensor"],
    );
  });

  it("shows the kind row on a room cut when two tags exist", () => {
    const chips: DeviceKindTag[] = ["climate", "light"];
    assert.equal(showsKindRow(chips, { kind: "room", roomId: "客厅", roomName: "客厅" }), true);
    assert.equal(showsKindRow(["light"], { kind: "all" }), false);
    assert.equal(showsKindRow(["light"], { kind: "deviceKind", tag: "light" }), true);
  });

  it("matches the exact active devices counted by isActiveDevice and excludes offline, sensors, covers, standby, and hidden devices", () => {
    const lightOff = light("light.off", "客厅", true, false);
    const climateModeOff = climate("climate.off_mode", "书房空调", "书房", "off");
    const openCurtain = makeCoverDevice({
      id: "cover.open",
      name: "客厅窗帘",
      roomId: "客厅",
      roomName: "客厅",
      model: "lumi.curtain",
      entityId: "cover.open",
      positionPercent: 60,
      openDescription: null,
      closeDescription: null,
      pauseDescription: null,
      batteryPercent: null,
    });
    const standbyTv = makeTvDevice({
      id: "tv.standby",
      name: "客厅电视",
      roomId: "客厅",
      roomName: "客厅",
      model: "xiaomi.tv",
      mediaEntityId: "media_player.tv",
      state: "standby",
      volumePercent: 20,
      volumeWritable: true,
      volumePresent: true,
      powerWritable: true,
      playback: null,
    });
    const playingSpeaker = makeSpeakerDevice({
      id: "speaker.play",
      name: "小爱音箱",
      roomId: "书房",
      roomName: "书房",
      model: "xiaomi.wifispeaker",
      mediaEntityId: "media_player.spk",
      state: "playing",
      volumePercent: 40,
      ttsActionId: null,
      directiveActionId: null,
      playMusicButtonId: null,
      stopAlarmButtonId: null,
    });
    const hiddenActive = light("light.hidden_on", "客厅");
    const devices = [
      purifier,
      heater,
      living,
      lightOff,
      offline,
      climateModeOff,
      sensor("sensor.env", "客厅"),
      openCurtain,
      standbyTv,
      playingSpeaker,
      hiddenActive,
    ];

    const filteredWithHiddenExcluded = filterByListCut(
      devices,
      { kind: "active" },
      false,
      { hiddenIds: ["light.hidden_on"] },
    );
    const countedWithoutHidden = devices.filter((d) => d.id !== "light.hidden_on" && isActiveDevice(d));
    assert.deepEqual(
      filteredWithHiddenExcluded.map((d) => d.id),
      countedWithoutHidden.map((d) => d.id),
    );
    assert.deepEqual(
      filteredWithHiddenExcluded.map((d) => d.id),
      ["fan.purifier", "climate.heater", "light.living", "speaker.play"],
    );
  });
});

describe("light-group folding (#214)", () => {
  it("maps every member did to its first owning group", () => {
    const owners = memberGroupOwners(
      new Map([
        ["group.living", ["dev.a", "dev.b"]],
        ["group.bedroom", ["dev.b", "dev.c"]],
      ]),
    );
    assert.deepEqual([...owners], [
      ["dev.a", "group.living"],
      ["dev.b", "group.living"],
      ["dev.c", "group.bedroom"],
    ]);
  });

  it("folds members into a listed group card and leaves unknown devices alone", () => {
    const group = light("group.living", "客厅");
    const memberA = light("dev.a", "客厅");
    const memberB = light("dev.b", "客厅");
    const unrelated = light("dev.other", "客厅");
    const devices = [group, memberA, memberB, unrelated];
    const owners = new Map<string, string>([
      ["dev.a", "group.living"],
      ["dev.b", "group.living"],
      ["dev.outside", "group.living"],
    ]);
    const folded = foldGroupedLights(devices, owners);
    assert.notEqual(folded, devices);
    assert.deepEqual(folded.map((device) => device.id), ["group.living", "dev.other"]);
  });

  it("keeps members visible when their group is only a retained offline card", () => {
    const group = { ...light("group.living", "客厅"), isOnline: false, telemetryStale: true };
    const folded = foldGroupedLights([group, light("dev.a", "客厅")], new Map([["dev.a", "group.living"]]));
    assert.deepEqual(folded.map((device) => device.id), ["group.living", "dev.a"]);
  });

  it("keeps members visible when their group card is filtered out", () => {
    const member = light("dev.a", "书房");
    const folded = foldGroupedLights([member], new Map([["dev.a", "group.away"]]));
    assert.deepEqual(folded.map((device) => device.id), ["dev.a"]);
  });
});
