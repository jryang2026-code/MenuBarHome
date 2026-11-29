/**
 * P5b-W: Windows 主动建议 alone on/off, plus the fresh-install AI default.
 *
 * Acceptance mapping:
 * 1. 主动建议 has its own switch; closed means the shared tick never enters the suggestion
 *    branch, no ambient signature/ranking is computed, no prompt or count appears, and no
 *    suggestion-specific request is sent. Safety alerts, undo expiry and scheduled commands
 *    keep their cadence on the same tick.
 * 2. A suggestion run that is in flight when the switch closes is dropped (proactive epoch).
 * 3. A brand-new install resolves its switches from `Shared/capability-manifest.json`
 *    (`proactive-suggestions: true`), while upgrades keep what they had
 *    and an uncertain identity read changes nothing (fail-closed).
 * 4. zh-Hans / zh-Hant / en wording ships for every new string.
 */

import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { closeTestWindow, installCssEscape, mountTestWindow } from "./uiHarness.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { startTimerLoop, type LifecycleScheduler } from "../src/ui/appLifecycle.js";
import { markTimerSnapshotReady } from "../src/ui/scheduledCommands.js";
import { loadSharedCapabilityManifest } from "../src/core/capabilityManifest.js";
import { resolveCapabilityInstallSelection } from "../src/core/capabilityReferenceVerdict.js";
import { applyFreshInstallFeatureSwitches } from "../src/core/freshInstallDefaults.js";
import { isProactiveSuggestionsEnabled } from "../src/core/assistant.js";
import { currentProactiveSuggestions } from "../src/ui/proactive.js";
import { getHostActivityCenter } from "../src/ui/activityStackView.js";

let dom: Window;

function mountApp(persisted: Record<string, unknown> | null): MenuMijiaWindowsApp {
  if (persisted) localStorage.setItem(STORAGE_KEY, JSON.stringify(persisted));
  const root = document.querySelector<HTMLElement>("#app");
  assert.ok(root);
  return new MenuMijiaWindowsApp(root);
}

function mountDemoApp(): MenuMijiaWindowsApp {
  return mountApp({ connectionMode: "demo", hasCompletedOnboarding: true, autoCheckUpdates: false });
}

interface ScheduledTask {
  readonly id: number;
  readonly kind: "timeout" | "interval";
  readonly handler: () => void;
  cancelled: boolean;
}

/** Minimal scheduler: only the shared 1s interval matters here. */
class FakeScheduler implements LifecycleScheduler {
  public currentMs: number;
  private nextId = 1;
  private readonly tasks = new Map<number, ScheduledTask>();
  private intervalHandler: (() => void) | null = null;

  constructor(initialMs = 100_000) {
    this.currentMs = initialMs;
  }

  public readonly now = (): number => this.currentMs;

  public readonly setTimeout = (handler: () => void, delayMs: number): number => {
    const id = this.nextId++;
    this.tasks.set(id, { id, kind: "timeout", handler, cancelled: false });
    void delayMs;
    return id;
  };

  public readonly clearTimeout = (handle: unknown): void => {
    const task = this.tasks.get(handle as number);
    if (task) task.cancelled = true;
    this.tasks.delete(handle as number);
  };

  public readonly setInterval = (handler: () => void, intervalMs: number): number => {
    void intervalMs;
    this.intervalHandler = handler;
    return this.nextId++;
  };

  public readonly clearInterval = (): void => {
    this.intervalHandler = null;
  };

  public advanceBy(ms: number): void {
    this.currentMs += ms;
    this.intervalHandler?.();
  }
}

async function settle(times = 4): Promise<void> {
  for (let i = 0; i < times; i += 1) await setImmediate();
}

/** Counts reads of the ambient readings that only the suggestion signature needs. */
function countAmbientReads(app: MenuMijiaWindowsApp): () => number {
  const descriptor = Object.getOwnPropertyDescriptor(MenuMijiaWindowsApp.prototype, "computedEnvironmentReadings");
  let reads = 0;
  Object.defineProperty(app, "computedEnvironmentReadings", {
    configurable: true,
    get() {
      reads += 1;
      return descriptor?.get?.call(app) ?? [];
    },
  });
  return () => reads;
}

beforeEach(() => {
  dom = mountTestWindow({ stubInterval: true });
  installCssEscape();
});

afterEach(async () => {
  await closeTestWindow(dom);
});

describe("P5b-W acceptance 1: 主动建议 is a switch of its own", () => {
  it("is on unless the user turned it off", () => {
    assert.equal(isProactiveSuggestionsEnabled({}), true, "missing field keeps legacy behavior");
    assert.equal(isProactiveSuggestionsEnabled({ proactiveSuggestionsEnabled: true }), true);
    assert.equal(isProactiveSuggestionsEnabled({ proactiveSuggestionsEnabled: false }), false);
  });

  it("returns no suggestions and reads no ambient data while the switch is off", () => {
    const app = mountDemoApp();
    const ambientReads = countAmbientReads(app);

    app.settings.proactiveSuggestionsEnabled = false;
    assert.deepEqual(currentProactiveSuggestions(app), [], "no local suggestions surface while off");
    assert.equal(ambientReads(), 0, "the ambient readings must not be read");

    app.settings.proactiveSuggestionsEnabled = true;
    currentProactiveSuggestions(app);
    assert.ok(ambientReads() > 0, "sanity: the enabled path does read the ambient readings");
  });

  it("keeps safety, undo and timers running on the shared tick while suggestions stay off", async () => {
    const app = mountDemoApp();
    app.settings.connectionMode = "xiaomiCloud";
    app.settings.miSession = {
      userId: "10001",
      cUserId: "",
      serviceToken: "tok",
      ssecurity: "sec",
      passToken: "",
      region: "cn",
    };
    app.settings.proactiveSuggestionsEnabled = false;
    app.settings.eventAutomationEnabled = false;
    app.refreshDevices = async () => {};

    const scheduler = new FakeScheduler();
    const realDateNow = Date.now;
    Date.now = () => scheduler.now();

    const center = getHostActivityCenter(app);
    app.devices = [
      ...app.devices,
      {
        id: "sensor.study_battery",
        name: "书房门磁",
        roomId: "room_study",
        roomName: "书房",
        model: "lumi.sensor_magnet.aq2",
        isOnline: true,
        kind: { kind: "sensor", battery: 10, temperature: null, humidity: null },
      },
    ];
    let ranScheduled = 0;
    app.runScheduledCommand = async () => {
      ranScheduled += 1;
    };

    const stopLoop = startTimerLoop(app, { scheduler, intervalMs: 1000 });
    try {
      await settle();
      markTimerSnapshotReady(app);

      app.lastUndoAction = { summary: "关闭书房台灯", steps: [], expiresAtMs: scheduler.now() + 1_000 };
      app.scheduledCommands = [
        {
          id: "sched-p5bw",
          command: "关闭书房台灯",
          intents: [],
          delaySeconds: 2,
          fireTimestampMs: scheduler.now() + 2_000,
          reply: "已定时关闭书房台灯",
        },
      ];

      for (let i = 0; i < 4; i += 1) {
        scheduler.advanceBy(1_000);
        await settle();
      }

      assert.deepEqual(currentProactiveSuggestions(app), [], "nothing is prompted or counted");
      assert.equal(app.lastUndoAction, null, "undo expiry still runs");
      assert.equal(ranScheduled, 1, "scheduled commands still fire");
      assert.ok(
        center.recentSafetyAlerts.some((entry) => entry.alert.category === "lowBattery"),
        "safety alert evaluation still runs",
      );
    } finally {
      stopLoop();
      Date.now = realDateNow;
    }
  });
});

describe("P5b-W acceptance 2: fresh installs follow the manifest, upgrades keep their values", () => {
  const manifest = loadSharedCapabilityManifest();
  /** P4a-W's own resolver, used the way startup uses it: identity first, defaults second. */
  const resolve = (evidence: Parameters<typeof resolveCapabilityInstallSelection>[0]) =>
    resolveCapabilityInstallSelection(evidence, manifest);

  it("resolves the manifest defaults for a brand-new install", () => {
    const settings: { proactiveSuggestionsEnabled?: boolean; eventAutomationEnabled?: boolean } = {};
    const outcome = applyFreshInstallFeatureSwitches(settings, resolve({}));
    assert.equal(outcome.applied, true);
    assert.equal(settings.proactiveSuggestionsEnabled, true, "proactive-suggestions defaults on");
    assert.equal(settings.eventAutomationEnabled, true);
    assert.deepEqual([...outcome.changedSwitches].sort(), ["eventAutomationEnabled", "proactiveSuggestionsEnabled"]);
  });

  it("leaves every other install mode and every explicit choice alone", () => {
    const otherModes = [
      resolve({ hasLegacySettingsOrOnboarding: true }),
      resolve({
        explicitSelection: {
          enabledConnections: [],
          enabledConnectionScopes: [],
          enabledFeatures: ["proactive-suggestions"],
          enabledCategories: [],
        },
      }),
      resolve({ identityReadFailure: "credential_vault_read_failed" }),
    ];
    assert.deepEqual(
      otherModes.map((install) => install.mode),
      ["legacyPreserved", "explicit", "uncertainFallback"],
    );
    for (const install of otherModes) {
      const settings: { proactiveSuggestionsEnabled?: boolean } = {};
      assert.equal(applyFreshInstallFeatureSwitches(settings, install).applied, false, install.mode);
      assert.equal(settings.proactiveSuggestionsEnabled, undefined, `${install.mode}: nothing written`);
    }
    const chosen = { proactiveSuggestionsEnabled: false };
    applyFreshInstallFeatureSwitches(chosen, resolve({}));
    assert.equal(chosen.proactiveSuggestionsEnabled, false);
  });

  it("follows the manifest's dependency rule when a default depends on another capability", () => {
    const fresh = resolve({});
    assert.equal(fresh.mode, "freshInstall");
    assert.deepEqual(
      [...fresh.selection.enabledFeatures].sort(),
      ["camera-live", "event-automation", "plug-energy", "proactive-suggestions", "sensor-history"],
    );
  });

  it("applies defaults on fresh install and leaves upgrades untouched", async () => {
    const fresh = mountApp(null);
    await settle();
    assert.equal(fresh.settings.proactiveSuggestionsEnabled, true, "suggestions still default on");

    await closeTestWindow(dom);
    dom = mountTestWindow({ stubInterval: true });
    installCssEscape();

    const upgrade = mountApp({ connectionMode: "demo", hasCompletedOnboarding: true, autoCheckUpdates: false });
    await settle();
    assert.equal(upgrade.settings.proactiveSuggestionsEnabled, undefined, "no value is invented for an upgrade");
    assert.equal(isProactiveSuggestionsEnabled(upgrade.settings), true, "and keeps its suggestions");
  });

  it("changes nothing when the identity read fails (fail-closed)", async () => {
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      configurable: true,
      value: {
        invoke: async (cmd: string) => {
          if (cmd === "secure_store_get") throw new Error("credential manager unavailable");
          return null;
        },
      },
    });
    const unreadable = mountApp(null);
    await settle();
    assert.equal(unreadable.identityMigrationDiagnostic, "credential_vault_read_failed");
    assert.equal(unreadable.settings.proactiveSuggestionsEnabled, undefined);
    await unreadable.retryIdentityMigration();
    await settle();
    assert.equal(unreadable.settings.proactiveSuggestionsEnabled, undefined);

    await closeTestWindow(dom);
    dom = mountTestWindow({ stubInterval: true });
    installCssEscape();

    localStorage.setItem(STORAGE_KEY, "{not json");
    const corrupt = mountApp(null);
    await settle();
    assert.equal(corrupt.settings.proactiveSuggestionsEnabled, undefined, "a settings read error writes nothing");
  });
});
