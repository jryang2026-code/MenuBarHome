import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  DeviceDeduplicator,
  RoomIdentityRegistry,
  makeDeviceSourceIdentity,
  type DualSourceInputSnapshot,
} from "../src/core/dualSourceProvider.js";
import { chineseRoomDeviceIds } from "../src/core/assistant/chineseIntentTables.js";
import { planQuickAction } from "../src/core/quickActions.js";
import { filterByListCut } from "../src/ui/listCut.js";
import { applyRoomOrder } from "../src/ui/panelPrefs.js";
import { isRetainedOffline, type ConnectionStatus, type HomeBackend, type SmartDevice } from "../src/core/models.js";

type CandidateState = "fresh" | "staleOnline" | "offline";

function makeLamp(
  id: string,
  entityId: string,
  state: CandidateState,
  options: {
    readonly highScore?: boolean;
    readonly accountId?: string;
    readonly roomId?: string;
    readonly roomName?: string;
    readonly isOn?: boolean;
  } = {},
): SmartDevice & { readonly accountId?: string } {
  const high = options.highScore === true;
  return {
    id,
    name: "客厅灯",
    roomId: options.roomId ?? "living",
    roomName: options.roomName ?? "客厅",
    model: "yeelink.light.ceiling1",
    isOnline: state !== "offline",
    ...(state === "staleOnline" ? { telemetryStale: true } : {}),
    ...(options.accountId ? { accountId: options.accountId } : {}),
    kind: {
      kind: "light",
      entityId,
      isOn: options.isOn ?? true,
      brightnessPercent: high ? 80 : null,
      colorTempKelvin: high ? 4000 : null,
      minKelvin: 2700,
      maxKelvin: 6500,
      currentEffect: null,
      availableEffects: high ? ["Reading", "Movie"] : [],
      powerWritable: true,
      brightnessWritable: high,
      colorWritable: high,
    },
  };
}

function makePairedSnapshots(args: {
  readonly haState: CandidateState;
  readonly miState: CandidateState;
  readonly haHighScore?: boolean;
  readonly miHighScore?: boolean;
  readonly miAccountId?: string;
  readonly miAccountStatuses?: Readonly<Record<string, ConnectionStatus>>;
}): { readonly ha: DualSourceInputSnapshot; readonly mi: DualSourceInputSnapshot } {
  const haDev = makeLamp("ha-lamp-1", "light.living_1", args.haState, { highScore: args.haHighScore });
  const miDev = makeLamp("55001122", "miot:55001122:2", args.miState, {
    highScore: args.miHighScore,
    accountId: args.miAccountId,
  });
  const sharedIdentity = makeDeviceSourceIdentity({
    dids: ["55001122"],
    model: "yeelink.light.ceiling1",
    name: "客厅灯",
    roomName: "客厅",
    kindTag: "light",
  });
  return {
    ha: {
      home: { devices: [haDev], rooms: [{ id: "living", name: "客厅", deviceCount: 1 }], environmentReadings: [], scenes: [] },
      identities: { [haDev.id]: sharedIdentity },
    },
    mi: {
      home: { devices: [miDev], rooms: [{ id: "mi_living", name: "客厅", deviceCount: 1 }], environmentReadings: [], scenes: [] },
      identities: { [miDev.id]: sharedIdentity },
      ...(args.miAccountStatuses ? { accountStatuses: args.miAccountStatuses } : {}),
    },
  };
}

describe("MBH-06: Windows dual-source winner and pin decision parity with macOS", () => {
  it("orders fresh-online > stale-online > offline across the 3x3 matrix even when the losing side has a higher score", () => {
    const rank: Record<CandidateState, number> = { fresh: 2, staleOnline: 1, offline: 0 };
    const states: readonly CandidateState[] = ["fresh", "staleOnline", "offline"];

    for (const haState of states) {
      for (const miState of states) {
        const label = `HA=${haState} vs Mi=${miState}`;
        if (rank[haState] !== rank[miState]) {
          const expectedWinner: HomeBackend = rank[haState] > rank[miState] ? "homeAssistant" : "xiaomiCloud";
          const loserIsMi = expectedWinner === "homeAssistant";
          const { ha, mi } = makePairedSnapshots({
            haState,
            miState,
            haHighScore: !loserIsMi,
            miHighScore: loserIsMi,
          });
          const res = DeviceDeduplicator.merge({ homeAssistant: ha, xiaomiCloud: mi });
          assert.equal(res.home.devices.length, 1, label);
          const card = res.home.devices[0]!;
          const route = res.routes[card.id]!;
          assert.equal(card.sourceBackend, expectedWinner, `${label}: higher score on loser must not flip winner`);
          assert.equal(route.backend, expectedWinner, `${label}: route backend`);

          const winnerState = expectedWinner === "homeAssistant" ? haState : miState;
          if (winnerState === "staleOnline") {
            assert.equal(card.isOnline, false, `${label}: stale winner card stays isOnline:false`);
            assert.equal(card.telemetryStale, true, `${label}: stale winner card stays telemetryStale:true`);
            assert.equal(isRetainedOffline(card), true, `${label}: stale winner card stays retained-offline`);
            assert.equal(route.sourceDevice.isOnline, false, `${label}: stale route sourceDevice stays isOnline:false`);
            assert.equal(route.sourceDevice.telemetryStale, true, `${label}: stale route sourceDevice stays telemetryStale:true`);
          } else {
            assert.equal(card.isOnline, true, `${label}: fresh winner stays isOnline:true`);
            assert.equal(card.telemetryStale, undefined, `${label}: fresh winner not stale`);
          }
        } else {
          // Equal tier: tie-break goes to higher capability score, then HA on equal score.
          const equal = makePairedSnapshots({ haState, miState });
          const resEqual = DeviceDeduplicator.merge({ homeAssistant: equal.ha, xiaomiCloud: equal.mi });
          assert.equal(resEqual.home.devices[0]?.sourceBackend, "homeAssistant", `${label}: equal score prefers HA`);

          const miRicher = makePairedSnapshots({ haState, miState, miHighScore: true });
          const resMiRicher = DeviceDeduplicator.merge({ homeAssistant: miRicher.ha, xiaomiCloud: miRicher.mi });
          assert.equal(resMiRicher.home.devices[0]?.sourceBackend, "xiaomiCloud", `${label}: higher score Mi wins tie`);

          if (haState === "staleOnline") {
            const card = resMiRicher.home.devices[0]!;
            const route = resMiRicher.routes[card.id]!;
            assert.equal(card.isOnline, false, `${label}: stale tie winner stays isOnline:false`);
            assert.equal(card.telemetryStale, true, `${label}: stale tie winner stays telemetryStale:true`);
            assert.equal(route.alternateDevice?.isOnline, false, `${label}: stale alternate stays isOnline:false`);
            assert.equal(route.alternateDevice?.telemetryStale, true, `${label}: stale alternate stays telemetryStale:true`);
          }
        }
      }
    }
  });

  it("forces backend-disconnected and account-disconnected Mi candidates offline just like macOS candidates(...)", () => {
    // 1) miConnected: false -> Mi forced offline, loses to higher-score offline HA (and HA tie-break).
    const backendDisc = makePairedSnapshots({ haState: "offline", miState: "fresh", haHighScore: true });
    const resBackendDisc = DeviceDeduplicator.merge({
      homeAssistant: backendDisc.ha,
      xiaomiCloud: backendDisc.mi,
      miConnected: false,
    });
    assert.equal(resBackendDisc.home.devices[0]?.sourceBackend, "homeAssistant");
    assert.equal(resBackendDisc.routes[resBackendDisc.home.devices[0]!.id]?.alternateDevice?.isOnline, false);
    assert.equal(resBackendDisc.routes[resBackendDisc.home.devices[0]!.id]?.alternateDevice?.telemetryStale, true);

    // 2) Account status disconnected -> forced offline, loses to higher-score offline HA.
    const accDisc = makePairedSnapshots({
      haState: "offline",
      miState: "fresh",
      haHighScore: true,
      miAccountId: "cn:100",
      miAccountStatuses: { "cn:100": { kind: "disconnected", reason: "timeout" } },
    });
    const resAccDisc = DeviceDeduplicator.merge({ homeAssistant: accDisc.ha, xiaomiCloud: accDisc.mi });
    assert.equal(resAccDisc.home.devices[0]?.sourceBackend, "homeAssistant");

    // 3) Account status connecting (!isConnected on macOS) -> forced offline, loses to higher-score offline HA.
    const accConn = makePairedSnapshots({
      haState: "offline",
      miState: "fresh",
      haHighScore: true,
      miAccountId: "cn:100",
      miAccountStatuses: { "cn:100": { kind: "connecting" } },
    });
    const resAccConn = DeviceDeduplicator.merge({ homeAssistant: accConn.ha, xiaomiCloud: accConn.mi });
    assert.equal(resAccConn.home.devices[0]?.sourceBackend, "homeAssistant");

    // 4) Backend disconnected Mi cannot beat stale-online HA even with higher score on Mi.
    const vsStaleHa = makePairedSnapshots({ haState: "staleOnline", miState: "fresh", miHighScore: true });
    const resVsStaleHa = DeviceDeduplicator.merge({
      homeAssistant: vsStaleHa.ha,
      xiaomiCloud: vsStaleHa.mi,
      miConnected: false,
    });
    assert.equal(resVsStaleHa.home.devices[0]?.sourceBackend, "homeAssistant");
    assert.equal(resVsStaleHa.home.devices[0]?.isOnline, false);
    assert.equal(resVsStaleHa.home.devices[0]?.telemetryStale, true);
  });

  it("matches macOS pin logic: offline pin cannot displace stale-online winner, while same-tier pin wins", () => {
    const cases: ReadonlyArray<{
      readonly label: string;
      readonly haState: CandidateState;
      readonly miState: CandidateState;
      readonly pin: HomeBackend;
      readonly expectedWinner: HomeBackend;
      readonly expectedFallback: boolean;
      readonly expectedCardOnline: boolean;
      readonly expectedCardStale: boolean | undefined;
    }> = [
      {
        label: "fresh HA vs fresh Mi, pin Mi -> Mi wins",
        haState: "fresh",
        miState: "fresh",
        pin: "xiaomiCloud",
        expectedWinner: "xiaomiCloud",
        expectedFallback: false,
        expectedCardOnline: true,
        expectedCardStale: undefined,
      },
      {
        label: "fresh HA vs staleOnline Mi, pin Mi -> fresh HA wins with fallbackActive",
        haState: "fresh",
        miState: "staleOnline",
        pin: "xiaomiCloud",
        expectedWinner: "homeAssistant",
        expectedFallback: true,
        expectedCardOnline: true,
        expectedCardStale: undefined,
      },
      {
        label: "staleOnline HA vs staleOnline Mi, pin Mi -> Mi wins (output still stale/offline)",
        haState: "staleOnline",
        miState: "staleOnline",
        pin: "xiaomiCloud",
        expectedWinner: "xiaomiCloud",
        expectedFallback: false,
        expectedCardOnline: false,
        expectedCardStale: true,
      },
      {
        label: "staleOnline HA vs offline Mi, pin Mi -> staleOnline HA stays winner",
        haState: "staleOnline",
        miState: "offline",
        pin: "xiaomiCloud",
        expectedWinner: "homeAssistant",
        expectedFallback: false,
        expectedCardOnline: false,
        expectedCardStale: true,
      },
      {
        label: "offline HA vs staleOnline Mi, pin HA -> staleOnline Mi stays winner",
        haState: "offline",
        miState: "staleOnline",
        pin: "homeAssistant",
        expectedWinner: "xiaomiCloud",
        expectedFallback: false,
        expectedCardOnline: false,
        expectedCardStale: true,
      },
      {
        label: "offline HA vs offline Mi, pin Mi -> Mi wins",
        haState: "offline",
        miState: "offline",
        pin: "xiaomiCloud",
        expectedWinner: "xiaomiCloud",
        expectedFallback: false,
        expectedCardOnline: false,
        expectedCardStale: undefined,
      },
    ];

    for (const c of cases) {
      const { ha, mi } = makePairedSnapshots({ haState: c.haState, miState: c.miState });
      const res = DeviceDeduplicator.merge({
        homeAssistant: ha,
        xiaomiCloud: mi,
        pinnedBackends: { "ha-lamp-1": c.pin },
      });
      const card = res.home.devices[0]!;
      assert.equal(card.sourceBackend, c.expectedWinner, c.label);
      assert.equal(card.fallbackActive, c.expectedFallback, `${c.label}: fallbackActive`);
      assert.equal(card.isOnline, c.expectedCardOnline, `${c.label}: isOnline`);
      assert.equal(card.telemetryStale, c.expectedCardStale, `${c.label}: telemetryStale`);
    }
  });

  it("keeps reconcilePairedHALightGroups clamping reflected in winner choice", () => {
    const haMember = makeLamp("ha-member", "light.member", "offline");
    const haGroup = makeLamp("ha-group", "light.group_1", "fresh", { highScore: true });
    const miMember = makeLamp("77001122", "miot:77001122:2", "fresh");
    const miGroup = makeLamp("group.900", "miot:group.900:2", "fresh");
    const memberId = makeDeviceSourceIdentity({ dids: ["77001122"], model: "yeelink.light.ceiling1", name: "成员灯", roomName: "客厅", kindTag: "light" });
    const groupId = makeDeviceSourceIdentity({ dids: ["group.900"], model: "yeelink.light.ceiling1", name: "客厅灯组", roomName: "客厅", kindTag: "light" });

    const res = DeviceDeduplicator.merge({
      homeAssistant: {
        home: { devices: [haMember, haGroup], rooms: [{ id: "living", name: "客厅", deviceCount: 2 }], environmentReadings: [], scenes: [] },
        identities: { [haMember.id]: memberId, [haGroup.id]: groupId },
      },
      xiaomiCloud: {
        home: { devices: [miMember, miGroup], rooms: [{ id: "mi_living", name: "客厅", deviceCount: 2 }], environmentReadings: [], scenes: [] },
        identities: { [miMember.id]: memberId, [miGroup.id]: groupId },
        lightGroupOwners: new Map([[miMember.id, miGroup.id]]),
      },
    });
    const groupCard = res.home.devices.find((d) => d.id === haGroup.id)!;
    assert.equal(groupCard.sourceBackend, "xiaomiCloud", "clamped-offline HA group must lose to online Mi group");
    assert.equal(groupCard.isOnline, true);
  });
});

describe("MBH-07: ambiguous same-named Mi rooms within one account scope", () => {
  const idOf = (did: string, name: string, roomName: string) =>
    makeDeviceSourceIdentity({ dids: [did], model: "yeelink.light.ceiling1", name, roomName, kindTag: "light" });

  it("keeps two Xiaomi homes with 客厅 separate (Mi only) without writing the ambiguous name to RoomIdentityRegistry", () => {
    const mi1 = { ...makeLamp("100001", "miot:100001:2", "fresh", { roomId: "room_h1_living", roomName: "客厅" }), name: "一号家客厅灯" };
    const mi1Bed = { ...makeLamp("100002", "miot:100002:2", "fresh", { roomId: "room_h1_bed", roomName: "卧室" }), name: "一号家卧室灯" };
    const mi2 = { ...makeLamp("200001", "miot:200001:2", "fresh", { roomId: "room_h2_living", roomName: "客厅" }), name: "二号家客厅灯" };

    const res = DeviceDeduplicator.merge({
      xiaomiCloud: {
        home: {
          devices: [mi1, mi1Bed, mi2],
          rooms: [
            { id: "room_h1_living", name: "客厅", deviceCount: 1 },
            { id: "room_h1_bed", name: "卧室", deviceCount: 1 },
            { id: "room_h2_living", name: "客厅", deviceCount: 1 },
          ],
          environmentReadings: [],
          scenes: [],
        },
      },
    });

    assert.equal(res.home.devices.find((d) => d.id === "100001")?.roomId, "room_h1_living");
    assert.equal(res.home.devices.find((d) => d.id === "200001")?.roomId, "room_h2_living");
    assert.equal(res.home.devices.find((d) => d.id === "100002")?.roomId, "room_h1_bed");
    assert.deepEqual(
      res.home.rooms.map((r) => [r.id, r.name, r.deviceCount]),
      [
        ["room_h1_living", "客厅", 1],
        ["room_h2_living", "客厅", 1],
        ["room_h1_bed", "卧室", 1],
      ],
    );
    assert.equal(res.rooms.idsByName["客厅"], undefined, "must not write ambiguous room name into registry");
    assert.equal(res.rooms.idsByName["卧室"], "room_h1_bed", "non-ambiguous room still recorded");

    // Consumers keyed by roomId (list cut, room order, quick actions, assistant panelRoom) stay scoped per home.
    const h1Devices = filterByListCut(res.home.devices, { kind: "room", roomId: "room_h1_living", roomName: "客厅" }, false);
    assert.deepEqual(h1Devices.map((d) => d.id), ["100001"]);
    assert.deepEqual(planQuickAction("lightsOff", h1Devices).targets.map((t) => t.deviceId), ["100001"]);
    const ordered = applyRoomOrder({ roomOrder: ["room_h2_living", "room_h1_living"] }, res.home.rooms);
    assert.deepEqual(ordered.map((r) => r.id), ["room_h2_living", "room_h1_living", "room_h1_bed"]);
    assert.equal(chineseRoomDeviceIds("客厅", res.home.devices, null), null, "ambiguous room refused without panelRoom");
    assert.deepEqual(
      chineseRoomDeviceIds("客厅", res.home.devices, { id: "room_h2_living", name: "客厅" }),
      ["200001"],
    );
  });

  it("assigns paired HA+Mi cards to the Mi roomId whichever backend wins, keeps HA-only cards on HA area id, and avoids empty duplicates", () => {
    const mi1 = { ...makeLamp("100001", "miot:100001:2", "fresh", { roomId: "room_h1_living", roomName: "客厅" }), name: "一号客厅灯" };
    const mi2 = { ...makeLamp("200001", "miot:200001:2", "fresh", { roomId: "room_h2_living", roomName: "客厅" }), name: "二号客厅灯" };
    const haPaired = { ...makeLamp("ha-paired", "light.h1_living", "fresh", { roomId: "ha_living", roomName: " 客厅 " }), name: "一号客厅灯" };
    const haOnly = { ...makeLamp("ha-only", "light.ha_only", "fresh", { roomId: "ha_living", roomName: "客厅" }), name: "纯HA客厅灯" };

    const miSnap: DualSourceInputSnapshot = {
      home: {
        devices: [mi1, mi2],
        rooms: [
          { id: "room_h1_living", name: "客厅", deviceCount: 1 },
          { id: "room_h2_living", name: "客厅", deviceCount: 1 },
        ],
        environmentReadings: [],
        scenes: [],
      },
      identities: {
        "100001": idOf("100001", "一号客厅灯", "客厅"),
        "200001": idOf("200001", "二号客厅灯", "客厅"),
      },
    };

    // Case 1: HA wins paired card + HA-only device present -> 3 distinct rooms, no registry write.
    const haWins = DeviceDeduplicator.merge({
      homeAssistant: {
        home: { devices: [haPaired, haOnly], rooms: [{ id: "ha_living", name: "客厅", deviceCount: 2 }], environmentReadings: [], scenes: [] },
        identities: {
          "ha-paired": idOf("100001", "一号客厅灯", "客厅"),
          "ha-only": makeDeviceSourceIdentity({ model: "hue.light", name: "纯HA客厅灯", roomName: "客厅", kindTag: "light" }),
        },
      },
      xiaomiCloud: miSnap,
    });
    assert.equal(haWins.routes["ha-paired"]?.backend, "homeAssistant");
    assert.equal(haWins.home.devices.find((d) => d.id === "ha-paired")?.roomId, "room_h1_living");
    assert.equal(haWins.home.devices.find((d) => d.id === "ha-paired")?.roomName, "客厅");
    assert.equal(haWins.home.devices.find((d) => d.id === "200001")?.roomId, "room_h2_living");
    assert.equal(haWins.home.devices.find((d) => d.id === "ha-only")?.roomId, "ha_living");
    assert.deepEqual(
      haWins.home.rooms.map((r) => [r.id, r.name, r.deviceCount]).sort(),
      [
        ["ha_living", "客厅", 1],
        ["room_h1_living", "客厅", 1],
        ["room_h2_living", "客厅", 1],
      ],
    );
    assert.equal(haWins.rooms.idsByName["客厅"], undefined);

    // Case 2: Mi wins paired card (pinned to Mi) and no HA-only device -> no empty ha_living room.
    const miWins = DeviceDeduplicator.merge({
      homeAssistant: {
        home: { devices: [haPaired], rooms: [{ id: "ha_living", name: "客厅", deviceCount: 1 }], environmentReadings: [], scenes: [] },
        identities: { "ha-paired": idOf("100001", "一号客厅灯", "客厅") },
      },
      xiaomiCloud: miSnap,
      pinnedBackends: { "ha-paired": "xiaomiCloud" },
    });
    assert.equal(miWins.routes["ha-paired"]?.backend, "xiaomiCloud");
    assert.equal(miWins.home.devices.find((d) => d.id === "ha-paired")?.roomId, "room_h1_living");
    assert.equal(miWins.home.devices.find((d) => d.id === "200001")?.roomId, "room_h2_living");
    assert.deepEqual(
      miWins.home.rooms.map((r) => [r.id, r.name, r.deviceCount]),
      [
        ["room_h1_living", "客厅", 1],
        ["room_h2_living", "客厅", 1],
      ],
    );
  });

  it("ignores a stale persisted RoomIdentityRegistry entry while ambiguous without deleting it", () => {
    const staleRegistry = new RoomIdentityRegistry({ "客厅": "legacy_living" }, { "客厅": "Legacy客厅" });
    const mi1 = makeLamp("100001", "miot:100001:2", "fresh", { roomId: "room_h1_living", roomName: "客厅" });
    const mi2 = makeLamp("200001", "miot:200001:2", "fresh", { roomId: "room_h2_living", roomName: "客厅" });
    const haPaired = makeLamp("ha-paired", "light.h1", "fresh", { roomId: "ha_living", roomName: "客厅" });
    const haOnly = { ...makeLamp("ha-only", "light.ha_only", "fresh", { roomId: "ha_living", roomName: "客厅" }), name: "HA灯" };

    const res = DeviceDeduplicator.merge({
      homeAssistant: {
        home: { devices: [haPaired, haOnly], rooms: [{ id: "ha_living", name: "客厅", deviceCount: 2 }], environmentReadings: [], scenes: [] },
        identities: {
          "ha-paired": idOf("100001", "客厅灯", "客厅"),
          "ha-only": makeDeviceSourceIdentity({ model: "hue.light", name: "HA灯", roomName: "客厅", kindTag: "light" }),
        },
      },
      xiaomiCloud: {
        home: { devices: [mi1, mi2], rooms: [], environmentReadings: [], scenes: [] },
        identities: { "100001": idOf("100001", "客厅灯", "客厅"), "200001": idOf("200001", "客厅灯", "客厅") },
      },
      rooms: staleRegistry,
    });

    assert.equal(res.home.devices.find((d) => d.id === "ha-paired")?.roomId, "room_h1_living");
    assert.equal(res.home.devices.find((d) => d.id === "ha-paired")?.roomName, "客厅");
    assert.equal(res.home.devices.find((d) => d.id === "200001")?.roomId, "room_h2_living");
    assert.equal(res.home.devices.find((d) => d.id === "ha-only")?.roomId, "ha_living");
    assert.equal(res.rooms.idsByName["客厅"], "legacy_living", "stale persisted mapping kept untouched");
    assert.equal(res.rooms.displayNames["客厅"], "Legacy客厅");
  });

  it("keeps single-home HA+Mi unification, two-account separation, and unassigned rooms unchanged", () => {
    // 1) Single home + HA -> unified as today.
    const miSingle = makeLamp("100001", "miot:100001:2", "fresh", { roomId: "room_h1_living", roomName: "客厅" });
    const haPaired = makeLamp("ha-paired", "light.h1", "fresh", { roomId: "ha_living", roomName: "客厅" });
    const haOnly = { ...makeLamp("ha-only", "light.ha_only", "fresh", { roomId: "ha_living", roomName: "客厅" }), name: "HA灯" };
    const miUnassigned1 = { ...makeLamp("100099", "miot:100099:2", "fresh", { roomId: "other", roomName: "全屋" }), name: "未分配1" };
    const miUnassigned2 = { ...makeLamp("100098", "miot:100098:2", "fresh", { roomId: "room_default", roomName: "默认房间" }), name: "未分配2" };

    const singleHome = DeviceDeduplicator.merge({
      homeAssistant: {
        home: { devices: [haPaired, haOnly], rooms: [{ id: "ha_living", name: "客厅", deviceCount: 2 }], environmentReadings: [], scenes: [] },
        identities: {
          "ha-paired": idOf("100001", "客厅灯", "客厅"),
          "ha-only": makeDeviceSourceIdentity({ model: "hue.light", name: "HA灯", roomName: "客厅", kindTag: "light" }),
        },
      },
      xiaomiCloud: {
        home: {
          devices: [miSingle, miUnassigned1, miUnassigned2],
          rooms: [{ id: "room_h1_living", name: "客厅", deviceCount: 1 }],
          environmentReadings: [],
          scenes: [],
        },
        identities: { "100001": idOf("100001", "客厅灯", "客厅") },
      },
    });
    assert.equal(singleHome.home.devices.find((d) => d.id === "ha-paired")?.roomId, "ha_living");
    assert.equal(singleHome.home.devices.find((d) => d.id === "ha-only")?.roomId, "ha_living");
    assert.equal(singleHome.rooms.idsByName["客厅"], "ha_living");
    assert.equal(singleHome.home.rooms.filter((r) => r.name === "客厅").length, 1);
    assert.equal(
      singleHome.home.devices.find((d) => d.id === "100099")?.roomId,
      singleHome.home.devices.find((d) => d.id === "100098")?.roomId,
      "unassigned rooms stay unified",
    );

    // 2) Two accounts, one home each with 客厅 -> NOT ambiguous; cross-account room separation unchanged.
    const accA = makeLamp("300001", "miot:300001:2", "fresh", { roomId: "cn:100/room_a1", roomName: "客厅", accountId: "cn:100" });
    const accB = makeLamp("400001", "miot:400001:2", "fresh", { roomId: "sg:200/room_b1", roomName: "客厅", accountId: "sg:200" });
    const twoAccounts = DeviceDeduplicator.merge({
      xiaomiCloud: {
        home: {
          devices: [accA, accB],
          rooms: [
            { id: "cn:100/room_a1", name: "客厅", deviceCount: 1 },
            { id: "sg:200/room_b1", name: "客厅", deviceCount: 1 },
          ],
          environmentReadings: [],
          scenes: [],
        },
      },
    });
    assert.equal(twoAccounts.home.devices.find((d) => d.id === "300001")?.roomId, "cn:100/room_a1");
    assert.equal(twoAccounts.home.devices.find((d) => d.id === "400001")?.roomId, "sg:200/room_b1");
    assert.equal(twoAccounts.rooms.idsByName["客厅"], "cn:100/room_a1", "distinct account scopes do not trigger ambiguity");

    // 3) Multi-account where account A has two homes with 客厅 -> ambiguous within cn:100 scope.
    const accA2 = makeLamp("300002", "miot:300002:2", "fresh", { roomId: "cn:100/room_a2", roomName: "客厅", accountId: "cn:100" });
    const multiAccountAmbiguous = DeviceDeduplicator.merge({
      xiaomiCloud: {
        home: {
          devices: [accA, accA2, accB],
          rooms: [
            { id: "cn:100/room_a1", name: "客厅", deviceCount: 1 },
            { id: "cn:100/room_a2", name: "客厅", deviceCount: 1 },
            { id: "sg:200/room_b1", name: "客厅", deviceCount: 1 },
          ],
          environmentReadings: [],
          scenes: [],
        },
      },
    });
    assert.equal(multiAccountAmbiguous.home.devices.find((d) => d.id === "300001")?.roomId, "cn:100/room_a1");
    assert.equal(multiAccountAmbiguous.home.devices.find((d) => d.id === "300002")?.roomId, "cn:100/room_a2");
    assert.equal(multiAccountAmbiguous.home.devices.find((d) => d.id === "400001")?.roomId, "sg:200/room_b1");
    assert.equal(multiAccountAmbiguous.rooms.idsByName["客厅"], undefined);
  });

  it("produces identical room ids when Mi input room order is reversed and across all-homes -> one-home -> all-homes switches", () => {
    const mi1 = { ...makeLamp("100001", "miot:100001:2", "fresh", { roomId: "room_h1_living", roomName: "客厅" }), name: "一号客厅灯" };
    const mi2 = { ...makeLamp("200001", "miot:200001:2", "fresh", { roomId: "room_h2_living", roomName: "客厅" }), name: "二号客厅灯" };
    const haPaired = { ...makeLamp("ha-paired", "light.h1_living", "fresh", { roomId: "ha_living", roomName: "客厅" }), name: "一号客厅灯" };
    const haOnly = { ...makeLamp("ha-only", "light.ha_only", "fresh", { roomId: "ha_living", roomName: "客厅" }), name: "HA灯" };
    const haSnap: DualSourceInputSnapshot = {
      home: { devices: [haPaired, haOnly], rooms: [{ id: "ha_living", name: "客厅", deviceCount: 2 }], environmentReadings: [], scenes: [] },
      identities: {
        "ha-paired": idOf("100001", "一号客厅灯", "客厅"),
        "ha-only": makeDeviceSourceIdentity({ model: "hue.light", name: "HA灯", roomName: "客厅", kindTag: "light" }),
      },
    };
    const miIds = {
      "100001": idOf("100001", "一号客厅灯", "客厅"),
      "200001": idOf("200001", "二号客厅灯", "客厅"),
    };

    const forward = DeviceDeduplicator.merge({
      homeAssistant: haSnap,
      xiaomiCloud: {
        home: {
          devices: [mi1, mi2],
          rooms: [
            { id: "room_h1_living", name: "客厅", deviceCount: 1 },
            { id: "room_h2_living", name: "客厅", deviceCount: 1 },
          ],
          environmentReadings: [],
          scenes: [],
        },
        identities: miIds,
      },
    });
    const reversed = DeviceDeduplicator.merge({
      homeAssistant: haSnap,
      xiaomiCloud: {
        home: {
          devices: [mi2, mi1],
          rooms: [
            { id: "room_h2_living", name: "客厅", deviceCount: 1 },
            { id: "room_h1_living", name: "客厅", deviceCount: 1 },
          ],
          environmentReadings: [],
          scenes: [],
        },
        identities: miIds,
      },
    });
    const roomMap = (r: typeof forward) => Object.fromEntries(r.home.devices.map((d) => [d.id, d.roomId]));
    assert.deepEqual(roomMap(forward), {
      "ha-paired": "room_h1_living",
      "ha-only": "ha_living",
      "200001": "room_h2_living",
    });
    assert.deepEqual(roomMap(forward), roomMap(reversed), "reversed input rooms must yield identical device roomIds");
    assert.deepEqual(
      forward.home.rooms.map((r) => r.id).sort(),
      reversed.home.rooms.map((r) => r.id).sort(),
    );

    // Switch: all homes -> home 1 only (home 2 as out-of-scope witness) -> back to all homes.
    const oneHome = DeviceDeduplicator.merge({
      homeAssistant: haSnap,
      xiaomiCloud: {
        home: {
          devices: [mi1],
          rooms: [{ id: "room_h1_living", name: "客厅", deviceCount: 1 }],
          environmentReadings: [],
          scenes: [],
        },
        identities: { "100001": idOf("100001", "一号客厅灯", "客厅") },
        outOfScopeIdentities: [idOf("200001", "二号客厅灯", "客厅")],
      },
      rooms: forward.rooms,
    });
    assert.equal(oneHome.home.devices.find((d) => d.id === "ha-paired")?.roomId, "ha_living");
    assert.equal(oneHome.home.devices.find((d) => d.id === "ha-only")?.roomId, "ha_living");
    assert.equal(oneHome.rooms.idsByName["客厅"], "ha_living");

    const backToAll = DeviceDeduplicator.merge({
      homeAssistant: haSnap,
      xiaomiCloud: {
        home: {
          devices: [mi1, mi2],
          rooms: [
            { id: "room_h1_living", name: "客厅", deviceCount: 1 },
            { id: "room_h2_living", name: "客厅", deviceCount: 1 },
          ],
          environmentReadings: [],
          scenes: [],
        },
        identities: miIds,
      },
      rooms: oneHome.rooms,
    });
    assert.deepEqual(roomMap(backToAll), {
      "ha-paired": "room_h1_living",
      "ha-only": "ha_living",
      "200001": "room_h2_living",
    });
    assert.equal(backToAll.rooms.idsByName["客厅"], "ha_living", "registry entry kept while ignored during ambiguity");
  });

  it("keeps the HA room of a paired card whose Mi room is not ambiguous, so no duplicate room appears", () => {
    const room = (id: string, name: string) => ({ id, name, deviceCount: 1 });
    const lamp = (id: string, entityId: string, roomId: string, roomName: string) => ({
      ...makeLamp(id, entityId, "fresh", { roomId, roomName, highScore: entityId.startsWith("light.") }), name: `灯${id}`,
    });
    const haStudy = lamp("ha-study", "light.study", "ha_study", "书房");
    const haPaired = lamp("ha-paired", "light.paired", "ha_living", "客厅");
    const mi1 = lamp("100001", "miot:100001:2", "room_h1_living", "客厅");
    const mi2 = lamp("200001", "miot:200001:2", "room_h2_living", "客厅");
    const miStudy = lamp("100002", "miot:100002:2", "room_h1_study", "书房");
    const res = DeviceDeduplicator.merge({
      homeAssistant: {
        home: { devices: [haStudy, haPaired], rooms: [room("ha_study", "书房"), room("ha_living", "客厅")], environmentReadings: [], scenes: [] },
        identities: { "ha-study": idOf("900001", haStudy.name, "书房"), "ha-paired": idOf("100002", haPaired.name, "客厅") },
      },
      xiaomiCloud: {
        home: {
          devices: [mi1, mi2, miStudy],
          rooms: [room("room_h1_living", "客厅"), room("room_h2_living", "客厅"), room("room_h1_study", "书房")],
          environmentReadings: [],
          scenes: [],
        },
        identities: Object.fromEntries([mi1, mi2, miStudy].map((d) => [d.id, idOf(d.id, d.name, d.roomName)])),
      },
    });
    assert.equal(res.home.devices.find((d) => d.id === "ha-paired")?.sourceBackend, "homeAssistant");
    assert.equal(res.home.devices.find((d) => d.id === "ha-paired")?.roomId, "ha_living");
    assert.deepEqual(res.home.rooms.filter((r) => r.name === "书房").map((r) => [r.id, r.deviceCount]), [["ha_study", 1]]);
  });

  it("moves an HA winner in a differently named room into its ambiguous Mi room", () => {
    const room = (id: string, name: string) => ({ id, name, deviceCount: 1 });
    const lamp = (id: string, entityId: string, roomId: string, roomName: string) => ({
      ...makeLamp(id, entityId, "fresh", { roomId, roomName, highScore: entityId.startsWith("light.") }), name: `灯${id}`,
    });
    const ha1 = { ...lamp("ha-1", "light.one", "ha_living", "Living Room"), name: "灯100001" };
    const ha2 = { ...lamp("ha-2", "light.two", "ha_living", "Living Room"), name: "灯200001" };
    const mi1 = lamp("100001", "miot:100001:2", "room_h1_living", "客厅");
    const mi2 = lamp("200001", "miot:200001:2", "room_h2_living", "客厅");
    const res = DeviceDeduplicator.merge({
      homeAssistant: {
        home: { devices: [ha1, ha2], rooms: [room("ha_living", "Living Room")], environmentReadings: [], scenes: [] },
        identities: { "ha-1": idOf("100001", ha1.name, "Living Room"), "ha-2": idOf("200001", ha2.name, "Living Room") },
      },
      xiaomiCloud: {
        home: {
          devices: [mi1, mi2],
          rooms: [room("room_h1_living", "客厅"), room("room_h2_living", "客厅")],
          environmentReadings: [],
          scenes: [],
        },
        identities: Object.fromEntries([mi1, mi2].map((d) => [d.id, idOf(d.id, d.name, d.roomName)])),
      },
    });
    assert.equal(res.home.devices.find((d) => d.id === "ha-1")?.sourceBackend, "homeAssistant");
    assert.equal(res.home.devices.find((d) => d.id === "ha-1")?.roomId, "room_h1_living");
    assert.equal(res.home.devices.find((d) => d.id === "ha-2")?.roomId, "room_h2_living");
  });
});
