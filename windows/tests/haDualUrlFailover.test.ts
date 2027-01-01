import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import type { Window } from "happy-dom";

import "./dom.js";
import { closeTestWindow, installCssEscape, mountTestWindow } from "./uiHarness.js";
import {
  HA_PRIMARY_REPROBE_INTERVAL_MS,
  HaBlockedRequestError,
  beginHaScopeDisable,
  effectiveHaRemoteURL,
  getActiveHaEndpoint,
  getActiveHaEndpointKind,
  isHaBlockedRequestError,
  requestHaPrimaryReprobe,
  resetHaTransportGateForTests,
  setActiveHaEndpoint,
  shouldReprobeHaPrimary,
} from "../src/core/haTransportGate.js";
import {
  HomeAssistantClient,
  isHaFailoverEligibleError,
  isHaPreConnectUnreachableError,
} from "../src/core/homeAssistant.js";
import { fetchHASnapshotWithIdentities } from "../src/core/dualSourceProvider.js";
import { fetchHomeAssistantSensorHistory } from "../src/core/sensorHistory.js";
import { appDiagnosticsLog } from "../src/core/diagnosticsSummary.js";
import { setLanguage } from "../src/core/i18n.js";
import type { HttpRequest, HttpResponse } from "../src/core/miCloudClient.js";
import type { SmartDevice } from "../src/core/models.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { evaluateCustomCameraStreamUrl } from "../src/ui/cameraLive.js";
import {
  buildDiagnosticsSummaryForHost,
  disconnectHomeAssistantOnHost,
} from "../src/ui/connectionsAndDiagView.js";
import { resolveConnectionStatus } from "../src/ui/connectionStatus.js";
import { loadSettings } from "../src/ui/settings.js";
import { hasUnsavedSettingsChanges, hasUnsavedSettingsDraft } from "../src/ui/settingsEvents.js";
import { captureSettingsDraft, restoreSettingsDraft } from "../src/ui/settingsViews.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";

const PRIMARY_URL = "http://192.168.1.10:8123";
const REMOTE_URL = "https://ha-secret-home.example.com";
const HA_TOKEN = "test-ha-long-lived-access-token";

function makeRawHaSnapshot(lightName = "Living Room Light", state = "on"): Record<string, unknown> {
  return {
    areas: [{ area_id: "living", name: "Living Room" }],
    devices: [{ id: "dev-light-1", area_id: "living", name: lightName, manufacturer: "Test", model: "Lamp" }],
    entities: [{ entity_id: "light.living_lamp", device_id: "dev-light-1", area_id: "living", original_name: lightName }],
    states: [{ entity_id: "light.living_lamp", state, attributes: { friendly_name: lightName } }],
  };
}

/**
 * Simulates the Rust `HaConnections` native registry:
 * `ha_set_connection` sets active `(baseUrl, generation)` or clears it on `baseUrl: null`.
 * `ha_snapshot` and `ha_execute` verify `baseUrl` + `generation` match the active native connection,
 * mirroring `windows/src-tauri/src/home_assistant.rs`.
 */
interface MockNativeHaHarness {
  activeBaseUrl: string | null;
  activeGeneration: number | null;
  readonly calls: Array<{ command: string; args: Record<string, unknown> }>;
  setConnectionCalls: Array<{ baseUrl: string | null; token: string | null; generation: number | null }>;
  serviceEndpointCalls: Array<Record<string, unknown>>;
  probeCalls: Array<{ baseUrl: string; generation: number | null }>;
  onSnapshot: (baseUrl: string, args: Record<string, unknown>) => Promise<unknown>;
  onExecute: (baseUrl: string, args: Record<string, unknown>) => Promise<unknown>;
  onProbe: (baseUrl: string, args: Record<string, unknown>) => Promise<void>;
  onSetServiceEndpoints: (args: Record<string, unknown>) => Promise<unknown>;
  install(): void;
}

function createMockNativeHaHarness(): MockNativeHaHarness {
  let nextGeneration = 0;
  const harness: MockNativeHaHarness = {
    activeBaseUrl: null,
    activeGeneration: null,
    calls: [],
    setConnectionCalls: [],
    serviceEndpointCalls: [],
    probeCalls: [],
    onSnapshot: async () => makeRawHaSnapshot(),
    onExecute: async () => ({}),
    onProbe: async () => undefined,
    onSetServiceEndpoints: async () => null,
    install() {
      (window as unknown as { __TAURI_INTERNALS__?: unknown }).__TAURI_INTERNALS__ = {
        invoke: async (command: string, args: Record<string, unknown> = {}) => {
          harness.calls.push({ command, args });
          if (command === "ha_set_connection") {
            const baseUrl = typeof args.baseUrl === "string" ? args.baseUrl : null;
            const token = typeof args.token === "string" ? args.token : null;
            if (baseUrl) {
              nextGeneration += 1;
              harness.activeBaseUrl = baseUrl;
              harness.activeGeneration = nextGeneration;
              harness.setConnectionCalls.push({ baseUrl, token, generation: nextGeneration });
              return nextGeneration;
            }
            harness.activeBaseUrl = null;
            harness.activeGeneration = null;
            harness.setConnectionCalls.push({ baseUrl: null, token: null, generation: null });
            return null;
          }
          if (command === "ha_probe_endpoint") {
            const baseUrl = String(args.baseUrl ?? "");
            const generation = typeof args.generation === "number" ? args.generation : null;
            if (harness.activeBaseUrl === null || harness.activeGeneration !== generation) {
              throw new Error("Home Assistant connection is disabled or has changed");
            }
            harness.probeCalls.push({ baseUrl, generation });
            await harness.onProbe(baseUrl, args);
            return null;
          }
          if (command === "set_service_endpoints") {
            harness.serviceEndpointCalls.push(args);
            return harness.onSetServiceEndpoints(args);
          }
          if (command === "ha_snapshot") {
            const baseUrl = String(args.baseUrl ?? "");
            const generation = typeof args.generation === "number" ? args.generation : null;
            if (harness.activeBaseUrl !== baseUrl || harness.activeGeneration !== generation) {
              throw new Error(`Rust HaConnections::acquire mismatch: active=${harness.activeBaseUrl}@${harness.activeGeneration}, got=${baseUrl}@${generation}`);
            }
            return harness.onSnapshot(baseUrl, args);
          }
          if (command === "ha_execute") {
            const baseUrl = String(args.baseUrl ?? "");
            const generation = typeof args.generation === "number" ? args.generation : null;
            if (harness.activeBaseUrl !== baseUrl || harness.activeGeneration !== generation) {
              throw new Error(`Rust HaConnections::acquire mismatch: active=${harness.activeBaseUrl}@${harness.activeGeneration}, got=${baseUrl}@${generation}`);
            }
            return harness.onExecute(baseUrl, args);
          }
          if (command === "start_ha_camera_proxy") {
            return {
              generation: Number(args.generation ?? 1),
              streamUrl: `http://127.0.0.1:49152/stream?from=${encodeURIComponent(String(args.baseUrl ?? ""))}`,
              snapshotUrl: `http://127.0.0.1:49152/snap`,
            };
          }
          if (command === "secure_store_get" || command === "secure_store_set" || command === "secure_store_delete") {
            return null;
          }
          return null;
        },
      };
    },
  };
  return harness;
}

describe("Windows HA Dual-URL Failover & Lifecycle", () => {
  let win: Window;

  beforeEach(() => {
    win = mountTestWindow();
    installCssEscape();
    resetHaTransportGateForTests();
    appDiagnosticsLog.clear();
    setLanguage("en");
  });

  afterEach(async () => {
    resetHaTransportGateForTests();
    appDiagnosticsLog.clear();
    await closeTestWindow(win);
  });

  it("fails over primary -> remote without HA_CONNECTION_DISABLED deadlock on re-instantiation and keeps remote sticky", async () => {
    const native = createMockNativeHaHarness();
    const attemptedUrls: string[] = [];
    native.onSnapshot = async (baseUrl) => {
      attemptedUrls.push(baseUrl);
      if (baseUrl === PRIMARY_URL) {
        throw new Error("Home Assistant connection timed out");
      }
      return makeRawHaSnapshot("Remote Lamp", "on");
    };
    native.onExecute = async (baseUrl) => {
      attemptedUrls.push(`exec:${baseUrl}`);
      return {};
    };
    native.install();

    // 1. Initial snapshot fails on primary LAN and automatically fails over to remote.
    const client1 = new HomeAssistantClient(PRIMARY_URL, HA_TOKEN, undefined, REMOTE_URL);
    const home1 = await client1.snapshot(false);
    assert.equal(home1.devices.length, 1);
    assert.equal(home1.devices[0]?.name, "Remote Lamp");
    assert.deepEqual(attemptedUrls, [PRIMARY_URL, REMOTE_URL]);
    assert.equal(getActiveHaEndpointKind(PRIMARY_URL), "remote");
    assert.equal(native.activeBaseUrl, REMOTE_URL);

    // 2. Re-instantiating HomeAssistantClient (as cloudRefresh / commandDispatch do)
    // must NOT deadlock with HA_CONNECTION_DISABLED and must use sticky remote directly.
    attemptedUrls.length = 0;
    const client2 = new HomeAssistantClient(PRIMARY_URL, HA_TOKEN, undefined, REMOTE_URL);
    const home2 = await client2.snapshot(false);
    assert.equal(home2.devices.length, 1);
    assert.deepEqual(attemptedUrls, [REMOTE_URL], "background poll should stay sticky on remote without stalling on primary");

    // 3. Subsequent execute() on a fresh client also routes directly to sticky remote.
    attemptedUrls.length = 0;
    const client3 = new HomeAssistantClient(PRIMARY_URL, HA_TOKEN, undefined, REMOTE_URL);
    await client3.execute({ kind: "setLightPower", entityId: "light.living_lamp", isOn: false }, true);
    assert.deepEqual(attemptedUrls, [`exec:${REMOTE_URL}`]);
  });

  it("re-probes primary on manual refresh (userInitiated=true) or after reprobe interval and switches back to local", async () => {
    const native = createMockNativeHaHarness();
    let primaryReachable = false;
    const attemptedUrls: string[] = [];
    native.onSnapshot = async (baseUrl) => {
      attemptedUrls.push(baseUrl);
      if (baseUrl === PRIMARY_URL && !primaryReachable) {
        throw new Error("Home Assistant address lookup failed");
      }
      return makeRawHaSnapshot(baseUrl === PRIMARY_URL ? "Local Lamp" : "Remote Lamp");
    };
    native.install();

    const client = new HomeAssistantClient(PRIMARY_URL, HA_TOKEN, undefined, REMOTE_URL);
    await client.snapshot(false);
    assert.equal(getActiveHaEndpointKind(PRIMARY_URL), "remote");

    // Primary comes back online.
    primaryReachable = true;
    const activeBefore = getActiveHaEndpoint(PRIMARY_URL);
    assert.ok(activeBefore);
    assert.equal(shouldReprobeHaPrimary(PRIMARY_URL, false, activeBefore.lastPrimaryProbeAtMs + 1000), false);
    assert.equal(
      shouldReprobeHaPrimary(PRIMARY_URL, false, activeBefore.lastPrimaryProbeAtMs + HA_PRIMARY_REPROBE_INTERVAL_MS),
      true,
    );

    // Manual refresh forces primary re-probe and switches sticky endpoint back to local.
    attemptedUrls.length = 0;
    const home = await client.snapshot(true);
    assert.equal(home.devices[0]?.name, "Local Lamp");
    assert.deepEqual(attemptedUrls, [PRIMARY_URL]);
    assert.equal(getActiveHaEndpointKind(PRIMARY_URL), "primary");
    assert.equal(native.activeBaseUrl, PRIMARY_URL);
  });

  it("never fails over on auth rejections, consent/origin blocks, or disabled errors, and never retries execute() on post-connect timeout", async () => {
    assert.equal(isHaFailoverEligibleError(new Error("Home Assistant authentication rejected")), false);
    assert.equal(isHaFailoverEligibleError(new Error("401 Unauthorized")), false);
    assert.equal(isHaFailoverEligibleError(new Error("未授权的网络来源：http://remote.example.com:8123")), false);
    assert.equal(isHaFailoverEligibleError(new Error("Home Assistant endpoint has not been approved")), false);
    assert.equal(isHaFailoverEligibleError(new HaBlockedRequestError(`ha:${PRIMARY_URL}`)), false);
    assert.equal(isHaFailoverEligibleError(new Error("Home Assistant connection timed out")), true);

    assert.equal(isHaPreConnectUnreachableError(new Error("Home Assistant address lookup failed")), true);
    assert.equal(isHaPreConnectUnreachableError(new Error("Home Assistant connection refused")), true);
    assert.equal(isHaPreConnectUnreachableError(new Error("Home Assistant request timed out")), false);

    const native = createMockNativeHaHarness();
    const snapshotAttempts: string[] = [];
    const executeAttempts: string[] = [];
    native.onSnapshot = async (baseUrl) => {
      snapshotAttempts.push(baseUrl);
      throw new Error("Home Assistant authentication rejected");
    };
    native.onExecute = async (baseUrl) => {
      executeAttempts.push(baseUrl);
      throw new Error("Home Assistant request timed out");
    };
    native.install();

    const client = new HomeAssistantClient(PRIMARY_URL, HA_TOKEN, undefined, REMOTE_URL);
    await assert.rejects(() => client.snapshot(false), /authentication rejected/i);
    assert.deepEqual(snapshotAttempts, [PRIMARY_URL], "auth rejection must never try remote");

    // Post-connect execute timeout must NOT retry on remote (prevents double-triggering).
    await assert.rejects(
      () => client.execute({ kind: "setLightPower", entityId: "light.living_lamp", isOn: true }, true),
      /request timed out/i,
    );
    assert.deepEqual(executeAttempts, [PRIMARY_URL], "post-connect execute timeout must not double-trigger on remote");

    // Pre-connect unreachable execute error DOES safely fail over to remote.
    executeAttempts.length = 0;
    native.onExecute = async (baseUrl) => {
      executeAttempts.push(baseUrl);
      if (baseUrl === PRIMARY_URL) throw new Error("Home Assistant address lookup failed");
      return {};
    };
    await client.execute({ kind: "setLightPower", entityId: "light.living_lamp", isOn: true }, true);
    assert.deepEqual(executeAttempts, [PRIMARY_URL, REMOTE_URL]);
    assert.equal(getActiveHaEndpointKind(PRIMARY_URL), "remote");
  });

  it("retires and drains an active remote native connection on disable/disconnect and revokes remote URL", async () => {
    const native = createMockNativeHaHarness();
    native.onSnapshot = async (baseUrl) => {
      if (baseUrl === PRIMARY_URL) throw new Error("Home Assistant connection failed");
      return makeRawHaSnapshot();
    };
    native.install();

    const client = new HomeAssistantClient(PRIMARY_URL, HA_TOKEN, undefined, REMOTE_URL);
    await client.snapshot(false);
    assert.equal(native.activeBaseUrl, REMOTE_URL);
    assert.equal(getActiveHaEndpointKind(PRIMARY_URL), "remote");

    // Primary-anchored disable retires the active remote Rust connection.
    beginHaScopeDisable(PRIMARY_URL);
    assert.equal(native.activeBaseUrl, null, "disabling primary scope must retire active remote native connection");
    assert.equal(getActiveHaEndpoint(PRIMARY_URL), null);
    await assert.rejects(() => client.snapshot(false), (err) => isHaBlockedRequestError(err));

    // Re-establish on remote and test full disconnectHomeAssistantOnHost cleanup.
    resetHaTransportGateForTests();
    await client.snapshot(false);
    assert.equal(native.activeBaseUrl, REMOTE_URL);

    const root = document.createElement("div");
    document.body.appendChild(root);
    const app = new MenuMijiaWindowsApp(root);
    app.settings.connectionMode = "homeAssistant";
    app.settings.haBaseURL = PRIMARY_URL;
    app.settings.haRemoteURL = REMOTE_URL;
    app.settings.haToken = HA_TOKEN;

    native.serviceEndpointCalls.length = 0;
    await disconnectHomeAssistantOnHost(app);
    assert.equal(app.settings.haRemoteURL, "");
    assert.equal(app.settings.haToken, "");
    assert.equal(native.activeBaseUrl, null);
    assert.equal(getActiveHaEndpoint(PRIMARY_URL), null);
    assert.ok(
      native.serviceEndpointCalls.some((args) => args.haUrl === "" && !args.haRemoteUrl),
      "disconnect must revoke authorized origins via empty set_service_endpoints",
    );
    app.dispose();
  });

  it("routes dual-source snapshot, sensor history, and camera proxy through the active remote endpoint", async () => {
    const native = createMockNativeHaHarness();
    native.onSnapshot = async (baseUrl) => {
      if (baseUrl === PRIMARY_URL) throw new Error("Home Assistant connection timed out");
      return makeRawHaSnapshot("Dual Source Lamp");
    };
    native.install();

    // Dual-source snapshot fails over to remote.
    const dualRes = await fetchHASnapshotWithIdentities(PRIMARY_URL, HA_TOKEN, undefined, false, REMOTE_URL);
    assert.equal(dualRes.home.devices[0]?.name, "Dual Source Lamp");
    assert.equal(getActiveHaEndpointKind(PRIMARY_URL), "remote");

    // Sensor history acquires lease on primary but sends HTTP request to active remote URL.
    const seenRequests: HttpRequest[] = [];
    const mockTransport = async (req: HttpRequest): Promise<HttpResponse> => {
      seenRequests.push(req);
      return {
        status: 200,
        headers: {},
        body: JSON.stringify([
          [{ entity_id: "sensor.temp", state: "23.5", last_changed: new Date().toISOString(), attributes: { device_class: "temperature", unit_of_measurement: "°C" } }],
        ]),
      };
    };
    const samples = await fetchHomeAssistantSensorHistory({
      baseURL: PRIMARY_URL,
      token: HA_TOKEN,
      transport: mockTransport,
      entityIds: ["sensor.temp"],
      window: "24h",
    });
    assert.equal(samples.length, 1);
    assert.ok(seenRequests[0]?.url.startsWith(`${REMOTE_URL}/api/history/period/`));
    assert.equal(seenRequests[0]?.haConnection?.baseUrl, REMOTE_URL);

    // Camera URL validation accepts haRemoteURL, and proxy/stream routing uses active remote endpoint.
    const verdict = evaluateCustomCameraStreamUrl(`${REMOTE_URL}/api/camera_proxy_stream/camera.porch`, {
      haBaseURL: PRIMARY_URL,
      haRemoteURL: REMOTE_URL,
      haEnabled: true,
    });
    assert.deepEqual(verdict, {
      playable: true,
      route: "haProxy",
      normalizedUrl: `${REMOTE_URL}/api/camera_proxy_stream/camera.porch`,
    });

    const root = document.createElement("div");
    document.body.appendChild(root);
    const app = new MenuMijiaWindowsApp(root);
    app.settings.connectionMode = "homeAssistant";
    app.settings.haBaseURL = PRIMARY_URL;
    app.settings.haRemoteURL = REMOTE_URL;
    app.settings.haToken = HA_TOKEN;
    const camDev: SmartDevice = {
      id: "ha:camera.porch",
      name: "Porch",
      roomId: "entry",
      roomName: "Entry",
      model: "ha.camera",
      isOnline: true,
      kind: {
        kind: "camera",
        entityId: "camera.porch",
        isOn: true,
        nightShot: "Auto",
        availableNightShots: ["Auto"],
        motionDetectionEntityId: null,
        isMotionDetectionOn: null,
        streamEntityId: "camera.porch",
        supportsLiveView: true,
      },
    };
    assert.equal(
      app.cameraLive.resolveHaCameraStreamUrl(camDev),
      `${REMOTE_URL}/api/camera_proxy_stream/camera.porch`,
    );
    app.dispose();
  });

  it("persists optional haRemoteURL with backward compatibility, supports Settings UI draft/warning, surfaces active endpoint, and redacts remote URL from diagnostics", () => {
    // 1. Legacy settings without haRemoteURL load cleanly with empty default.
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({ connectionMode: "homeAssistant", haBaseURL: PRIMARY_URL }),
    );
    const loaded = loadSettings();
    assert.equal(loaded.settings.haBaseURL, PRIMARY_URL);
    assert.equal(loaded.settings.haRemoteURL, "");
    assert.equal(effectiveHaRemoteURL(PRIMARY_URL, PRIMARY_URL), null, "identical remote URL is ignored");
    assert.equal(effectiveHaRemoteURL(PRIMARY_URL, REMOTE_URL), REMOTE_URL);

    // 2. Settings UI renders #settings-ha-remote-url, tracks unsaved drafts, preserves draft, and shows plaintext warning.
    const root = document.createElement("div");
    document.body.appendChild(root);
    const app = new MenuMijiaWindowsApp(root);
    app.settings.connectionMode = "homeAssistant";
    app.settings.haBaseURL = PRIMARY_URL;
    app.settings.haRemoteURL = "";
    app.settings.haToken = HA_TOKEN;
    app.activeSheet = "settings";
    app.settingsTab = "connection";
    app.render();

    const remoteInput = root.querySelector<HTMLInputElement>("#settings-ha-remote-url");
    assert.ok(remoteInput, "Settings should render #settings-ha-remote-url");
    assert.equal(hasUnsavedSettingsChanges(app), false);
    assert.equal(hasUnsavedSettingsDraft(app), false);

    remoteInput.value = "http://remote-plain.example.com:8123";
    remoteInput.dispatchEvent(new Event("input", { bubbles: true }));
    assert.equal(hasUnsavedSettingsChanges(app), true);
    assert.equal(hasUnsavedSettingsDraft(app), true);
    const remoteWarn = root.querySelector<HTMLElement>("[data-ha-remote-plaintext-warning]");
    assert.ok(remoteWarn && !remoteWarn.hidden, "non-local plain HTTP remote URL should show plaintext warning");

    const draft = captureSettingsDraft(root);
    app.render();
    restoreSettingsDraft(root, draft);
    assert.equal(
      root.querySelector<HTMLInputElement>("#settings-ha-remote-url")?.value,
      "http://remote-plain.example.com:8123",
    );

    // 3. Connection status and diagnostics surface active endpoint and redact haRemoteURL.
    app.settings.interfaceLanguage = "en";
    app.settings.haRemoteURL = REMOTE_URL;
    setActiveHaEndpoint(PRIMARY_URL, REMOTE_URL, "remote");
    const status = resolveConnectionStatus(app);
    const haSource = status.sources.find((s) => s.id === "ha");
    assert.ok(haSource?.statusText.includes("Remote"), `expected Remote in HA source statusText, got: ${haSource?.statusText}`);

    appDiagnosticsLog.record({
      summary: `Failed connecting to ${REMOTE_URL}/api/websocket`,
      category: "homeAssistant",
      forbiddenLiterals: [PRIMARY_URL, REMOTE_URL, HA_TOKEN],
    });
    const diag = buildDiagnosticsSummaryForHost(app);
    assert.ok(diag.includes("connected (remote)"), `expected connected (remote) in diagnostics:\n${diag}`);
    assert.equal(diag.includes(REMOTE_URL), false, "haRemoteURL must be redacted from diagnostics");
    assert.equal(diag.includes("ha-secret-home.example.com"), false, "remote hostname must not leak into diagnostics");

    app.dispose();
  });

  it("probes primary out-of-band without tearing down remote or racing with concurrent execute() / history, and switches back promptly after network-change re-probe", async () => {
    const native = createMockNativeHaHarness();
    let primaryReachable = false;
    let releaseProbe: (() => void) | null = null;
    const probeStarted = new Promise<void>((resolve) => {
      native.onProbe = async () => {
        resolve();
        await new Promise<void>((done) => {
          releaseProbe = done;
        });
        if (!primaryReachable) {
          throw new Error("Home Assistant connection timed out");
        }
      };
    });
    native.onSnapshot = async (baseUrl) => {
      if (baseUrl === PRIMARY_URL && !primaryReachable) {
        throw new Error("Home Assistant connection timed out");
      }
      return makeRawHaSnapshot(baseUrl === PRIMARY_URL ? "Local Lamp" : "Remote Lamp");
    };
    const executedOn: string[] = [];
    native.onExecute = async (baseUrl) => {
      executedOn.push(baseUrl);
      return {};
    };
    native.install();

    const client = new HomeAssistantClient(PRIMARY_URL, HA_TOKEN, undefined, REMOTE_URL);
    await client.snapshot(false);
    assert.equal(getActiveHaEndpointKind(PRIMARY_URL), "remote");
    assert.equal(native.activeBaseUrl, REMOTE_URL);
    const remoteGeneration = native.activeGeneration;
    const setConnectionCountBeforeProbe = native.setConnectionCalls.length;

    // Schedule an immediate primary re-probe (simulating 5-min timer or menumijia:network-changed).
    requestHaPrimaryReprobe(PRIMARY_URL);
    assert.equal(shouldReprobeHaPrimary(PRIMARY_URL, false), true);

    // Start background snapshot while primary is still unreachable.
    const snapshotPromise = client.snapshot(false);
    await probeStarted;

    // While the out-of-band primary probe is in flight:
    // 1. ha_set_connection MUST NOT have been called (no camera proxy shutdown, no remote WS teardown).
    assert.equal(native.setConnectionCalls.length, setConnectionCountBeforeProbe);
    assert.equal(native.activeBaseUrl, REMOTE_URL);
    assert.equal(native.activeGeneration, remoteGeneration);

    // 2. Concurrent execute() on remote succeeds without bumping generation or aborting snapshot().
    await client.execute({ kind: "setLightPower", entityId: "light.living_lamp", isOn: true }, true);
    assert.deepEqual(executedOn, [REMOTE_URL]);

    // 3. Concurrent sensor history (which does not pass endpointURL) routes to remote, NOT primary.
    const historyRequests: HttpRequest[] = [];
    const samples = await fetchHomeAssistantSensorHistory({
      baseURL: PRIMARY_URL,
      token: HA_TOKEN,
      transport: async (req) => {
        historyRequests.push(req);
        return {
          status: 200,
          headers: {},
          body: JSON.stringify([
            [{ entity_id: "sensor.temp", state: "22.0", last_changed: new Date().toISOString(), attributes: { device_class: "temperature", unit_of_measurement: "°C" } }],
          ]),
        };
      },
      entityIds: ["sensor.temp"],
      window: "24h",
    });
    assert.equal(samples.length, 1);
    assert.equal(historyRequests[0]?.haConnection?.baseUrl, REMOTE_URL);

    // Let the unreachable primary probe finish; snapshot() falls straight through to remote without ha_set_connection.
    releaseProbe!();
    const remoteHome = await snapshotPromise;
    assert.equal(remoteHome.devices[0]?.name, "Remote Lamp");
    assert.equal(native.setConnectionCalls.length, setConnectionCountBeforeProbe);
    assert.equal(native.activeGeneration, remoteGeneration);
    assert.equal(native.probeCalls.length, 1);
    assert.equal(native.probeCalls[0]?.baseUrl, PRIMARY_URL);

    // Now primary LAN becomes reachable and network-changed schedules a re-probe.
    primaryReachable = true;
    native.onProbe = async () => undefined;
    requestHaPrimaryReprobe(PRIMARY_URL);
    const localHome = await client.snapshot(false);
    assert.equal(localHome.devices[0]?.name, "Local Lamp");
    assert.equal(getActiveHaEndpointKind(PRIMARY_URL), "primary");
    assert.equal(native.activeBaseUrl, PRIMARY_URL);
  });

  it("rejects malformed haRemoteURL before persisting in Settings and clears declined remote URL without breaking primary or re-prompting on restart", async () => {
    const native = createMockNativeHaHarness();
    native.onSetServiceEndpoints = async (args) => {
      if (args.haRemoteUrl === "http://remote-declined.example.com:8123") {
        throw new Error("远程备用地址未授权：http://remote-declined.example.com:8123");
      }
      return null;
    };
    native.install();

    const root = document.createElement("div");
    document.body.appendChild(root);
    const app = new MenuMijiaWindowsApp(root);
    app.settings.connectionMode = "homeAssistant";
    app.settings.haBaseURL = PRIMARY_URL;
    app.settings.haRemoteURL = "";
    app.settings.haToken = HA_TOKEN;
    app.activeSheet = "settings";
    app.settingsTab = "connection";
    app.render();

    // 1. Malformed remote URL is rejected before persisting; Settings stays open and primary is untouched.
    const remoteInput = root.querySelector<HTMLInputElement>("#settings-ha-remote-url");
    const saveBtn = root.querySelector<HTMLButtonElement>("#btn-save-settings");
    assert.ok(remoteInput && saveBtn);
    remoteInput.value = "http://[::1";
    saveBtn.click();
    assert.equal(app.settings.haRemoteURL, "", "malformed remote URL must not be persisted");
    assert.equal(app.activeSheet, "settings", "Settings sheet should stay open so user can fix invalid URL");
    assert.equal(app.replyBanner?.isError, true);
    assert.equal(app.haConnectionError, null, "malformed optional remote URL must not set haConnectionError");

    // 2. User-declined remote URL shows non-blocking error, keeps primary healthy, clears persisted haRemoteURL,
    //    and never re-prompts set_service_endpoints with the declined remote on subsequent launch.
    native.serviceEndpointCalls.length = 0;
    const remoteInputAfterRender = root.querySelector<HTMLInputElement>("#settings-ha-remote-url");
    const saveBtnAfterRender = root.querySelector<HTMLButtonElement>("#btn-save-settings");
    assert.ok(remoteInputAfterRender && saveBtnAfterRender);
    remoteInputAfterRender.value = "http://remote-declined.example.com:8123";
    saveBtnAfterRender.click();
    await app.endpointSubmission;
    assert.equal(app.replyBanner?.isError, true);
    assert.ok(app.replyBanner?.text.includes("远程备用地址未授权：http://remote-declined.example.com:8123"));
    assert.equal(app.haConnectionError, null, "declined optional remote URL must not break primary connectivity");
    assert.equal(app.settings.haRemoteURL, "", "declined remote URL must be cleared so it does not re-prompt on launch");
    assert.equal(loadSettings().settings.haRemoteURL, "", "cleared remote URL must be persisted to storage");

    // Simulate next app launch: persisted settings no longer contain the declined remote URL.
    app.dispose();
    native.serviceEndpointCalls.length = 0;
    const root2 = document.createElement("div");
    document.body.appendChild(root2);
    const app2 = new MenuMijiaWindowsApp(root2);
    assert.equal(app2.settings.haRemoteURL, "");
    assert.equal(
      native.serviceEndpointCalls.some((args) => Boolean(args.haRemoteUrl)),
      false,
      "subsequent app launch must not re-prompt MessageBoxW for a declined remote URL",
    );
    app2.dispose();
  });
});
