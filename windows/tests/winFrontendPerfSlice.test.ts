import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import type { Window } from "happy-dom";
import { closeTestWindow, element, mountTestWindow } from "./uiHarness.js";
import { parseJsonObject, type MiSession } from "../src/core/miCloud/session.js";
import { MiCloudClient } from "../src/core/miCloud/client.js";
import { MiCloudCrypto } from "../src/core/miCloudCrypto.js";
import { HAHomeSnapshot, HomeAssistantClient } from "../src/core/homeAssistant.js";
import { DoorbellDetector } from "../src/core/doorbell.js";
import { lockOptimistic, scheduleDelayedReadBack } from "../src/core/optimisticLock.js";
import {
  MI_TOPOLOGY_SWR_STORAGE_KEY,
  MI_TOPOLOGY_SWR_TTL_MS,
  clearPersistedXiaomiTopologySwr,
  cloudRefreshDue,
  cloudRefreshIntervalMs,
  loadPersistedXiaomiTopologySwr,
  miSessionFingerprint,
  persistXiaomiTopologySwr,
} from "../src/core/pollingPolicy.js";
import { pollingDecayInputs, safetyAlertsRelyOnPolling } from "../src/ui/pollingSchedule.js";
import {
  bindLifecycleRecovery,
  canRefreshDevicesInBackground,
  disposeAppLifecycle,
  startTimerLoop,
  type LifecycleEventTarget,
  type LifecycleScheduler,
  type ResumeRecoveryHost,
} from "../src/ui/appLifecycle.js";
import { getHostActivityCenter } from "../src/ui/activityStackView.js";
import { saveSensorAlertPolicy } from "../src/core/safetyAndHealth.js";
import { flushHostHaStateChanged, handleHostHaStateChangedEvent, resetHostHaLivePush } from "../src/ui/cloudRefresh.js";
import { finishAllMiAccountsSignedOutOnHost } from "../src/ui/connectionsAndDiagView.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import type { SmartDevice } from "../src/core/models.js";

const MI_SESSION: MiSession = {
  userId: "123456789",
  cUserId: "c_uid",
  ssecurity: Buffer.from("0123456789abcdef").toString("base64"),
  serviceToken: "secret_service_token_value",
  passToken: "secret_pass_token_value",
  region: "cn",
};

function makeLight(id: string, name: string, isOn = false): SmartDevice {
  return {
    id,
    name,
    roomId: "living",
    roomName: "客厅",
    model: "yeelink.light.ceiling1",
    isOnline: true,
    kind: {
      kind: "light",
      entityId: id,
      isOn,
      brightnessPercent: 60,
      colorTempKelvin: 4000,
      minKelvin: 2700,
      maxKelvin: 6500,
      currentEffect: null,
      availableEffects: [],
    },
  };
}

class FakeEventTarget implements LifecycleEventTarget {
  private readonly map = new Map<string, Set<(e: Event) => void>>();
  addEventListener(type: string, fn: (e: Event) => void): void {
    let set = this.map.get(type);
    if (!set) {
      set = new Set();
      this.map.set(type, set);
    }
    set.add(fn);
  }
  removeEventListener(type: string, fn: (e: Event) => void): void {
    this.map.get(type)?.delete(fn);
  }
  dispatch(type: string, detail?: unknown): void {
    const evt = { type, detail } as unknown as Event;
    for (const fn of [...(this.map.get(type) ?? [])]) fn(evt);
  }
}

class FakeScheduler implements LifecycleScheduler {
  private nowMs = 10_000;
  private nextId = 1;
  private readonly timeouts = new Map<number, { at: number; fn: () => void }>();
  private readonly intervals = new Map<number, { every: number; next: number; fn: () => void }>();
  now = () => this.nowMs;
  setTimeout = (fn: () => void, ms: number) => {
    const id = this.nextId++;
    this.timeouts.set(id, { at: this.nowMs + Math.max(0, ms), fn });
    return id;
  };
  clearTimeout = (id: unknown) => {
    this.timeouts.delete(id as number);
  };
  setInterval = (fn: () => void, ms: number) => {
    const id = this.nextId++;
    this.intervals.set(id, { every: ms, next: this.nowMs + ms, fn });
    return id;
  };
  clearInterval = (id: unknown) => {
    this.intervals.delete(id as number);
  };
  get activeTimers(): number {
    return this.timeouts.size + this.intervals.size;
  }
  advance(ms: number): void {
    const target = this.nowMs + ms;
    while (true) {
      let earliest = target + 1;
      let kind: "t" | "i" | null = null;
      let chosenId = -1;
      for (const [id, t] of this.timeouts) {
        if (t.at < earliest) {
          earliest = t.at;
          kind = "t";
          chosenId = id;
        }
      }
      for (const [id, it] of this.intervals) {
        if (it.next < earliest) {
          earliest = it.next;
          kind = "i";
          chosenId = id;
        }
      }
      if (!kind || earliest > target) break;
      this.nowMs = earliest;
      if (kind === "t") {
        const t = this.timeouts.get(chosenId);
        this.timeouts.delete(chosenId);
        t?.fn();
      } else {
        const it = this.intervals.get(chosenId);
        if (it) {
          it.next += it.every;
          it.fn();
        }
      }
    }
    this.nowMs = target;
  }
}

describe("Slice 5A: Windows sleep/display events, HA real-time push & MiCloud SWR", () => {
  let dom: Window | null = null;
  let app: MenuMijiaWindowsApp | null = null;

  beforeEach(() => {
    dom = mountTestWindow();
    localStorage.clear();
  });

  afterEach(async () => {
    app?.dispose();
    app = null;
    if (dom) {
      await closeTestWindow(dom);
      dom = null;
    }
  });

  it("A1+A2: pauses all timers during system-sleep/display-power off (0 wakeups), resumes on wake/display-on, and allows idle decay without safety-eligible devices", () => {
    const scheduler = new FakeScheduler();
    const win = new FakeEventTarget();
    const doc = new FakeEventTarget();
    const refreshes: boolean[] = [];
    const host: ResumeRecoveryHost & {
      devices: SmartDevice[];
      lastCloudRefreshAt: number | null;
      cloudValuesStale: boolean;
      root: { isConnected: boolean };
    } = {
      settings: { connectionMode: "xiaomiCloud", miSession: MI_SESSION },
      activeSheet: "none",
      isSyncingCloud: false,
      isPollingQR: false,
      lastCloudRefreshAt: 10_000,
      lastPanelInteractionAtMs: 10_000,
      cloudValuesStale: true,
      haConnectionError: null,
      root: { isConnected: true },
      devices: [makeLight("l1", "客厅灯")],
      isPanelVisible: () => false,
      async refreshDevices(silent = false) {
        refreshes.push(silent);
        host.lastCloudRefreshAt = scheduler.now();
        host.cloudValuesStale = false;
      },
    };

    assert.equal(safetyAlertsRelyOnPolling({ devices: [makeLight("l1", "客厅灯")] }), false);
    assert.equal(cloudRefreshIntervalMs(10_000 + 2 * 60 * 60_000, false, pollingDecayInputs(host)), 300_000);
    assert.equal(
      safetyAlertsRelyOnPolling({
        devices: [makeLight("l1", "客厅灯")],
        layout: { pinnedDeviceIds: ["l1"] },
      }),
      true,
    );
    assert.equal(
      safetyAlertsRelyOnPolling({
        devices: [
          {
            id: "s1",
            name: "厨房烟雾报警器",
            roomId: "kitchen",
            roomName: "厨房",
            model: "lumi.sensor_smoke.v1",
            isOnline: true,
            kind: { kind: "sensor", temperature: null, humidity: null, battery: 90, statusText: "正常" },
          },
        ],
      }),
      true,
    );

    startTimerLoop(host as unknown as MenuMijiaWindowsApp, { scheduler, intervalMs: 1000 });
    bindLifecycleRecovery(host, {
      window: win,
      document: doc,
      scheduler,
      isDocumentVisible: () => false,
      isWindowFocused: () => false,
    });
    assert.equal(scheduler.activeTimers, 1);

    win.dispatch("menumijia:system-sleep");
    assert.equal(scheduler.activeTimers, 0);
    scheduler.advance(10 * 60_000);
    assert.equal(refreshes.length, 0);

    win.dispatch("menumijia:system-wake");
    scheduler.advance(500);
    assert.equal(refreshes.length, 1);

    host.cloudValuesStale = true;
    win.dispatch("menumijia:display-power", { asleep: true });
    assert.equal(scheduler.activeTimers, 0);
    scheduler.advance(10 * 60_000);
    assert.equal(refreshes.length, 1);

    win.dispatch("menumijia:display-power", { asleep: false });
    scheduler.advance(500);
    assert.equal(refreshes.length, 2);
    disposeAppLifecycle(host);
  });

  it("A3: preserves safety polling, tickSafetyAndHealth, away-mode lock sampling, and HA live push during display-off when safetyAlertsRelyOnPolling is true, while system-sleep pauses all of them", async () => {
    const scheduler = new FakeScheduler();
    const win = new FakeEventTarget();
    const doc = new FakeEventTarget();
    let refreshCount = 0;

    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "xiaomiCloud",
        hasCompletedOnboarding: true,
      }),
    );
    app = new MenuMijiaWindowsApp(element("#app"));
    await app.initialCredentialsReady;
    app.settings.miSession = MI_SESSION;
    app.devices = [
      {
        id: "smoke_1",
        name: "厨房烟雾报警器",
        roomId: "kitchen",
        roomName: "厨房",
        model: "lumi.sensor_smoke.v1",
        isOnline: true,
        kind: {
          kind: "sensor",
          temperature: null,
          humidity: null,
          battery: 92,
          statusText: "烟雾告警",
          alertKind: "smoke",
          safetyObservations: [{ entityId: "smoke_1:alarm", kind: "smoke", alarming: true }],
        },
      },
    ];
    app.lastCloudRefreshAt = scheduler.now();
    app.lastPanelInteractionAtMs = scheduler.now();
    app.isPanelVisible = () => true;
    app.refreshDevices = async () => {
      refreshCount += 1;
      app!.lastCloudRefreshAt = scheduler.now();
      app!.cloudValuesStale = false;
    };

    assert.equal(safetyAlertsRelyOnPolling(app), true);
    startTimerLoop(app, { scheduler, intervalMs: 1000 });
    bindLifecycleRecovery(app, {
      window: win,
      document: doc,
      scheduler,
      isDocumentVisible: () => false,
      isWindowFocused: () => false,
    });
    const center = getHostActivityCenter(app);
    center.hasObservedNonEmptyDevices = true;

    // Display turns off (PC stays awake): safety monitoring stays on hidden 60s cadence (not 1s fast interval, not 0 timers).
    win.dispatch("menumijia:display-power", { asleep: true });
    assert.equal(canRefreshDevicesInBackground(app), true);
    assert.equal(scheduler.activeTimers, 1);

    scheduler.advance(30_000);
    assert.equal(refreshCount, 0, "display-off drops from 1s visible fast timer to hidden 60s safety cadence");
    assert.equal(center.lastEvaluatedAtMs, 0);

    scheduler.advance(30_000);
    assert.equal(refreshCount, 1, "safety polling refreshes during display-off");
    assert.equal(center.lastEvaluatedAtMs, 70_000, "tickSafetyAndHealth runs during display-off");
    assert.ok(
      center.recentSafetyAlerts.some((entry) => entry.alert.deviceId === "smoke_1"),
      "smoke alert is evaluated and recorded while display is off",
    );

    // Actual OS suspension cancels all timers & blocks polling even when safety alerts are enabled.
    const evaluatedBeforeSleep = center.lastEvaluatedAtMs;
    win.dispatch("menumijia:system-sleep");
    assert.equal(scheduler.activeTimers, 0);
    assert.equal(canRefreshDevicesInBackground(app), false);
    scheduler.advance(10 * 60_000);
    assert.equal(refreshCount, 1, "no refreshes during actual system sleep");
    assert.equal(center.lastEvaluatedAtMs, evaluatedBeforeSleep, "no safety ticks during actual system sleep");

    // System wake restores timers and triggers recovery refresh.
    app.cloudValuesStale = true;
    win.dispatch("menumijia:system-wake");
    assert.equal(scheduler.activeTimers, 2);
    scheduler.advance(500);
    assert.equal(scheduler.activeTimers, 1);
    assert.equal(refreshCount, 2, "system-wake triggers recovery refresh");
    app.dispose();
    app = null;

    // Away-mode monitoring (`onlyWhenAway: true` + lock sampling) stays active on display-off.
    localStorage.clear();
    saveSensorAlertPolicy({ enabled: { contact: true }, onlyWhenAway: true }, localStorage);
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "xiaomiCloud",
        hasCompletedOnboarding: true,
      }),
    );
    const prevTauriInternals = window.__TAURI_INTERNALS__;
    let lockChecks = 0;
    window.__TAURI_INTERNALS__ = {
      invoke: async <T>(cmd: string): Promise<T> => {
        if (cmd === "is_workstation_locked") {
          lockChecks += 1;
          return true as T;
        }
        return null as T;
      },
    };
    try {
      const awayScheduler = new FakeScheduler();
      const awayWin = new FakeEventTarget();
      const awayDoc = new FakeEventTarget();
      app = new MenuMijiaWindowsApp(element("#app"));
      await app.initialCredentialsReady;
      app.settings.miSession = MI_SESSION;
      app.devices = [
        {
          id: "door_1",
          name: "入户门窗传感器",
          roomId: "entry",
          roomName: "玄关",
          model: "lumi.sensor_magnet.v2",
          isOnline: true,
          kind: {
            kind: "sensor",
            temperature: null,
            humidity: null,
            battery: 88,
            statusText: "已关闭",
            alertKind: "contact",
            safetyObservations: [{ entityId: "door_1:contact", kind: "contact", alarming: false }],
          },
        },
      ];
      app.lastCloudRefreshAt = awayScheduler.now();
      app.lastPanelInteractionAtMs = awayScheduler.now();
      app.isPanelVisible = () => false;
      app.refreshDevices = async () => {
        app!.lastCloudRefreshAt = awayScheduler.now();
      };
      assert.equal(safetyAlertsRelyOnPolling(app), true);

      startTimerLoop(app, { scheduler: awayScheduler, intervalMs: 1000 });
      bindLifecycleRecovery(app, {
        window: awayWin,
        document: awayDoc,
        scheduler: awayScheduler,
        isDocumentVisible: () => false,
        isWindowFocused: () => false,
      });
      const awayCenter = getHostActivityCenter(app);
      awayCenter.hasObservedNonEmptyDevices = true;

      awayWin.dispatch("menumijia:display-power", { asleep: true });
      assert.equal(awayScheduler.activeTimers, 1);

      awayScheduler.advance(10_000);
      await Promise.resolve();
      await Promise.resolve();
      assert.ok(lockChecks >= 1, "away-mode lock sampling runs during display-off");
      assert.equal(awayCenter.lastSampledLockState, true);

      // Door opens while workstation is locked & display is off: next tick records away-only contact alert.
      app.devices = [
        {
          ...app.devices[0]!,
          kind: {
            kind: "sensor",
            temperature: null,
            humidity: null,
            battery: 88,
            statusText: "已打开",
            alertKind: "contact",
            safetyObservations: [{ entityId: "door_1:contact", kind: "contact", alarming: true }],
          },
        },
      ];
      awayScheduler.advance(10_000);
      assert.ok(
        awayCenter.recentSafetyAlerts.some((entry) => entry.alert.deviceId === "door_1"),
        "away-mode contact alert fires while display is off",
      );
      app.dispose();
      app = null;
    } finally {
      if (prevTauriInternals === undefined) {
        delete window.__TAURI_INTERNALS__;
      } else {
        window.__TAURI_INTERNALS__ = prevTauriInternals;
      }
    }

    // Home Assistant leak sensor: display-off keeps HA live push + tickSafetyAndHealth active, while system-sleep pauses & resets both.
    localStorage.clear();
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "homeAssistant",
        haBaseURL: "http://127.0.0.1:8123",
        haToken: "tok",
        hasCompletedOnboarding: true,
      }),
    );
    const leakRawSnapshot = {
      areas: [{ area_id: "kitchen", name: "厨房" }],
      devices: [{ id: "dev_leak", area_id: "kitchen", name: "厨房水浸传感器" }],
      entities: [{ entity_id: "binary_sensor.kitchen_leak", device_id: "dev_leak", area_id: "kitchen" }],
      states: [
        {
          entity_id: "binary_sensor.kitchen_leak",
          state: "off",
          attributes: { friendly_name: "厨房水浸传感器", device_class: "moisture" },
        },
      ],
    };
    const haScheduler = new FakeScheduler();
    const haWin = new FakeEventTarget();
    const haDoc = new FakeEventTarget();
    let haRefreshCalls = 0;
    app = new MenuMijiaWindowsApp(element("#app"));
    await app.initialCredentialsReady;
    app.settings.haBaseURL = "http://127.0.0.1:8123";
    app.settings.haToken = "tok";
    app.haInvokeOverride = async <T>() => {
      haRefreshCalls += 1;
      return leakRawSnapshot as T;
    };
    await app.refreshHADevices(true);
    assert.equal(safetyAlertsRelyOnPolling(app), true);

    app.lastCloudRefreshAt = haScheduler.now();
    app.lastPanelInteractionAtMs = haScheduler.now();
    app.isPanelVisible = () => false;
    startTimerLoop(app, { scheduler: haScheduler, intervalMs: 1000 });
    bindLifecycleRecovery(app, {
      window: haWin,
      document: haDoc,
      scheduler: haScheduler,
      isDocumentVisible: () => false,
      isWindowFocused: () => false,
    });
    const haCenter = getHostActivityCenter(app);
    haCenter.hasObservedNonEmptyDevices = true;

    haWin.dispatch("menumijia:display-power", { asleep: true });
    assert.equal(haScheduler.activeTimers, 1);

    // HA WS live push arrives while display is off -> updates device state and is evaluated by tickSafetyAndHealth.
    haWin.dispatch("menumijia:ha-state-changed", {
      entity_id: "binary_sensor.kitchen_leak",
      new_state: {
        entity_id: "binary_sensor.kitchen_leak",
        state: "on",
        attributes: { friendly_name: "厨房水浸传感器", device_class: "moisture" },
      },
    });
    assert.equal(flushHostHaStateChanged(app), true, "HA live push stays active during display-off");
    const leakDev = app.devices.find((d) => d.kind.kind === "sensor");
    assert.equal(
      leakDev?.kind.kind === "sensor" && leakDev.kind.safetyObservations?.some((obs) => obs.kind === "leak" && obs.alarming),
      true,
    );
    app.lastCloudRefreshAt = haScheduler.now();
    haScheduler.advance(60_000);
    assert.ok(
      haCenter.recentSafetyAlerts.some((entry) => entry.alert.deviceId === leakDev!.id),
      "leak alert pushed via HA live event is evaluated while display is off",
    );

    // System sleep pauses timers and resets/discards HA live push even with leak sensor enabled.
    const callsBeforeSleep = haRefreshCalls;
    haWin.dispatch("menumijia:system-sleep");
    assert.equal(haScheduler.activeTimers, 0);
    haWin.dispatch("menumijia:ha-state-changed", {
      entity_id: "binary_sensor.kitchen_leak",
      new_state: {
        entity_id: "binary_sensor.kitchen_leak",
        state: "off",
        attributes: { friendly_name: "厨房水浸传感器", device_class: "moisture" },
      },
    });
    assert.equal(flushHostHaStateChanged(app), false, "system-sleep resets & discards HA live push");
    haScheduler.advance(10 * 60_000);
    assert.equal(haRefreshCalls, callsBeforeSleep);

    app.cloudValuesStale = true;
    haWin.dispatch("menumijia:system-wake");
    assert.equal(haScheduler.activeTimers, 2);
    haScheduler.advance(500);
    assert.equal(haScheduler.activeTimers, 1);
    await Promise.resolve();
    await Promise.resolve();
    assert.ok(haRefreshCalls > callsBeforeSleep, "system-wake refreshes HA and re-seeds snapshot");
    resetHostHaLivePush(app);
  });

  it("B1+B2: wires HAHomeSnapshot push with per-entity optimistic lock isolation, dual-source guard, multi-camera doorbell mapping, generation pinning & sleep reset", async () => {
    const rawSnapshot = {
      areas: [{ area_id: "living", name: "客厅" }],
      devices: [
        { id: "dev_light", area_id: "living", name: "客厅吸顶灯" },
        { id: "dev_sensor", area_id: "living", name: "客厅温湿度计" },
        { id: "dev_cam1", area_id: "living", name: "前门门铃" },
        { id: "dev_cam2", area_id: "living", name: "后门摄像机" },
      ],
      entities: [
        { entity_id: "light.living", device_id: "dev_light", area_id: "living" },
        { entity_id: "sensor.living_temp", device_id: "dev_sensor", area_id: "living" },
        { entity_id: "camera.front_door", device_id: "dev_cam1", area_id: "living" },
        { entity_id: "event.front_door_doorbell", device_id: "dev_cam1", area_id: "living" },
        { entity_id: "camera.back_door", device_id: "dev_cam2", area_id: "living" },
      ],
      states: [
        { entity_id: "light.living", state: "off", attributes: { friendly_name: "客厅吸顶灯", brightness: 0 } },
        { entity_id: "sensor.living_temp", state: "24.0", attributes: { friendly_name: "客厅温度", device_class: "temperature", unit_of_measurement: "°C" } },
        { entity_id: "camera.front_door", state: "idle", attributes: { friendly_name: "前门门铃" } },
        { entity_id: "event.front_door_doorbell", state: "2026-12-01T00:00:00Z", attributes: { device_class: "doorbell" } },
        { entity_id: "camera.back_door", state: "idle", attributes: { friendly_name: "后门摄像机" } },
      ],
    };

    const client = new HomeAssistantClient("http://127.0.0.1:8123", "tok", async <T>() => rawSnapshot as T);
    let capturedRaw: unknown = null;
    let capturedGen = -1;
    await client.snapshot(false, (raw, generation) => {
      capturedRaw = raw;
      capturedGen = generation;
    });
    assert.ok(capturedRaw === rawSnapshot);
    assert.ok(capturedGen >= 1);
    assert.equal("lastRawSnapshot" in client, false);

    const haSnap = new HAHomeSnapshot();
    assert.equal(haSnap.seedFromSnapshot(rawSnapshot), true);
    const detector = new DoorbellDetector();
    const initialSynth = haSnap.applyStateChanged({
      entity_id: "sensor.living_temp",
      new_state: { entity_id: "sensor.living_temp", state: "24.5", attributes: { friendly_name: "客厅温度", device_class: "temperature", unit_of_measurement: "°C" } },
    })!;
    detector.ingestHASnapshot(rawSnapshot, initialSynth.devices);
    const ringHome = haSnap.applyStateChanged({
      entity_id: "event.front_door_doorbell",
      new_state: { entity_id: "event.front_door_doorbell", state: "2026-12-01T01:00:00Z", attributes: { device_class: "doorbell" } },
    })!;
    const rings = haSnap.takeDoorbellRings();
    assert.equal(rings.length, 1);
    const frontCamera = ringHome.devices.find((d) => d.kind.kind === "camera" && d.name === "前门门铃");
    assert.ok(frontCamera);
    const detected = detector.ingestHASnapshot(haSnap.doorbellSnapshotForRings(rings), ringHome.devices);
    assert.equal(detected.length, 1);
    assert.equal(detected[0]?.deviceId, frontCamera.id);

    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "homeAssistant",
        haBaseURL: "http://127.0.0.1:8123",
        haToken: "tok",
        hasCompletedOnboarding: true,
      }),
    );
    app = new MenuMijiaWindowsApp(element("#app"));
    await app.initialCredentialsReady;
    app.settings.haBaseURL = "http://127.0.0.1:8123";
    app.settings.haToken = "tok";
    app.haInvokeOverride = async <T>() => rawSnapshot as T;
    await app.refreshHADevices(true);

    const lockedLight = app.devices.find((d) => d.kind.kind === "light")!;
    const lightId = lockedLight.id;
    assert.equal(lockedLight.kind.kind === "light" && lockedLight.kind.isOn, false);
    app.devices = app.devices.map((d) =>
      d.id === lightId && d.kind.kind === "light" ? { ...d, kind: { ...d.kind, isOn: true } } : d,
    );
    lockOptimistic(app, lightId, 5_000);
    let resolveReadBack: () => void = () => {};
    const ticket = scheduleDelayedReadBack(app, lightId, 0, () => new Promise<void>((r) => { resolveReadBack = r; }));
    await new Promise((r) => setTimeout(r, 10));

    assert.equal(
      handleHostHaStateChangedEvent(
        app,
        {
          entity_id: "sensor.living_temp",
          new_state: { entity_id: "sensor.living_temp", state: "25.5", attributes: { friendly_name: "客厅温度", device_class: "temperature", unit_of_measurement: "°C" } },
          generation: capturedGen,
        },
        { coalesceMs: 50 },
      ),
      true,
    );
    assert.equal(flushHostHaStateChanged(app), true);
    const afterSensorPush = app.devices.find((d) => d.id === lightId)!;
    assert.equal(afterSensorPush.kind.kind === "light" && afterSensorPush.kind.isOn, true, "unrelated sensor push preserves locked light");
    resolveReadBack();
    ticket.cancel();

    assert.equal(
      handleHostHaStateChangedEvent(
        app,
        {
          entity_id: "light.living",
          new_state: { entity_id: "light.living", state: "off", attributes: { friendly_name: "客厅吸顶灯" } },
          generation: capturedGen,
        },
        { coalesceMs: 50 },
      ),
      true,
    );
    app.sourceEpoch.advance("localWrite");
    const writeEpoch = app.sourceEpoch.capture().pollCapturedEpoch;
    lockOptimistic(app, lightId, 5_000, { writeEpoch });
    assert.equal(flushHostHaStateChanged(app), true);
    const afterQueuedStale = app.devices.find((d) => d.id === lightId)!;
    assert.equal(afterQueuedStale.kind.kind === "light" && afterQueuedStale.kind.isOn, true, "pre-write queued push cannot overwrite newer local write");

    assert.equal(
      handleHostHaStateChangedEvent(app, {
        entity_id: "light.living",
        new_state: { entity_id: "light.living", state: "on", attributes: {} },
        generation: capturedGen - 1,
      }),
      false,
      "stale lower generation is rejected after seed",
    );

    app.settings.miSession = MI_SESSION;
    app.dualSourceEnabledOverride = true;
    app.devices = [...app.devices, makeLight("mi:dev_extra", "米家台灯", true)];
    assert.equal(
      handleHostHaStateChangedEvent(app, {
        entity_id: "sensor.living_temp",
        new_state: { entity_id: "sensor.living_temp", state: "26.0", attributes: { device_class: "temperature", unit_of_measurement: "°C" } },
        generation: capturedGen,
      }),
      false,
    );
    assert.ok(app.devices.some((d) => d.id === "mi:dev_extra"), "dual-source Xiaomi devices are never wiped by HA push");

    app.settings.miSession = null;
    app.dualSourceEnabledOverride = null;
    await app.refreshHADevices(true);
    window.dispatchEvent(new window.CustomEvent("menumijia:display-power", { detail: { asleep: true } }));
    window.dispatchEvent(
      new window.CustomEvent("menumijia:ha-state-changed", {
        detail: {
          entity_id: "light.living",
          new_state: { entity_id: "light.living", state: "on", attributes: { friendly_name: "客厅吸顶灯" } },
          generation: capturedGen,
        },
      }),
    );
    assert.equal(
      flushHostHaStateChanged(app),
      true,
      "display-off preserves HA live push cache while Rust WS remains connected",
    );
    window.dispatchEvent(new window.CustomEvent("menumijia:display-power", { detail: { asleep: false } }));
    window.dispatchEvent(new window.CustomEvent("menumijia:system-sleep"));
    window.dispatchEvent(new window.CustomEvent("menumijia:system-wake"));
    assert.equal(
      handleHostHaStateChangedEvent(app, {
        entity_id: "light.living",
        new_state: { entity_id: "light.living", state: "off", attributes: {} },
        generation: capturedGen,
      }),
      false,
      "system-sleep resets live push cache until next snapshot re-seeds",
    );
    resetHostHaLivePush(app);
  });

  it("B3: incremental HA pushes do not starve full-snapshot cloudRefreshDue and sibling telemetry on a shared HA device does not confirm an in-flight read-back", async () => {
    const sharedDeviceSnapshot = {
      areas: [{ area_id: "living", name: "客厅" }],
      devices: [{ id: "dev_combo", area_id: "living", name: "客厅灯温一体设备" }],
      entities: [
        { entity_id: "light.combo", device_id: "dev_combo", area_id: "living" },
        { entity_id: "sensor.combo_temp", device_id: "dev_combo", area_id: "living" },
      ],
      states: [
        { entity_id: "light.combo", state: "off", attributes: { friendly_name: "客厅灯", brightness: 0 } },
        {
          entity_id: "sensor.combo_temp",
          state: "23.0",
          attributes: { friendly_name: "客厅灯温度", device_class: "temperature", unit_of_measurement: "°C" },
        },
      ],
    };

    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "homeAssistant",
        haBaseURL: "http://127.0.0.1:8123",
        haToken: "tok",
        hasCompletedOnboarding: true,
      }),
    );
    app = new MenuMijiaWindowsApp(element("#app"));
    await app.initialCredentialsReady;
    app.settings.haBaseURL = "http://127.0.0.1:8123";
    app.settings.haToken = "tok";
    let snapshotCalls = 0;
    app.haInvokeOverride = async <T>() => {
      snapshotCalls += 1;
      return sharedDeviceSnapshot as T;
    };
    await app.refreshHADevices(true);
    assert.equal(snapshotCalls, 1);

    // 1. Frequent incremental sensor pushes must not advance lastCloudRefreshAt or starve full-snapshot registry refreshes.
    const baselineRefreshAt = 10_000;
    app.lastCloudRefreshAt = baselineRefreshAt;
    app.lastPanelInteractionAtMs = baselineRefreshAt;
    for (const temp of ["23.1", "23.2", "23.3"]) {
      assert.equal(
        handleHostHaStateChangedEvent(
          app,
          {
            entity_id: "sensor.combo_temp",
            new_state: {
              entity_id: "sensor.combo_temp",
              state: temp,
              attributes: { friendly_name: "客厅灯温度", device_class: "temperature", unit_of_measurement: "°C" },
            },
          },
          { coalesceMs: 0 },
        ),
        true,
      );
    }
    assert.equal(app.lastCloudRefreshAt, baselineRefreshAt, "incremental HA push must not advance lastCloudRefreshAt");
    assert.equal(
      cloudRefreshDue(baselineRefreshAt + 60_000, app.lastCloudRefreshAt, false, pollingDecayInputs(app)),
      true,
      "periodic full-snapshot registry refresh remains due after frequent incremental pushes",
    );

    // 2. Sibling telemetry push on a shared HA device must not confirm/clear an in-flight control read-back.
    const comboLight = app.devices.find((d) => d.kind.kind === "light")!;
    const comboId = comboLight.id;
    assert.equal(comboLight.kind.kind === "light" && comboLight.kind.isOn, false);

    app.devices = app.devices.map((d) =>
      d.id === comboId && d.kind.kind === "light" ? { ...d, kind: { ...d.kind, isOn: true } } : d,
    );
    lockOptimistic(app, comboId, 5_000, { baselineDevice: comboLight });
    let resolveReadBack: () => void = () => {};
    const ticket = scheduleDelayedReadBack(app, comboId, 0, () => new Promise<void>((r) => { resolveReadBack = r; }));
    await new Promise((r) => setTimeout(r, 10));

    assert.equal(
      handleHostHaStateChangedEvent(
        app,
        {
          entity_id: "sensor.combo_temp",
          new_state: {
            entity_id: "sensor.combo_temp",
            state: "23.8",
            attributes: { friendly_name: "客厅灯温度", device_class: "temperature", unit_of_measurement: "°C" },
          },
        },
        { coalesceMs: 0 },
      ),
      true,
    );
    const afterSiblingPush = app.devices.find((d) => d.id === comboId)!;
    assert.equal(
      afterSiblingPush.kind.kind === "light" && afterSiblingPush.kind.isOn,
      true,
      "sibling temperature push on shared HA device must not confirm read-back or revert optimistic light state",
    );

    // The in-flight read-back confirmation remains intact until the real full snapshot settles it.
    await app.refreshHADevices(true);
    const afterRealReadBack = app.devices.find((d) => d.id === comboId)!;
    assert.equal(
      afterRealReadBack.kind.kind === "light" && afterRealReadBack.kind.isOn,
      false,
      "real full read-back snapshot still authoritatively resolves the in-flight read-back",
    );
    resolveReadBack();
    ticket.cancel();
    resetHostHaLivePush(app);
  });

  it("C1+C2+C3: fast-rejects encrypted bodies, bounds getProps concurrency to 3, persists sanitized SWR cache, and clears SWR on Connections sign-out", async () => {
    const realParse = JSON.parse;
    let parseCalls = 0;
    JSON.parse = ((...args: Parameters<typeof JSON.parse>) => {
      parseCalls += 1;
      return realParse(...args);
    }) as typeof JSON.parse;
    try {
      assert.equal(parseJsonObject("SGVsbG8gZW5jcnlwdGVkIHBheWxvYWQ="), null);
      assert.equal(parseCalls, 0);
      assert.deepEqual(parseJsonObject('&&&START&&&{"code":0}'), { code: 0 });
      assert.equal(parseCalls, 1);
    } finally {
      JSON.parse = realParse;
    }

    let inFlight = 0;
    let maxInFlight = 0;
    const keys = Array.from({ length: 350 }, (_, i) => ({ did: `d${i}`, siid: 2, piid: 1 }));
    const client = new MiCloudClient(MI_SESSION, async (req) => {
      inFlight += 1;
      maxInFlight = Math.max(maxInFlight, inFlight);
      await new Promise((r) => setTimeout(r, 15));
      inFlight -= 1;
      const form = new URLSearchParams(req.body ?? "");
      const signedNonce = MiCloudCrypto.signedNonce(MI_SESSION.ssecurity, form.get("_nonce") ?? "");
      const parsed = JSON.parse(MiCloudCrypto.decryptResponse(form.get("data") ?? "", signedNonce)) as {
        params: Array<{ did: string; siid: number; piid: number }>;
      };
      return {
        status: 200,
        headers: {},
        body: JSON.stringify({
          code: 0,
          result: parsed.params.map((p) => ({ did: p.did, siid: p.siid, piid: p.piid, code: 0, value: true })),
        }),
      };
    });
    const props = await client.getProps(keys);
    assert.equal(props.size, 350);
    assert.ok(maxInFlight >= 2 && maxInFlight <= 3, `expected concurrency 2..3, got ${maxInFlight}`);

    const topology = {
      sessionFingerprint: miSessionFingerprint(MI_SESSION),
      sourceRevision: 1,
      selectedHomeId: null,
      allDevices: [
        { did: "d1", name: "台灯", model: "yeelink.light.lamp4", isOnline: true, specType: null, localIp: "192.168.1.50", mac: "AA:BB:CC:DD:EE:FF" },
      ],
      allRooms: [{ id: "r1", name: "书房", dids: ["d1"], ownerUid: "999888777" }],
      rawDevices: [
        { did: "d1", name: "台灯", model: "yeelink.light.lamp4", isOnline: true, specType: null, localIp: "192.168.1.50", mac: "AA:BB:CC:DD:EE:FF" },
      ],
      rooms: [{ id: "r1", name: "书房", dids: ["d1"], ownerUid: "999888777" }],
      specs: {},
      membersByGroup: new Map([["group.1", ["d1"]]]),
    };
    assert.equal(persistXiaomiTopologySwr(topology, localStorage, 1000), true);
    const storedRaw = localStorage.getItem(MI_TOPOLOGY_SWR_STORAGE_KEY) ?? "";
    assert.equal(storedRaw.includes("192.168.1.50"), false);
    assert.equal(storedRaw.includes("AA:BB:CC:DD:EE:FF"), false);
    assert.equal(storedRaw.includes("999888777"), false);
    assert.equal(storedRaw.includes(MI_SESSION.serviceToken), false);

    const loaded = loadPersistedXiaomiTopologySwr(MI_SESSION, null, 2, localStorage, 2000);
    assert.equal(loaded?.rawDevices[0]?.did, "d1");
    assert.deepEqual(loaded?.membersByGroup.get("group.1"), ["d1"]);
    assert.equal(loadPersistedXiaomiTopologySwr(MI_SESSION, null, 2, localStorage, 1000 + MI_TOPOLOGY_SWR_TTL_MS + 1), null);

    assert.equal(persistXiaomiTopologySwr(topology, localStorage, 1000), true);
    localStorage.setItem(STORAGE_KEY, JSON.stringify({ connectionMode: "demo", hasCompletedOnboarding: true }));
    app = new MenuMijiaWindowsApp(element("#app"));
    finishAllMiAccountsSignedOutOnHost(app, { wasDualSource: false, wasXiaomiMode: true });
    assert.equal(localStorage.getItem(MI_TOPOLOGY_SWR_STORAGE_KEY), null, "Connections sign-out clears SWR topology cache");
    clearPersistedXiaomiTopologySwr(MI_SESSION, localStorage);
  });
});
