import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  DeviceDeduplicator,
  makeDeviceSourceIdentity,
  type DualSourceInputSnapshot,
} from "../src/core/dualSourceProvider.js";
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
