import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { closeTestWindow, element, installCssEscape, mountTestWindow } from "./uiHarness.js";
import type { DoorbellCoordinatorScheduler } from "../src/core/doorbell.js";
import { getScopedEnergyHistory } from "../src/core/energyHistory.js";
import { setLanguage } from "../src/core/i18n.js";
import {
  makeMiAccount,
  mergeMiAccountSnapshots,
  type AccountChildSnapshot,
} from "../src/core/miAccountsStore.js";
import type { SmartDevice } from "../src/core/models.js";
import {
  SENSOR_ALERT_KINDS,
  SafetyMonitor,
  evaluateSensorAlerts,
  loadSensorAlertPolicy,
} from "../src/core/safetyAndHealth.js";
import {
  resetSharedSensorHistoryStoreForTests,
  sharedSensorHistoryStore,
} from "../src/core/sensorHistory.js";
import {
  getHostActivityCenter,
  ingestHostHASnapshotForDoorbell,
  recordSafetyAlerts,
  tickSafetyAndHealth,
} from "../src/ui/activityStackView.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import {
  SAFETY_GUARD_PREFS_KEY,
  loadSafetyGuardPrefs,
} from "../src/ui/safetySettingsView.js";
import { syncEnergyHostOnRender } from "../src/ui/energySettingsView.js";
import { syncSensorHistoryHost } from "../src/ui/sensorHistoryView.js";

class FakeDoorbellScheduler implements DoorbellCoordinatorScheduler {
  private nextId = 1;
  private readonly tasks = new Map<number, { dueMs: number; fn: () => void }>();
  public nowMs = 1_000_000;

  public setTimeout(handler: () => void, delayMs: number): ReturnType<typeof setTimeout> {
    const id = this.nextId++;
    this.tasks.set(id, { dueMs: this.nowMs + delayMs, fn: handler });
    return id as unknown as ReturnType<typeof setTimeout>;
  }

  public clearTimeout(handle: ReturnType<typeof setTimeout>): void {
    this.tasks.delete(handle as unknown as number);
  }

  public advanceBy(ms: number): void {
    this.nowMs += ms;
    for (const [id, task] of [...this.tasks.entries()]) {
      if (task.dueMs <= this.nowMs) {
        this.tasks.delete(id);
        task.fn();
      }
    }
  }
}

let dom: Window;

async function click(selector: string): Promise<void> {
  element(selector).click();
  await setImmediate();
}

function toggleCheck(selector: string, checked: boolean): void {
  const input = element<HTMLInputElement>(selector);
  input.checked = checked;
  input.dispatchEvent(new window.Event("change", { bubbles: true }));
}

function makePlug(overrides: {
  id?: string;
  name?: string;
  roomName?: string;
  isOnline?: boolean;
  isOn?: boolean;
  powerWatts?: number | null;
  energyKwh?: number | null;
} = {}): SmartDevice {
  const id = overrides.id ?? "plug.heater";
  return {
    id,
    name: overrides.name ?? "取暖器插座",
    roomId: "room_living",
    roomName: overrides.roomName ?? "客厅",
    model: "chuangmi.plug.212a01",
    isOnline: overrides.isOnline ?? true,
    kind: {
      kind: "plug",
      switchEntityId: `switch.${id}`,
      isOn: overrides.isOn ?? true,
      powerWatts: overrides.powerWatts !== undefined ? overrides.powerWatts : 1900,
      energyKwh: overrides.energyKwh !== undefined ? overrides.energyKwh : 5.0,
      childLockEntityId: null,
      isChildLocked: false,
      powerWritable: true,
    },
  };
}

function makeSensor(overrides: {
  id?: string;
  name?: string;
  roomName?: string;
  temperature?: number | null;
  humidity?: number | null;
  battery?: number | null;
} = {}): SmartDevice {
  return {
    id: overrides.id ?? "sensor.th",
    name: overrides.name ?? "主卧温湿度计",
    roomId: "room_bed",
    roomName: overrides.roomName ?? "主卧",
    model: "miaomiaoce.sensor_ht.t2",
    isOnline: true,
    kind: {
      kind: "sensor",
      temperature: overrides.temperature !== undefined ? overrides.temperature : 25.5,
      humidity: overrides.humidity !== undefined ? overrides.humidity : 52,
      battery: overrides.battery !== undefined ? overrides.battery : 88,
    },
  };
}

function makeCamera(id = "ha:cam_front", name = "玄关门铃摄像头"): SmartDevice {
  return {
    id,
    name,
    roomId: "area_entry",
    roomName: "玄关",
    model: "ha.camera.doorbell",
    isOnline: true,
    kind: {
      kind: "camera",
      entityId: "camera.front_door",
      isOn: true,
      nightShot: null,
      availableNightShots: [],
      motionDetectionEntityId: null,
      isMotionDetectionOn: null,
      streamEntityId: "camera.front_door",
      snapshotPath: "/api/camera_proxy/camera.front_door",
      powerWritable: true,
    },
  };
}

function createCloudApp(extraSettings: Record<string, unknown> = {}): MenuMijiaWindowsApp {
  const { connectionMode, ...restSettings } = extraSettings;
  localStorage.setItem(
    STORAGE_KEY,
    JSON.stringify({
      connectionMode: "demo",
      hasCompletedOnboarding: true,
      interfaceLanguage: "zh-Hans",
      selectedHomeId: "home-main",
      ...restSettings,
    }),
  );
  const app = new MenuMijiaWindowsApp(element("#app"));
  app.refreshDevices = async () => {};
  app.refreshHADevices = async () => {};
  app.settings.connectionMode =
    (connectionMode as "xiaomiCloud" | "homeAssistant" | "demo" | undefined) ?? "xiaomiCloud";
  if (app.settings.connectionMode === "xiaomiCloud" && !extraSettings.miSession) {
    app.settings.miSession = {
      userId: "10086",
      serviceToken: "tok",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      cUserId: "c10086",
      passToken: "pass",
      region: "cn",
    };
  }
  app.cloudValuesStale = false;
  return app;
}

beforeEach(() => {
  dom = mountTestWindow({ stubInterval: true });
  installCssEscape();
  resetSharedSensorHistoryStoreForTests();
  setLanguage("zh-Hans");
});

afterEach(async () => {
  resetSharedSensorHistoryStoreForTests();
  await closeTestWindow(dom);
});

describe("Wave 4 · Active Safety Guard, Security Sensor Alerts & HA Doorbell Settings UI", () => {
  it("wires active safety switches & 7-kind security sensor switches to live SafetyMonitor evaluation", async () => {
    const app = createCloudApp();
    const heaterPlug = makePlug({ id: "plug.bath", name: "浴霸插座", powerWatts: 2100, isOn: true });
    const lowBatSensor = makeSensor({ id: "sensor.door", name: "入户门磁", battery: 9 });
    app.devices = [heaterPlug, lowBatSensor];

    recordSafetyAlerts(app, [
      {
        id: "longrun:plug.bath",
        deviceId: "plug.bath",
        title: "浴霸插座 已开启超过 45 分钟",
        body: "当前功率 2100W",
        category: "longRun",
        priority: "high",
      },
    ]);
    assert.equal(getHostActivityCenter(app).recentSafetyAlerts.length, 1);

    app.openSettingsSheet("safety");

    toggleCheck("#settings-safety-plug", false);
    assert.equal(loadSafetyGuardPrefs().longRunningPlug, false);
    assert.equal(getHostActivityCenter(app).recentSafetyAlerts.length, 0);

    const t0 = new Date(2026, 10, 14, 10, 0, 0).getTime();
    tickSafetyAndHealth(app, t0);
    assert.ok(getHostActivityCenter(app).recentSafetyAlerts.some((r) => r.alert.id === "battery:sensor.door"));

    tickSafetyAndHealth(app, t0 + 50 * 60 * 1000);
    assert.equal(
      getHostActivityCenter(app).recentSafetyAlerts.some((r) => r.alert.id === "longrun:plug.bath"),
      false,
    );

    toggleCheck("#settings-safety-master", false);
    assert.equal(element<HTMLInputElement>("#settings-safety-climate").disabled, true);
    assert.equal(element<HTMLInputElement>("#settings-safety-low-battery").disabled, true);

    for (const kind of SENSOR_ALERT_KINDS) {
      assert.ok(document.querySelector(`#settings-sensor-alert-${kind}`));
    }
    toggleCheck("#settings-sensor-alert-contact", true);
    toggleCheck("#settings-sensor-only-away", true);

    const policy = loadSensorAlertPolicy();
    assert.equal(policy.enabled.contact, true);
    assert.equal(policy.onlyWhenAway, true);
  });

  it("names a retained alert-only device by its local alias in the safety alert", () => {
    const app = createCloudApp();
    app.devices = [];
    app.safetyRetainedDevices = [makeSensor({ id: "sensor.door", name: "入户门磁", battery: 9 })];
    app.layout.aliases = { "sensor.door": "玄关门磁" };

    tickSafetyAndHealth(app, new Date(2026, 10, 14, 10, 0, 0).getTime());

    const alert = getHostActivityCenter(app).recentSafetyAlerts.find((r) => r.alert.id === "battery:sensor.door");
    assert.match(alert?.alert.title ?? "", /玄关门磁/);
    assert.doesNotMatch(alert?.alert.title ?? "", /入户门磁/);
  });

  it("persists HA doorbell chime across restarts and governs live rings without auto-opening live video", async () => {
    const app = createCloudApp({ connectionMode: "homeAssistant", haBaseURL: "http://ha.local:8123", haToken: "tok" });
    const cam = makeCamera();
    app.devices = [cam];
    (app as unknown as { timerSnapshot: { identity: string; sourceRevision: number } }).timerSnapshot = {
      identity: "ha:http://ha.local:8123",
      sourceRevision: app.sourceRevision,
    };

    const scheduler = new FakeDoorbellScheduler();
    getHostActivityCenter(app, { doorbellScheduler: scheduler });

    app.openSettingsSheet("safety");
    assert.equal(document.querySelector("#settings-doorbell-auto-popup"), null);
    assert.equal(document.querySelector("#settings-doorbell-seconds"), null);
    toggleCheck("#settings-doorbell-chime", true);
    assert.equal(loadSafetyGuardPrefs().doorbellChime, true);
    assert.ok(localStorage.getItem(SAFETY_GUARD_PREFS_KEY));

    const baseSnap = {
      entities: [{ entity_id: "event.front_doorbell", device_id: "cam_front" }, { entity_id: "camera.front_door", device_id: "cam_front" }],
      states: [{ entity_id: "event.front_doorbell", state: "2026-11-14T10:00:00Z", attributes: { device_class: "doorbell" } }],
    };
    const ringSnap1 = {
      ...baseSnap,
      states: [{ entity_id: "event.front_doorbell", state: "2026-11-14T10:01:00Z", attributes: { device_class: "doorbell" } }],
    };

    await ingestHostHASnapshotForDoorbell(app, baseSnap, { isLocked: false, nowMs: scheduler.nowMs });
    const res1 = await ingestHostHASnapshotForDoorbell(app, ringSnap1, { isLocked: false, nowMs: scheduler.nowMs + 1000 });
    assert.equal(res1.length, 1);
    assert.equal(res1[0]?.cameraDeviceId, null);
    assert.equal(res1[0]?.playsChime, true);
    assert.equal(app.cameraLive.activeLiveCameraId, null);

    const restartedApp = new MenuMijiaWindowsApp(element("#app"));
    restartedApp.devices = [cam];
    await ingestHostHASnapshotForDoorbell(restartedApp, baseSnap, { isLocked: false, nowMs: 2_000_000 });
    const ringSnap2 = {
      ...baseSnap,
      states: [{ entity_id: "event.front_doorbell", state: "2026-11-14T10:05:00Z", attributes: { device_class: "doorbell" } }],
    };
    const res2 = await ingestHostHASnapshotForDoorbell(restartedApp, ringSnap2, { isLocked: false, nowMs: 2_005_000 });
    assert.equal(res2[0]?.cameraDeviceId, null);
    assert.equal(res2[0]?.playsChime, true);
    assert.equal(restartedApp.cameraLive.activeLiveCameraId, null);
  });
});

describe("Wave 4 · Weekly Home Health Report Preview, Clipboard Copy & Search Anchors", () => {
  it("generates & copies tri-lingual Markdown health report, toggles Sunday schedule, and resets preview on scope switch", async () => {
    let copiedText = "";
    const nav = globalThis.navigator as unknown as {
      clipboard?: { writeText: (txt: string) => Promise<void> };
    };
    nav.clipboard = {
      writeText: async (txt: string) => {
        copiedText = txt;
      },
    };

    const app = createCloudApp();
    const standbyPlug = makePlug({ id: "plug.tv", name: "电视柜插座", isOn: false, powerWatts: 4.6, energyKwh: 12.5 });
    const offlinePlug = makePlug({ id: "plug.balcony", name: "阳台洗衣机插座", roomName: "阳台", isOnline: false, isOn: false, powerWatts: 0 });
    const hotSensor = makeSensor({ id: "sensor.living", name: "客厅温湿度计", roomName: "客厅", temperature: 32, humidity: 76, battery: 12 });
    app.devices = [standbyPlug, offlinePlug, hotSensor];

    const sundayMs = new Date(2026, 10, 15, 20, 5, 0).getTime();
    const energy = getScopedEnergyHistory(app.settings);
    energy.record([standbyPlug], new Date(sundayMs - 2 * 86_400_000));
    const higherPlug = makePlug({ id: "plug.tv", name: "电视柜插座", isOn: false, powerWatts: 4.6, energyKwh: 16.3 });
    energy.record([higherPlug], new Date(sundayMs - 86_400_000));

    const sensorStore = sharedSensorHistoryStore();
    sensorStore.record([hotSensor], { now: sundayMs - 3_600_000 });

    const center = getHostActivityCenter(app);
    center.offlineHistory.record(app.devices, sundayMs - 3_600_000);

    app.openSettingsSheet("safety");
    await click("#btn-generate-copy-health-report");
    await setImmediate();

    const previewEl = element("#settings-health-report-markdown");
    assert.match(previewEl.textContent ?? "", /# 家庭健康周报/);
    assert.match(previewEl.textContent ?? "", /电视柜插座/);
    assert.match(previewEl.textContent ?? "", /客厅温湿度计/);
    assert.match(previewEl.textContent ?? "", /阳台洗衣机插座/);
    assert.equal(copiedText, previewEl.textContent);
    assert.equal(center.lastClipboardMarkdown, copiedText);

    app.settings.interfaceLanguage = "en";
    setLanguage("en");
    app.render();
    await click("#btn-generate-copy-health-report");
    await setImmediate();
    assert.match(copiedText, /# Weekly Home Health Report/);

    app.settings.interfaceLanguage = "zh-Hant";
    setLanguage("zh-Hant");
    app.render();
    await click("#btn-generate-copy-health-report");
    await setImmediate();
    assert.match(copiedText, /# 家庭健康週報/);

    app.settings.interfaceLanguage = "zh-Hans";
    setLanguage("zh-Hans");
    app.render();
    toggleCheck("#settings-weekly-report-enabled", false);
    assert.equal(loadSafetyGuardPrefs().enableWeeklyHealthReport, false);
    tickSafetyAndHealth(app, sundayMs);
    assert.equal(center.weeklyReportCard, null);

    toggleCheck("#settings-weekly-report-enabled", true);
    tickSafetyAndHealth(app, sundayMs);
    assert.ok(center.weeklyReportCard);

    await click("#btn-generate-copy-health-report");
    assert.ok(document.querySelector("#settings-health-report-preview"));
    app.settings.selectedHomeId = "home-other";
    app.sourceEpoch.advance("source");
    center.weeklyReportCard = null;
    app.render();
    assert.equal(document.querySelector("#settings-health-report-preview"), null);

    const dualAcc1 = makeMiAccount({
      userId: "10001",
      cUserId: "c1",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok1",
      passToken: "pass1",
      region: "cn",
    });
    const dualAcc2 = makeMiAccount({
      userId: "20002",
      cUserId: "c2",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok2",
      passToken: "pass2",
      region: "sg",
    });
    app.miAccountsOverride = [dualAcc1, dualAcc2];
    app.dualSourceEnabledOverride = true;
    app.settings.haBaseURL = "https://ha.local:8123";
    app.settings.haToken = "ha-tok";
    const dualEnergy = getScopedEnergyHistory({
      connectionMode: app.settings.connectionMode,
      dualSourceEnabled: true,
      activeAccountIds: [dualAcc1.id, dualAcc2.id],
      miSession: app.settings.miSession,
      haBaseURL: app.settings.haBaseURL,
      haToken: app.settings.haToken,
    });
    const nowMs = Date.now();
    dualEnergy.record([makePlug({ id: "plug.tv", name: "电视柜插座", isOn: true, powerWatts: 200, energyKwh: 30 })], new Date(nowMs - 2 * 86_400_000));
    dualEnergy.record([makePlug({ id: "plug.tv", name: "电视柜插座", isOn: true, powerWatts: 200, energyKwh: 36.2 })], new Date(nowMs - 86_400_000));
    await click("#btn-generate-copy-health-report");
    await setImmediate();
    assert.match(copiedText, /本周 6\.2 kWh/);
  });

});

describe("Wave 4 · Issue #133 Partial-Account Staleness Guard & PM2.5 Sensor Facet Thresholds", () => {
  it("marks retained cached devices from disconnected Xiaomi accounts as telemetryStale and excludes them from live SensorHistory, EnergyHistory, and SafetyMonitor", async () => {
    const accFailed = makeMiAccount({
      userId: "10001",
      cUserId: "c1",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok1",
      passToken: "pass1",
      region: "cn",
    });
    const accConnected = makeMiAccount({
      userId: "20002",
      cUserId: "c2",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok2",
      passToken: "pass2",
      region: "sg",
    });

    const staleSensor = makeSensor({
      id: "sensor.stale",
      name: "断连温湿度计",
      temperature: 26.5,
      humidity: 61,
      battery: 8,
    });
    const stalePlug = makePlug({
      id: "plug.stale",
      name: "断连取暖器插座",
      isOn: true,
      powerWatts: 1900,
      energyKwh: 50,
    });
    const liveSensor = makeSensor({
      id: "sensor.live",
      name: "在线温湿度计",
      temperature: 22.0,
      humidity: 48,
      battery: 90,
    });
    const livePlug = makePlug({
      id: "plug.live",
      name: "在线插座",
      isOn: true,
      powerWatts: 120,
      energyKwh: 10,
    });

    const children: Record<string, AccountChildSnapshot> = {
      [accFailed.id]: {
        account: accFailed,
        status: { kind: "disconnected", reason: "HTTP 401" },
        tokenStatus: { kind: "expired", source: "rejected" },
        home: {
          rooms: [{ id: "r1", name: "客厅", deviceCount: 2 }],
          devices: [staleSensor, stalePlug],
          environmentReadings: [],
          scenes: [],
        },
        homes: [],
        rawDevices: [],
        allDevices: [],
        allRooms: [],
        specs: {},
        lightGroupOwners: new Map(),
      },
      [accConnected.id]: {
        account: accConnected,
        status: { kind: "connected" },
        tokenStatus: { kind: "valid" },
        home: {
          rooms: [{ id: "r2", name: "书房", deviceCount: 2 }],
          devices: [liveSensor, livePlug],
          environmentReadings: [],
          scenes: [],
        },
        homes: [],
        rawDevices: [],
        allDevices: [],
        allRooms: [],
        specs: {},
        lightGroupOwners: new Map(),
      },
    };

    const merged = mergeMiAccountSnapshots([accFailed, accConnected], children);
    assert.equal(merged.home.devices.length, 4);
    assert.ok(merged.staleDeviceIds.has("sensor.stale"));
    assert.ok(merged.staleDeviceIds.has("plug.stale"));
    assert.equal(merged.staleDeviceIds.has("sensor.live"), false);

    const retainedSensor = merged.home.devices.find((d) => d.id === "sensor.stale")!;
    const retainedPlug = merged.home.devices.find((d) => d.id === "plug.stale")!;
    const activeSensor = merged.home.devices.find((d) => d.id === "sensor.live")!;
    const activePlug = merged.home.devices.find((d) => d.id === "plug.live")!;

    assert.equal(retainedSensor.telemetryStale, true);
    assert.equal(retainedPlug.telemetryStale, true);
    assert.equal(activeSensor.telemetryStale, undefined);
    assert.equal(activePlug.telemetryStale, undefined);

    const app = createCloudApp();
    app.devices = [...merged.home.devices];
    (app as unknown as { timerSnapshot: { identity: string; sourceRevision: number } }).timerSnapshot = {
      identity: "mi:test",
      sourceRevision: app.sourceRevision,
    };

    syncSensorHistoryHost(app);
    const sensorStore = sharedSensorHistoryStore();
    assert.equal(
      sensorStore.points(retainedSensor.id, "24h").filter((pt) => pt.isObserved).length,
      0,
    );
    assert.ok(
      sensorStore.points(activeSensor.id, "24h").filter((pt) => pt.isObserved).length > 0,
    );

    syncEnergyHostOnRender(app);
    await new Promise((r) => setTimeout(r, 5));
    app.devices = merged.home.devices.map((d) =>
      d.id === retainedPlug.id && d.kind.kind === "plug"
        ? { ...d, kind: { ...d.kind, energyKwh: 55 } }
        : d.id === activePlug.id && d.kind.kind === "plug"
          ? { ...d, kind: { ...d.kind, energyKwh: 12.5 } }
          : d,
    );
    syncEnergyHostOnRender(app);
    const energy = getScopedEnergyHistory(app.settings);
    assert.equal(energy.todayKwh(retainedPlug.id), null);
    assert.equal(energy.todayKwh(activePlug.id), 2.5);

    const t0 = new Date("2026-11-15T10:00:00Z");
    const policy = loadSensorAlertPolicy();
    policy.enabled.smoke = true;
    const monitor = new SafetyMonitor();
    monitor.evaluate({
      devices: merged.home.devices,
      favorites: new Set(),
      sensorPolicy: policy,
      nowMs: t0.getTime(),
    });
    const alertsAfter2h = monitor.evaluate({
      devices: merged.home.devices,
      favorites: new Set(),
      sensorPolicy: policy,
      nowMs: t0.getTime() + 2 * 3600_000,
    });
    assert.equal(
      alertsAfter2h.some((a) => a.deviceId === retainedPlug.id || a.deviceId === retainedSensor.id),
      false,
    );

    const staleSmokeSensor: SmartDevice = {
      ...retainedSensor,
      kind: {
        kind: "sensor",
        temperature: 26,
        humidity: 50,
        battery: 80,
        alertKind: "smoke",
        statusText: "烟雾报警",
      },
    };
    const sensorEval = evaluateSensorAlerts([staleSmokeSensor], {}, t0.getTime(), policy);
    assert.equal(sensorEval.alerts.length, 0);
  });

  it("records live sensor and energy telemetry for HA-winning dual-source cards whose canonical ID matches a stale Xiaomi DID", async () => {
    const app = createCloudApp();
    app.settings.connectionMode = "xiaomiCloud";
    app.settings.haBaseURL = "http://192.168.1.10:8123";
    app.settings.haToken = "token-ha-dual";
    app.dualSourceEnabledOverride = true;
    app.sourceEpoch.advance("source");
    (app as unknown as { timerSnapshot: { identity: string; sourceRevision: number } }).timerSnapshot = {
      identity: "dual:test",
      sourceRevision: app.sourceRevision,
    };

    const accA = makeMiAccount({
      userId: "10001",
      cUserId: "c1",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok1",
      passToken: "pass1",
      region: "cn",
    });
    const accB = makeMiAccount({
      userId: "20002",
      cUserId: "c2",
      ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
      serviceToken: "tok2",
      passToken: "pass2",
      region: "de",
    });
    const staleXiaomiCanonicalId = "mi:20002/did-paired-sensor";
    const staleXiaomiPlugCanonicalId = "mi:20002/did-paired-plug";

    const haBackedSensor: SmartDevice = {
      ...makeSensor({
        id: staleXiaomiCanonicalId,
        name: "Living Room Sensor (HA)",
        temperature: 24.5,
        humidity: 52,
        battery: 95,
      }),
      sourceBackend: "homeAssistant",
    };
    const haBackedPlug: SmartDevice = {
      ...makePlug({
        id: staleXiaomiPlugCanonicalId,
        name: "Living Room Plug (HA)",
        isOn: true,
        powerWatts: 110,
        energyKwh: 4.2,
      }),
      sourceBackend: "homeAssistant",
    };

    app.multiAccountState = {
      accounts: [accA, accB],
      children: {},
      merged: {
        home: {
          devices: [haBackedSensor, haBackedPlug],
          rooms: [],
          environmentReadings: [],
          scenes: [],
        },
        homes: [],
        accountStatuses: {
          [accA.id]: { kind: "connected" },
          [accB.id]: { kind: "disconnected", reason: "token expired" },
        },
        accountTokenStatuses: {},
        deviceOwners: {},
        aggregateStatus: { kind: "connected" },
        rawDevicesByAccount: {},
        allDevicesByAccount: {},
        allRoomsByAccount: {},
        specsByModel: {},
        lightGroupOwners: new Map(),
        resetSelectedHome: false,
        staleDeviceIds: new Set([staleXiaomiCanonicalId, staleXiaomiPlugCanonicalId]),
      },
    };

    app.devices = [haBackedSensor, haBackedPlug];
    syncSensorHistoryHost(app);
    syncEnergyHostOnRender(app);

    const sensorPoints = sharedSensorHistoryStore().points(
      staleXiaomiCanonicalId,
      "24h",
    );
    assert.ok(sensorPoints.some((p) => p.isObserved), "HA-winning sensor must record live points despite Xiaomi canonical ID in staleDeviceIds");

    await new Promise((r) => setTimeout(r, 5));
    const nextHaPlug: SmartDevice = {
      ...haBackedPlug,
      kind:
        haBackedPlug.kind.kind === "plug"
          ? { ...haBackedPlug.kind, energyKwh: 5.7 }
          : haBackedPlug.kind,
    };
    app.devices = [haBackedSensor, nextHaPlug];
    syncEnergyHostOnRender(app);

    const energyHistory = getScopedEnergyHistory({
      ...app.settings,
      dualSourceEnabled: true,
      activeAccountIds: [accA.id, accB.id],
    });
    const plugDelta = energyHistory.todayKwh(staleXiaomiPlugCanonicalId) ?? 0;
    assert.ok(Math.abs(plugDelta - 1.5) < 1e-6, `Expected 1.5 kWh recorded for HA-winning plug, got ${plugDelta}`);
  });
});
