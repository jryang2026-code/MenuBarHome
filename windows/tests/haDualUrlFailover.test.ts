import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import type { Window } from "happy-dom";
import "./dom.js";
import { closeTestWindow, installCssEscape, mountTestWindow } from "./uiHarness.js";
import {
  HomeAssistantClient,
  resolveHaEndpointCandidates,
  shouldFailoverHaError,
  type HAInvoke,
  type HomeAssistantEndpointKind,
} from "../src/core/homeAssistant.js";
import { fetchHASnapshotWithIdentities } from "../src/core/dualSourceProvider.js";
import {
  HaBlockedRequestError,
  clearHaScopeLifecycle,
  haConnectionScope,
} from "../src/core/haTransportGate.js";
import { writeMiAccountSelectionMutation } from "../src/core/miAccountControl.js";
import {
  isPlainHttpRemoteEndpoint,
  normalizeOptionalHaEndpoint,
  resolveActiveHaBaseURL,
} from "../src/ui/haEndpoint.js";
import { loadSettings } from "../src/ui/settings.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { resolveConnectionStatus } from "../src/ui/connectionStatus.js";
import { buildDiagnosticsSummaryForHost } from "../src/ui/connectionsAndDiagView.js";

const SAMPLE_HA_RAW = {
  areas: [{ area_id: "a1", name: "客厅" }],
  devices: [
    {
      id: "ha-light-1",
      area_id: "a1",
      name: "客厅主灯",
      model: "yeelink.light.lamp4",
      identifiers: [["xiaomi_home", "cn_12345"]],
      connections: [],
    },
  ],
  entities: [
    { entity_id: "light.living_main", device_id: "ha-light-1", area_id: null, disabled_by: null, hidden_by: null },
  ],
  states: [
    {
      entity_id: "light.living_main",
      state: "on",
      attributes: { friendly_name: "客厅主灯", brightness: 200 },
    },
  ],
};

describe("Home Assistant Dual-URL Failover", () => {
  let activeWindow: Window | null = null;

  beforeEach(() => {
    activeWindow = mountTestWindow();
    installCssEscape();
    localStorage.clear();
  });

  afterEach(async () => {
    if (activeWindow) {
      await closeTestWindow(activeWindow);
      activeWindow = null;
    }
  });

  it("normalizes optional remote URL, deduplicates against primary, and enforces plaintext HTTP warning", () => {
    assert.equal(normalizeOptionalHaEndpoint(""), "");
    assert.equal(normalizeOptionalHaEndpoint("   "), "");
    assert.equal(normalizeOptionalHaEndpoint("https://home.example.com/"), "https://home.example.com");
    assert.equal(
      normalizeOptionalHaEndpoint("https://home.example.com/api/websocket"),
      "https://home.example.com",
    );

    assert.deepEqual(
      resolveHaEndpointCandidates("http://192.168.1.20:8123/", "http://192.168.1.20:8123"),
      [{ kind: "primary", url: "http://192.168.1.20:8123" }],
    );
    assert.deepEqual(
      resolveHaEndpointCandidates("http://192.168.1.20:8123", "https://home.example.com/"),
      [
        { kind: "primary", url: "http://192.168.1.20:8123" },
        { kind: "remote", url: "https://home.example.com" },
      ],
    );

    assert.equal(isPlainHttpRemoteEndpoint("https://home.example.com"), false);
    assert.equal(isPlainHttpRemoteEndpoint("http://192.168.1.20:8123"), false);
    assert.equal(isPlainHttpRemoteEndpoint("http://home.example.com:8123"), true);

    assert.equal(
      resolveActiveHaBaseURL("http://192.168.1.20:8123", "https://home.example.com", "https://home.example.com"),
      "https://home.example.com",
    );
    assert.equal(
      resolveActiveHaBaseURL("", "https://home.example.com", "https://home.example.com"),
      "",
    );
  });

  it("fails over automatically from unreachable primary to remote URL and retries primary first on next call", async () => {
    const calls: string[] = [];
    const changes: Array<{ url: string; kind: HomeAssistantEndpointKind }> = [];
    let primaryReachable = false;

    const invoke: HAInvoke = async <T>(cmd: string, args: Record<string, unknown>): Promise<T> => {
      assert.equal(cmd, "ha_snapshot");
      const baseUrl = String(args.baseUrl ?? "");
      calls.push(baseUrl);
      if (baseUrl === "http://192.168.1.20:8123" && !primaryReachable) {
        throw new Error("ECONNREFUSED local LAN unreachable");
      }
      return SAMPLE_HA_RAW as unknown as T;
    };

    const client = new HomeAssistantClient("http://192.168.1.20:8123", "shared-token", invoke, {
      remoteBaseURL: "https://home.example.com",
      primaryTimeoutMs: 200,
      onActiveEndpointChange: (url, kind) => changes.push({ url, kind }),
    });

    const home1 = await client.snapshot();
    assert.equal(home1.devices.length, 1);
    assert.deepEqual(calls, ["http://192.168.1.20:8123", "https://home.example.com"]);
    assert.equal(client.currentBaseURL, "https://home.example.com");
    assert.equal(client.currentEndpointKind, "remote");
    assert.deepEqual(changes.at(-1), { url: "https://home.example.com", kind: "remote" });

    // When returning to home Wi-Fi, next snapshot retries primary first and recovers to local.
    primaryReachable = true;
    const home2 = await client.snapshot();
    assert.equal(home2.devices.length, 1);
    assert.deepEqual(calls, [
      "http://192.168.1.20:8123",
      "https://home.example.com",
      "http://192.168.1.20:8123",
    ]);
    assert.equal(client.currentBaseURL, "http://192.168.1.20:8123");
    assert.equal(client.currentEndpointKind, "primary");
  });

  it("fails over quickly when primary hangs past primaryTimeoutMs and supports execute + dual-source fetch", async () => {
    const calls: Array<{ cmd: string; baseUrl: string }> = [];
    const invoke: HAInvoke = async <T>(cmd: string, args: Record<string, unknown>): Promise<T> => {
      const baseUrl = String(args.baseUrl ?? "");
      calls.push({ cmd, baseUrl });
      if (baseUrl === "http://192.168.1.20:8123") {
        await new Promise((resolve) => setTimeout(resolve, 250));
      }
      return (cmd === "ha_snapshot" ? SAMPLE_HA_RAW : undefined) as unknown as T;
    };

    const dualRes = await fetchHASnapshotWithIdentities(
      "http://192.168.1.20:8123",
      "shared-token",
      invoke,
      false,
      {
        remoteBaseURL: "https://home.example.com",
        primaryTimeoutMs: 30,
      },
    );
    assert.equal(dualRes.activeBaseURL, "https://home.example.com");
    assert.equal(dualRes.activeEndpointKind, "remote");
    assert.equal(dualRes.home.devices.length, 1);

    const client = new HomeAssistantClient("http://192.168.1.20:8123", "shared-token", invoke, {
      remoteBaseURL: "https://home.example.com",
      primaryTimeoutMs: 30,
    });
    await client.execute({ kind: "setSwitch", entityId: "switch.desk", isOn: true });
    assert.equal(client.currentEndpointKind, "remote");
    assert.ok(calls.some((c) => c.cmd === "ha_execute" && c.baseUrl === "https://home.example.com"));
  });

  it("does not fail over on authentication rejection, unapproved plaintext HTTP, or disabled primary scope", async () => {
    assert.equal(shouldFailoverHaError(new Error("Home Assistant authentication rejected (401)")), false);
    assert.equal(shouldFailoverHaError(new Error("Home Assistant endpoint has not been approved")), false);
    assert.equal(shouldFailoverHaError(new Error("未授权的网络来源")), false);
    assert.equal(shouldFailoverHaError(new HaBlockedRequestError("ha:http://192.168.1.20:8123")), false);
    assert.equal(shouldFailoverHaError(new Error("tcp connect timeout")), true);

    const calls: string[] = [];
    const authFailInvoke: HAInvoke = async (_cmd, args) => {
      calls.push(String(args.baseUrl ?? ""));
      throw new Error("Home Assistant authentication rejected");
    };
    const client = new HomeAssistantClient("http://192.168.1.20:8123", "bad-token", authFailInvoke, {
      remoteBaseURL: "https://home.example.com",
    });
    await assert.rejects(() => client.snapshot(), /authentication rejected/i);
    assert.deepEqual(calls, ["http://192.168.1.20:8123"]);

    // Disabled primary scope must block failover as well.
    const primaryScope = haConnectionScope("http://192.168.1.20:8123")!;
    writeMiAccountSelectionMutation({
      mutate: (prev) => ({ ...prev, disabledHaScopes: [primaryScope] }),
    });
    try {
      const disabledCalls: string[] = [];
      const disabledClient = new HomeAssistantClient(
        "http://192.168.1.20:8123",
        "token",
        async (_cmd, args) => {
          disabledCalls.push(String(args.baseUrl ?? ""));
          return SAMPLE_HA_RAW as never;
        },
        { remoteBaseURL: "https://home.example.com" },
      );
      await assert.rejects(() => disabledClient.snapshot(), HaBlockedRequestError);
      assert.deepEqual(disabledCalls, []);
    } finally {
      writeMiAccountSelectionMutation({
        mutate: (prev) => ({ ...prev, disabledHaScopes: [] }),
      });
      clearHaScopeLifecycle("http://192.168.1.20:8123");
    }
  });

  it("preserves backward compatibility in loadSettings, renders Settings remote URL with plaintext warning, and reports local/remote in status & diagnostics", async () => {
    // Legacy single-URL persisted settings without haRemoteURL load cleanly.
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "homeAssistant",
        hasCompletedOnboarding: true,
        haBaseURL: "http://192.168.1.20:8123",
        interfaceLanguage: "en",
      }),
    );
    const loaded = loadSettings();
    assert.equal(loaded.settings.haBaseURL, "http://192.168.1.20:8123");
    assert.equal(loaded.settings.haRemoteURL, "");

    const endpointCalls: Array<Record<string, unknown>> = [];
    window.__TAURI_INTERNALS__ = {
      invoke: async <T>(cmd: string, args: Record<string, unknown> = {}): Promise<T> => {
        if (cmd === "set_service_endpoints") endpointCalls.push(args);
        return null as unknown as T;
      },
    };

    const app = new MenuMijiaWindowsApp(document.getElementById("app")!);
    app.settings.haToken = "valid-token";
    app.activeSheet = "settings";
    app.settingsTab = "connection";
    app.render();

    const remoteInput = document.querySelector<HTMLInputElement>("#settings-ha-remote-url");
    const remoteWarn = document.querySelector<HTMLElement>("[data-ha-remote-plaintext-warning]");
    assert.ok(remoteInput, "Settings must render the optional Remote / Fallback URL input");
    assert.ok(remoteWarn, "Settings must render the remote plaintext HTTP warning element");
    assert.equal(remoteWarn.hidden, true);

    // Typing a public plaintext HTTP remote URL reveals the warning immediately.
    remoteInput.value = "http://home.example.com:8123";
    remoteInput.dispatchEvent(new Event("input", { bubbles: true }));
    assert.equal(remoteWarn.hidden, false);

    // Switching to HTTPS hides the warning; saving persists and submits haRemoteUrl to Rust.
    remoteInput.value = "https://home.example.com/";
    remoteInput.dispatchEvent(new Event("input", { bubbles: true }));
    assert.equal(remoteWarn.hidden, true);

    const saveBtn = document.querySelector<HTMLButtonElement>("#btn-save-settings");
    assert.ok(saveBtn);
    saveBtn.click();

    assert.equal(app.settings.haRemoteURL, "https://home.example.com");
    assert.ok(
      endpointCalls.some(
        (call) =>
          call.haUrl === "http://192.168.1.20:8123" &&
          call.haRemoteUrl === "https://home.example.com",
      ),
      "submitServiceEndpoints must pass haRemoteUrl to set_service_endpoints",
    );

    // Connection status & diagnostics reflect active endpoint (remote vs local) without leaking the URL.
    app.activeHaBaseURL = "https://home.example.com";
    app.activeHaEndpointKind = "remote";
    app.haConnectionError = null;
    app.isSyncingCloud = false;

    const status = resolveConnectionStatus(app);
    const haSource = status.sources.find((s) => s.id === "ha");
    assert.ok(haSource);
    assert.match(haSource.statusText, /Remote/i);

    const diagRemote = buildDiagnosticsSummaryForHost(app);
    assert.match(diagRemote, /Home Assistant \(connected \(remote\)\)/);
    assert.equal(diagRemote.includes("home.example.com"), false, "diagnostics must redact remote URL");

    app.activeHaBaseURL = "http://192.168.1.20:8123";
    app.activeHaEndpointKind = "primary";
    const diagLocal = buildDiagnosticsSummaryForHost(app);
    assert.match(diagLocal, /Home Assistant \(connected \(local\)\)/);

    app.dispose();
  });
});
