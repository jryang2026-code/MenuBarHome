import assert from "node:assert/strict";
import { it } from "node:test";
import { answerStateQuery, parseStateQuery } from "../src/core/assistant/stateQuery.js";
import {
  DeviceDeduplicator,
  DualSourceCoordinator,
  type DeviceMergeResult,
  type DualSourceInputSnapshot,
} from "../src/core/dualSourceProvider.js";
import { computeHomeSummary } from "../src/core/homeSummary.js";
import { MiCloudError } from "../src/core/miCloudClient.js";
import { allOffTargets, isActiveDevice, type HomeScene, type SmartDevice } from "../src/core/models.js";
import { SafetyMonitor } from "../src/core/safetyAndHealth.js";

function lightDevice(
  id: string,
  entityId: string,
  options: { name?: string; isOn?: boolean; accountId?: string } = {},
): SmartDevice {
  return {
    id,
    name: options.name ?? "Lamp",
    roomId: options.accountId ? `${options.accountId}/room` : "room",
    roomName: "Room",
    model: "lamp",
    isOnline: true,
    ...(options.accountId ? { accountId: options.accountId } : {}),
    kind: {
      kind: "light",
      entityId,
      isOn: options.isOn ?? false,
      brightnessPercent: 70,
      colorTempKelvin: 4000,
      minKelvin: 2700,
      maxKelvin: 6500,
      currentEffect: null,
      availableEffects: [],
    },
  };
}

function snapshot(id: string, entityId: string): DualSourceInputSnapshot {
  return {
    home: {
      rooms: [], environmentReadings: [], scenes: [],
      devices: [lightDevice(id, entityId)],
    },
    identities: {
      [id]: {
        dids: ["12345678"], macAddresses: [], uniqueIds: [], model: "lamp",
        name: "Lamp", roomName: "Room", kindTag: "light",
      },
    },
  };
}

const ha = snapshot("ha-lamp", "light.lamp");
const mi = snapshot("mi-lamp", "miot:12345678:2");
const offline = async () => { throw new Error("Network unavailable"); };

it("keeps the pinned source through a roam and expires at 15 seconds of awake time", async () => {
  let awake = 1_000;
  const coordinator = new DualSourceCoordinator(null, { awakeTimeMs: () => awake });
  const refresh = (fetchHA: () => Promise<DualSourceInputSnapshot | null>) =>
    coordinator.refreshParallel({ fetchHA, fetchMi: async () => mi });

  const initial = await refresh(async () => ha);
  const id = initial.merged.home.devices[0]!.id;
  coordinator.pinStorage.pin(id, "homeAssistant");
  const dropped = await refresh(offline);
  assert.equal(dropped.sourceStatuses.homeAssistant.kind, "disconnected");
  assert.equal(dropped.merged.routes[id]?.backend, "homeAssistant");
  awake += 14_999;
  assert.equal((await refresh(offline)).merged.routes[id]?.backend, "homeAssistant");
  awake += 1;
  assert.equal((await refresh(offline)).merged.routes[id]?.backend, "xiaomiCloud");
  assert.equal((await refresh(async () => ha)).merged.routes[id]?.backend, "homeAssistant");
});

it("honors a manual disable or expired credentials immediately", async () => {
  let awake = 1_000;
  const coordinator = new DualSourceCoordinator(null, { awakeTimeMs: () => awake });
  const connect = () => coordinator.refreshParallel({ fetchHA: async () => ha, fetchMi: async () => mi });
  const id = (await connect()).merged.home.devices[0]!.id;
  coordinator.pinStorage.pin(id, "xiaomiCloud");
  const dropped = await coordinator.refreshParallel({ fetchHA: async () => ha, fetchMi: offline });
  assert.equal(dropped.merged.routes[id]?.backend, "xiaomiCloud");

  awake += 1;
  const expired = await coordinator.refreshParallel({
    fetchHA: async () => ha,
    fetchMi: async () => { throw new MiCloudError("sessionExpired", "Session expired"); },
  });
  assert.equal(expired.merged.routes[id]?.backend, "homeAssistant");

  await connect();
  assert.equal(coordinator.removeHomeAssistant()?.activeBackends.has("homeAssistant"), false);
  const disabled = await coordinator.refreshParallel({ fetchHA: async () => ha, fetchMi: async () => null });
  assert.equal(disabled.merged.routes[id]?.backend, "homeAssistant");
});

it("retains Mi-only devices as offline/stale past 15s grace, falls back paired cards to HA, excludes stale devices from active views, and recovers online (#627)", async () => {
  let awake = 1_000;
  const sceneA: HomeScene = {
    id: "cn:100/mi-scene:h1:s1",
    entityId: "cn:100/mi-scene:h1:s1",
    name: "晚安",
    accountId: "cn:100",
    sourceBackend: "xiaomiCloud",
    miScene: { id: "s1", name: "晚安", homeId: "h1", ownerUid: "100" },
  };
  const miWithOnly: DualSourceInputSnapshot = {
    home: {
      rooms: [{ id: "cn:100/room", name: "Room", deviceCount: 2 }],
      environmentReadings: [],
      scenes: [sceneA],
      devices: [
        lightDevice("mi-lamp", "miot:12345678:2", { name: "Lamp", isOn: true, accountId: "cn:100" }),
        lightDevice("mi-only", "miot:87654321:2", { name: "床头灯", isOn: true, accountId: "cn:100" }),
      ],
    },
    identities: {
      "mi-lamp": { dids: ["12345678"], macAddresses: [], uniqueIds: [], model: "lamp", name: "Lamp", roomName: "Room", kindTag: "light" },
      "mi-only": { dids: ["87654321"], macAddresses: [], uniqueIds: [], model: "lamp-only", name: "床头灯", roomName: "Room", kindTag: "light" },
    },
    accountStatuses: { "cn:100": { kind: "connected" } },
  };

  const coordinator = new DualSourceCoordinator(null, { awakeTimeMs: () => awake });
  const initial = await coordinator.refreshParallel({ fetchHA: async () => ha, fetchMi: async () => miWithOnly });
  const pairedId = initial.merged.haCanonicalIds["ha-lamp"]!;
  const miOnlyId = initial.merged.miCanonicalIds["mi-only"]!;
  coordinator.pinStorage.pin(pairedId, "xiaomiCloud");

  const monitor = new SafetyMonitor(undefined, "grace-test-scope");
  monitor.evaluate({
    devices: initial.merged.home.devices,
    favorites: new Set([miOnlyId]),
    sensorPolicy: { enabled: { smoke: true, gas: true, leak: true, contact: true }, onlyWhenAway: false, includesAway: false },
    nowMs: 1_000,
  });

  // Start outage: within 15s grace, Mi stays active and pinned route holds.
  const withinGrace = await coordinator.refreshParallel({ fetchHA: async () => ha, fetchMi: offline });
  assert.equal(withinGrace.merged.routes[pairedId]?.backend, "xiaomiCloud");
  assert.equal(withinGrace.merged.home.devices.find((d) => d.id === miOnlyId)?.isOnline, true);
  assert.equal(withinGrace.merged.activeBackends.has("xiaomiCloud"), true);

  // At 15s, grace expires: paired card falls back to HA, Mi-only card stays retained but offline & stale.
  awake += 15_000;
  const expired = await coordinator.refreshParallel({ fetchHA: async () => ha, fetchMi: offline });
  assert.equal(expired.merged.routes[pairedId]?.backend, "homeAssistant");
  assert.equal(expired.merged.routes[pairedId]?.fallbackActive, true);
  assert.equal(expired.merged.activeBackends.has("homeAssistant"), true);
  assert.equal(expired.merged.activeBackends.has("xiaomiCloud"), false);

  const retainedMi = expired.merged.home.devices.find((d) => d.id === miOnlyId);
  assert.ok(retainedMi, "Mi-only device must stay in merged devices after grace expiry");
  assert.equal(retainedMi.isOnline, false);
  assert.equal(retainedMi.telemetryStale, true);

  // A subsequent non-auth failure must NOT restart a fresh 15s grace window.
  awake += 5_000;
  const stillExpired = await coordinator.refreshParallel({ fetchHA: async () => ha, fetchMi: offline });
  assert.equal(stillExpired.merged.activeBackends.has("xiaomiCloud"), false);
  assert.equal(stillExpired.merged.home.devices.find((d) => d.id === miOnlyId)?.isOnline, false);
  assert.equal(stillExpired.merged.home.devices.find((d) => d.id === miOnlyId)?.telemetryStale, true);

  // Retained stale Mi-only device is excluded from allOff, active count, status queries, home summary, and reminders.
  assert.deepEqual(allOffTargets([retainedMi], {}), []);
  assert.equal(isActiveDevice(retainedMi), false);
  assert.match(answerStateQuery(parseStateQuery("床头灯开着吗")!, [retainedMi])?.reply ?? "", /离线/);
  assert.match(answerStateQuery(parseStateQuery("现在有几盏灯开着")!, [retainedMi])?.reply ?? "", /0/);
  assert.equal(computeHomeSummary({ devices: [retainedMi], alerts: [] }).capsules.some((c) => c.kind === "lightsOn"), false);
  const alerts = monitor.evaluate({
    devices: [retainedMi],
    favorites: new Set([miOnlyId]),
    sensorPolicy: { enabled: { smoke: true, gas: true, leak: true, contact: true }, onlyWhenAway: false, includesAway: false },
    nowMs: 20_000,
  });
  assert.deepEqual(alerts, []);

  // Direct coordinator Mi scene execution is rejected while Mi grace is expired.
  let sceneExecuted = false;
  await assert.rejects(
    () => coordinator.execute(
      { kind: "activateScene", entityId: sceneA.entityId },
      { executeHA: async () => {}, executeMi: async () => { sceneExecuted = true; } },
    ),
    /unavailable/,
  );
  assert.equal(sceneExecuted, false);

  // Recovery brings Mi-only device back online/fresh and restores pinned route + scene execution.
  awake += 1_000;
  const recovered = await coordinator.refreshParallel({ fetchHA: async () => ha, fetchMi: async () => miWithOnly });
  assert.equal(recovered.merged.activeBackends.has("xiaomiCloud"), true);
  assert.equal(recovered.merged.routes[pairedId]?.backend, "xiaomiCloud");
  const onlineMi = recovered.merged.home.devices.find((d) => d.id === miOnlyId);
  assert.equal(onlineMi?.isOnline, true);
  assert.notEqual(onlineMi?.telemetryStale, true);
});

it("expires Mi grace via scheduleFallbackRecheck timer without dropping Mi-only devices (#627)", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] });
  let awake = 1_000;
  let recomputed: DeviceMergeResult | null = null;
  const miWithOnly: DualSourceInputSnapshot = {
    home: {
      rooms: [], environmentReadings: [], scenes: [],
      devices: [
        lightDevice("mi-lamp", "miot:12345678:2"),
        lightDevice("mi-only", "miot:99887766:2", { name: "走廊灯", isOn: true }),
      ],
    },
    identities: {
      "mi-lamp": { dids: ["12345678"], macAddresses: [], uniqueIds: [], model: "lamp", name: "Lamp", roomName: "Room", kindTag: "light" },
      "mi-only": { dids: ["99887766"], macAddresses: [], uniqueIds: [], model: "lamp2", name: "走廊灯", roomName: "Room", kindTag: "light" },
    },
  };
  const coordinator = new DualSourceCoordinator(null, {
    awakeTimeMs: () => awake,
    onRecompute: (merged) => { recomputed = merged; },
  });
  const init = await coordinator.refreshParallel({ fetchHA: async () => ha, fetchMi: async () => miWithOnly });
  const pairedId = init.merged.haCanonicalIds["ha-lamp"]!;
  const miOnlyId = init.merged.miCanonicalIds["mi-only"]!;
  coordinator.pinStorage.pin(pairedId, "xiaomiCloud");

  await coordinator.refreshParallel({ fetchHA: async () => ha, fetchMi: offline });
  awake += 15_000;
  t.mock.timers.tick(15_000);
  await Promise.resolve();
  await Promise.resolve();

  assert.ok(recomputed, "fallback recheck timer must emit a recomputed merge");
  const result = recomputed as DeviceMergeResult;
  assert.equal(result.routes[pairedId]?.backend, "homeAssistant");
  assert.equal(result.activeBackends.has("xiaomiCloud"), false);
  const retained = result.home.devices.find((d) => d.id === miOnlyId);
  assert.equal(retained?.isOnline, false);
  assert.equal(retained?.telemetryStale, true);
});

it("clears retained Mi snapshot immediately on auth failure, manual disable, home switch, removeXiaomiSource, and reset (#627)", async () => {
  let awake = 1_000;
  const miOnlySnap: DualSourceInputSnapshot = {
    home: { rooms: [], environmentReadings: [], scenes: [], devices: [lightDevice("mi-only", "miot:22223333:2", { name: "台灯", isOn: true })] },
    identities: { "mi-only": { dids: ["22223333"], macAddresses: [], uniqueIds: [], model: "lamp-only", name: "台灯", roomName: "Room", kindTag: "light" } },
  };
  const makeExpiredCoordinator = async () => {
    awake = 1_000;
    const coord = new DualSourceCoordinator(null, { awakeTimeMs: () => awake });
    await coord.refreshParallel({ fetchHA: async () => ha, fetchMi: async () => miOnlySnap });
    await coord.refreshParallel({ fetchHA: async () => ha, fetchMi: offline });
    awake += 15_000;
    const exp = await coord.refreshParallel({ fetchHA: async () => ha, fetchMi: offline });
    assert.equal(exp.merged.home.devices.some((d) => d.id === "mi-only"), true);
    return coord;
  };

  // 1. Auth failure clears immediately even from miGraceExpired
  const authCoord = await makeExpiredCoordinator();
  const afterAuth = await authCoord.refreshParallel({
    fetchHA: async () => ha,
    fetchMi: async () => { throw new MiCloudError("sessionExpired", "Session expired"); },
  });
  assert.equal(afterAuth.merged.home.devices.some((d) => d.id === "mi-only"), false);
  assert.equal(authCoord.getLastMiSnapshot(), null);

  // 2. Manual disable (fetchMi() === null) clears immediately
  const disableCoord = await makeExpiredCoordinator();
  const afterDisable = await disableCoord.refreshParallel({ fetchHA: async () => ha, fetchMi: async () => null });
  assert.equal(afterDisable.merged.home.devices.some((d) => d.id === "mi-only"), false);
  assert.equal(disableCoord.getLastMiSnapshot(), null);

  // 3. Home switch clears immediately and does not resurrect old home on failure
  const switchCoord = await makeExpiredCoordinator();
  switchCoord.invalidateXiaomiForHomeSwitch();
  assert.equal(switchCoord.getLastMiSnapshot(), null);
  const afterSwitchFail = await switchCoord.refreshParallel({ fetchHA: async () => ha, fetchMi: offline });
  assert.equal(afterSwitchFail.merged.home.devices.some((d) => d.id === "mi-only"), false);

  // 4. removeXiaomiSource clears immediately
  const removeCoord = await makeExpiredCoordinator();
  removeCoord.removeXiaomiSource();
  assert.equal(removeCoord.getLastMiSnapshot(), null);
  assert.equal(removeCoord.getLastMerged()?.home.devices.some((d) => d.id === "mi-only"), false);

  // 5. reset clears immediately
  const resetCoord = await makeExpiredCoordinator();
  resetCoord.reset();
  assert.equal(resetCoord.getLastMiSnapshot(), null);
});

it("prunes disabled or removed accounts during miGraceExpired with zero leftover devices or scenes (#627)", async () => {
  let awake = 1_000;
  const accA = "cn:10010001";
  const accB = "sg:20020002";
  const sceneA: HomeScene = {
    id: `${accA}/mi-scene:h1:sa`, entityId: `${accA}/mi-scene:h1:sa`, name: "账号A场景",
    accountId: accA, sourceBackend: "xiaomiCloud", miScene: { id: "sa", name: "账号A场景", homeId: "h1", ownerUid: "10010001" },
  };
  const sceneB: HomeScene = {
    id: `${accB}/mi-scene:h2:sb`, entityId: `${accB}/mi-scene:h2:sb`, name: "账号B场景",
    accountId: accB, sourceBackend: "xiaomiCloud", miScene: { id: "sb", name: "账号B场景", homeId: "h2", ownerUid: "20020002" },
  };
  const multiMi: DualSourceInputSnapshot = {
    home: {
      rooms: [{ id: `${accA}/r1`, name: "书房", deviceCount: 1 }, { id: `${accB}/r2`, name: "卧室", deviceCount: 1 }],
      environmentReadings: [],
      scenes: [sceneA, sceneB],
      devices: [
        lightDevice(`${accA}/111111`, "miot:111111:2", { name: "A灯", isOn: true, accountId: accA }),
        lightDevice(`${accB}/222222`, "miot:222222:2", { name: "B灯", isOn: true, accountId: accB }),
      ],
    },
    identities: {
      [`${accA}/111111`]: { dids: ["111111"], macAddresses: [], uniqueIds: [], model: "lamp-a", name: "A灯", roomName: "书房", kindTag: "light" },
      [`${accB}/222222`]: { dids: ["222222"], macAddresses: [], uniqueIds: [], model: "lamp-b", name: "B灯", roomName: "卧室", kindTag: "light" },
    },
    accountStatuses: { [accA]: { kind: "connected" }, [accB]: { kind: "connected" } },
  };

  // Path 1: removeXiaomiAccount during miGraceExpired keeps B offline/stale and status disconnected, strips A completely.
  const coord1 = new DualSourceCoordinator(null, { awakeTimeMs: () => awake });
  await coord1.refreshParallel({ fetchHA: async () => ha, fetchMi: async () => multiMi });
  await coord1.refreshParallel({ fetchHA: async () => ha, fetchMi: offline });
  awake += 15_000;
  await coord1.refreshParallel({ fetchHA: async () => ha, fetchMi: offline });

  const afterRemoveA = coord1.removeXiaomiAccount(accA, undefined, { remainingEnabledCount: 1, reason: "disabled" });
  assert.ok(afterRemoveA);
  assert.equal(afterRemoveA.home.devices.some((d) => d.id.includes("111111") || d.accountId === accA), false);
  assert.equal(afterRemoveA.home.scenes.some((s) => s.accountId === accA), false);
  const devB = afterRemoveA.home.devices.find((d) => d.id.includes("222222"));
  assert.equal(devB?.isOnline, false);
  assert.equal(devB?.telemetryStale, true);
  assert.equal(coord1.getSourceStatuses().xiaomiCloud.kind, "disconnected", "must not flip back to connected from stale accountStatuses");

  // Disabling the last remaining account clears lastMi and miGraceExpired completely.
  const afterRemoveB = coord1.removeXiaomiAccount(accB, undefined, { remainingEnabledCount: 0, reason: "disabled" });
  assert.ok(afterRemoveB);
  assert.equal(afterRemoveB.home.devices.some((d) => d.id.includes("222222")), false);
  assert.equal(afterRemoveB.home.scenes.length, 0);
  assert.equal(coord1.getLastMiSnapshot(), null);

  // Path 2: enabledMiAccountIds pruning during a failing refreshParallel strips externally disabled A.
  awake = 1_000;
  const coord2 = new DualSourceCoordinator(null, { awakeTimeMs: () => awake });
  await coord2.refreshParallel({ fetchHA: async () => ha, fetchMi: async () => multiMi });
  await coord2.refreshParallel({ fetchHA: async () => ha, fetchMi: offline, enabledMiAccountIds: new Set([accA, accB]) });
  awake += 15_000;
  const pruned = await coord2.refreshParallel({ fetchHA: async () => ha, fetchMi: offline, enabledMiAccountIds: new Set([accB]) });
  assert.equal(pruned.merged.home.devices.some((d) => d.id.includes("111111") || d.accountId === accA), false);
  assert.equal(pruned.merged.home.scenes.some((s) => s.accountId === accA), false);
  assert.equal(pruned.merged.home.devices.find((d) => d.id.includes("222222"))?.isOnline, false);
});

it("rejects refreshParallel when HA is empty and Mi grace is expired instead of reporting sync success (#627)", async () => {
  let awake = 1_000;
  const miOnlySnap: DualSourceInputSnapshot = {
    home: { rooms: [], environmentReadings: [], scenes: [], devices: [lightDevice("mi-only", "miot:44445555:2", { name: "客灯", isOn: true })] },
    identities: { "mi-only": { dids: ["44445555"], macAddresses: [], uniqueIds: [], model: "lamp-only", name: "客灯", roomName: "Room", kindTag: "light" } },
  };
  const coordinator = new DualSourceCoordinator(null, { awakeTimeMs: () => awake });
  await coordinator.refreshParallel({ fetchHA: async () => ha, fetchMi: async () => miOnlySnap });
  await coordinator.refreshParallel({ fetchHA: offline, fetchMi: offline });
  awake += 15_000;
  await assert.rejects(
    () => coordinator.refreshParallel({ fetchHA: offline, fetchMi: offline }),
    /Network unavailable/,
  );
  const last = coordinator.getLastMerged();
  assert.ok(last);
  assert.equal(last.activeBackends.size, 0);
  assert.equal(last.home.devices.some((d) => d.id === "ha-lamp"), false);
  const retained = last.home.devices.find((d) => d.id === "mi-only");
  assert.equal(retained?.isOnline, false);
  assert.equal(retained?.telemetryStale, true);

  // Direct merge helper contract: miConnected: false marks Mi candidates offline/stale and drops xiaomiCloud from activeBackends.
  const direct = DeviceDeduplicator.merge({ homeAssistant: ha, xiaomiCloud: miOnlySnap, miConnected: false });
  assert.equal(direct.activeBackends.has("homeAssistant"), true);
  assert.equal(direct.activeBackends.has("xiaomiCloud"), false);
  assert.equal(direct.home.devices.find((d) => d.id === "mi-only")?.isOnline, false);
  assert.equal(direct.home.devices.find((d) => d.id === "mi-only")?.telemetryStale, true);
});

it("keeps a retained Mi light group offline when its member falls back to a live HA light (#627)", () => {
  const withGroup: DualSourceInputSnapshot = {
    home: {
      rooms: [{ id: "cn:100/room", name: "Room", deviceCount: 2 }],
      environmentReadings: [],
      scenes: [],
      devices: [
        lightDevice("mi-lamp", "miot:12345678:2", { name: "Lamp", isOn: true, accountId: "cn:100" }),
        lightDevice("group.1", "miot:group.1:2", { name: "灯组", isOn: true, accountId: "cn:100" }),
      ],
    },
    identities: {
      "mi-lamp": { dids: ["12345678"], macAddresses: [], uniqueIds: [], model: "lamp", name: "Lamp", roomName: "Room", kindTag: "light" },
    },
    lightGroupOwners: new Map([["mi-lamp", "group.1"]]),
    accountStatuses: { "cn:100": { kind: "connected" } },
  };
  const groupIn = (miConnected: boolean) =>
    DeviceDeduplicator.merge({ homeAssistant: ha, xiaomiCloud: withGroup, miConnected }).home.devices.find((d) => d.name === "灯组")!;
  assert.equal(groupIn(true).isOnline, true);
  assert.equal(groupIn(false).isOnline, false);
  assert.equal(groupIn(false).telemetryStale, true);
});
