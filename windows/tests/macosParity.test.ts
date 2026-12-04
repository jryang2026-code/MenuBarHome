import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { setLanguage } from "../src/core/i18n.js";
import type { SmartDevice } from "../src/core/models.js";
import { serializeMiSession } from "../src/core/secureStore.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { openSettingsSheet, saveSettings } from "../src/ui/appLifecycle.js";
import { patchCloudPresentation } from "../src/ui/cloudRefresh.js";
import { DEFAULT_PANEL_THEME, PANEL_THEMES, normalizePanelTheme } from "../src/ui/panelTheme.js";
import { syncSlidingTabIndicators } from "../src/ui/reconciler.js";
import { loadSettings, writeSettingsForStorage } from "../src/ui/settings.js";
import { getSettingsTabSpec, normalizeSettingsTab, resolveSettingsAnchorTab } from "../src/ui/settingsViews.js";
import { assertMissing } from "./dom.js";
import { closeTestWindow, element, mountTestWindow } from "./uiHarness.js";

let dom: Window;
let app: MenuMijiaWindowsApp | null = null;

function seedSettings(overrides: Record<string, unknown> = {}): void {
  localStorage.setItem(
    STORAGE_KEY,
    JSON.stringify({
      connectionMode: "demo",
      hasCompletedOnboarding: true,
      autoCheckUpdates: false,
      ...overrides,
    }),
  );
}

function activeLight(id: string, name: string): SmartDevice {
  return {
    id,
    name,
    roomId: "room_living",
    roomName: "客厅",
    model: "yeelink.light.ceiling22",
    isOnline: true,
    kind: {
      kind: "light",
      entityId: id,
      isOn: true,
      brightnessPercent: 80,
      colorTempKelvin: 4000,
      minKelvin: 2700,
      maxKelvin: 6500,
      currentEffect: null,
      availableEffects: [],
    },
  };
}

function activeVacuum(id: string, name: string): SmartDevice {
  return {
    id,
    name,
    roomId: "room_living",
    roomName: "客厅",
    model: "roborock.vacuum.a15",
    isOnline: true,
    kind: {
      kind: "vacuum",
      entityId: id,
      status: "cleaning",
      battery: 90,
      modeEntityId: null,
      currentMode: null,
      availableModes: [],
    },
  };
}

describe("macOS v1.4.0 UI parity, 5-tab Settings sidebar & standalone window routing", () => {
  beforeEach(() => {
    dom = mountTestWindow();
    setLanguage("zh-Hans");
  });

  afterEach(async () => {
    app?.dispose();
    app = null;
    const win = window as unknown as Record<string, unknown>;
    delete win.__MENUMIJIA_WINDOW_MODE__;
    delete win.__MENUMIJIA_SETTINGS_TAB__;
    setLanguage("zh-Hans");
    await closeTestWindow(dom);
  });

  it("converges panelTheme to 'classic' and normalizes legacy 'fluent' values", () => {
    assert.deepEqual(PANEL_THEMES, ["classic"]);
    assert.equal(DEFAULT_PANEL_THEME, "classic");
    assert.equal(normalizePanelTheme(undefined), "classic");
    assert.equal(normalizePanelTheme("invalid"), "classic");
    assert.equal(normalizePanelTheme("fluent"), "classic");
    assert.equal(loadSettings().settings.panelTheme, "classic");
  });

  it("renders macOS Classic main panel header, All-Off stack, spotlight bar without mic, 快捷 capsule + 3 room tools, and 2 footer actions", () => {
    seedSettings();
    app = new MenuMijiaWindowsApp(element("#app"));

    const popover = element("#app > .cc-popover");
    assert.equal(popover.classList.contains("is-unified-popover"), true);
    assert.ok(element(".cc-header .cc-home-emblem.is-active"));

    const homeMenu = element("#btn-home-menu");
    const homeMenuChildren = [...homeMenu.children];
    assert.equal(homeMenuChildren[0]?.classList.contains("cc-home-caret"), true);
    assert.equal(homeMenuChildren[1]?.classList.contains("cc-home-title"), true);

    assert.ok(element(".cc-header .cc-mode-pill.is-demo"));
    assertMissing(document.querySelector(".cc-header .cc-env-strip"));
    assert.match(element(".cc-header .cc-subtitle").textContent ?? "", /^\d+ 台开启/);

    const allOffBtn = element("#btn-all-off");
    assert.equal(allOffBtn.textContent?.trim(), "全关 3 台");
    assert.equal(element(".cc-all-off-caption").textContent?.trim(), "保留 2 台开启（含插座）");

    // When only non-plug active devices (e.g. cleaning vacuum) are retained, omit "（含插座）".
    app.devices = [activeLight("l1", "客厅主灯"), activeVacuum("v1", "扫地机器人")];
    app.render();
    assert.equal(element("#btn-all-off").textContent?.trim(), "全关 1 台");
    assert.equal(element(".cc-all-off-caption").textContent?.trim(), "保留 1 台开启");

    // Non-demo active home hides the header demo badge.
    app.settings.connectionMode = "xiaomiCloud";
    app.render();
    assertMissing(document.querySelector(".cc-header .cc-mode-pill"));

    // Spotlight search input lives inside .cc-spotlight-bar; voice mic and Fluent extras are omitted.
    assert.ok(element(".cc-spotlight-bar #command-input"));
    assertMissing(document.querySelector("#btn-mic"));
    assertMissing(document.querySelector("#btn-toggle-assistant"));
    assertMissing(document.querySelector("#btn-hide-panel"));

    // Room bar keeps the 3 right tools (reorder, active grid toggle, offline toggle) in macOS
    // order, plus the W2A-9b 快捷 capsule that folds the quick strip and For You cards.
    const toolIds = [...document.querySelectorAll<HTMLElement>(".cc-room-tools > button")].map((b) => b.id);
    assert.deepEqual(toolIds, ["btn-quick-drawer-toggle", "btn-room-order-editor", "btn-toggle-grid", "btn-toggle-hide-offline"]);
    assert.equal(element("#btn-toggle-grid").classList.contains("is-active"), true);

    // Classic footer has 2 icon buttons (refresh, settings); quit lives in the tray menu and Settings.
    assertMissing(document.querySelector("#btn-toggle-appearance"));
    const footerIcons = [...document.querySelectorAll<HTMLElement>(".cc-footer-actions > .cc-footer-icon-btn")].map(
      (b) => b.id,
    );
    assert.deepEqual(footerIcons, ["btn-refresh", "btn-settings"]);
  });

  it("renders 4-category Settings sidebar, normalizes legacy 'system'/'assistant' tabs, and routes anchors to safety/about", () => {
    assert.equal(normalizeSettingsTab("system"), "safety");
    assert.equal(normalizeSettingsTab("assistant"), "general");
    assert.equal(normalizeSettingsTab("unknown"), "general");
    assert.equal(getSettingsTabSpec("safety").title, "安全与提醒");
    assert.equal(getSettingsTabSpec("about").title, "关于与诊断");

    assert.equal(resolveSettingsAnchorTab("miAccount", false), "connection");
    assert.equal(resolveSettingsAnchorTab("miCloudRegion", false), "connection");
    assert.equal(resolveSettingsAnchorTab("copyDiagnostics", false), "about");
    assert.equal(resolveSettingsAnchorTab("softwareUpdate", false), "about");
    assert.equal(resolveSettingsAnchorTab("softwareUpdate", true), "general");

    seedSettings();
    app = new MenuMijiaWindowsApp(element("#app"));
    app.openSettingsSheet("general");

    const tabIds = [...document.querySelectorAll<HTMLElement>("[data-settings-tab]")].map((b) => b.dataset.settingsTab);
    assert.deepEqual(tabIds, ["general", "connection", "safety", "about"]);
    assert.ok(document.querySelector('[data-settings-panel="about"] #btn-settings-quit'));
  });

  it("boots standalone settings window on legacy ?tab=system, skips onboarding, responds to tab events, and syncs across windows", async () => {
    const win = window as unknown as Record<string, unknown>;
    win.__MENUMIJIA_WINDOW_MODE__ = "settings";
    win.__MENUMIJIA_SETTINGS_TAB__ = "system";
    seedSettings({ hasCompletedOnboarding: false });

    app = new MenuMijiaWindowsApp(element("#app"));
    assert.equal(app.isStandaloneSettingsWindow, true);
    assert.equal(document.documentElement.classList.contains("is-settings-window"), true);
    assert.equal(app.activeSheet, "settings");
    assert.equal(app.settingsTab, "safety");
    assertMissing(document.querySelector('[data-onboarding-sheet]'));

    window.dispatchEvent(new window.CustomEvent("menumijia:select-settings-tab", { detail: { tab: "about" } }));
    assert.equal(app.settingsTab, "about");
    assert.equal(element("#settings-pane-title").textContent?.trim(), "关于与诊断");

    const invoked: Array<{ cmd: string; args?: Record<string, unknown> }> = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        metadata: { currentWindow: { label: "main" } },
        invoke: async (cmd: string, args?: Record<string, unknown>) => {
          invoked.push({ cmd, args });
          return null;
        },
      },
      configurable: true,
    });

    // Save from standalone window notifies main window with sourceLabel="settings".
    app.settings.panelHeight = "tall";
    saveSettings(app);
    assert.equal(
      invoked.some((c) => c.cmd === "notify_settings_changed" && c.args?.sourceLabel === "settings"),
      true,
    );

    // Tear down standalone settings window and test main window IPC routing & sync.
    app.dispose();
    app = null;
    delete win.__MENUMIJIA_WINDOW_MODE__;
    delete win.__MENUMIJIA_SETTINGS_TAB__;
    document.documentElement.classList.remove("is-settings-window");
    document.body.innerHTML = '<div id="app"></div>';

    invoked.length = 0;
    seedSettings({ panelTheme: "classic" });
    app = new MenuMijiaWindowsApp(element("#app"));
    assert.equal(app.isStandaloneSettingsWindow, false);
    assert.equal(element("#app").hasAttribute("data-panel-theme"), false);

    // With __TAURI_INTERNALS__.metadata present, openSettingsSheet delegates to open_settings_window.
    openSettingsSheet(app, "safety");
    assert.equal(
      invoked.some((c) => c.cmd === "open_settings_window" && c.args?.tab === "safety" && c.args?.anchor === undefined),
      true,
    );
    assert.equal(app.activeSheet, "none");

    invoked.length = 0;
    openSettingsSheet(app, "connection", "miCloudRegion");
    assert.equal(
      invoked.some(
        (c) =>
          c.cmd === "open_settings_window" &&
          c.args?.tab === "connection" &&
          c.args?.anchor === "miCloudRegion",
      ),
      true,
    );

    invoked.length = 0;
    openSettingsSheet(app, "connection", "unknownAnchor" as never);
    assert.equal(
      invoked.some(
        (c) =>
          c.cmd === "open_settings_window" &&
          c.args?.tab === "connection" &&
          c.args?.anchor === undefined,
      ),
      true,
    );

    // Cross-window sync reloads persisted localStorage changes written by standalone settings window.
    writeSettingsForStorage({ ...app.settings, panelHeight: "compact" });
    window.dispatchEvent(new window.CustomEvent("menumijia:settings-sync"));
    assert.equal(app.settings.panelHeight, "compact");
    assert.equal(app.settings.panelTheme, "classic");
    assert.equal(element("#app").hasAttribute("data-panel-theme"), false);

    // Without __TAURI_INTERNALS__.metadata (pure web / DOM test fallback), openSettingsSheet opens in-DOM.
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        invoke: async (cmd: string, args?: Record<string, unknown>) => {
          invoked.push({ cmd, args });
          return null;
        },
      },
      configurable: true,
    });
    openSettingsSheet(app, "about");
    await setImmediate();
    assert.equal(app.activeSheet, "settings");
    assert.equal(app.settingsTab, "about");
  });

  it("preserves and rehydrates CredentialVault tokens in standalone settings across cross-window sync", async () => {
    const win = window as unknown as Record<string, unknown>;
    win.__MENUMIJIA_WINDOW_MODE__ = "settings";
    const vault = new Map<string, string>([
      [
        "mi_session",
        serializeMiSession({
          userId: "99887766",
          cUserId: "",
          ssecurity: "AQIDBAUGBwgJCgsMDQ4PEA==",
          serviceToken: "live-mi-token",
          passToken: "",
          region: "cn",
        }),
      ],
      ["ha_token", "live-ha-token"],
    ]);
    const deleted: string[] = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        metadata: { currentWindow: { label: "settings" } },
        invoke: async (cmd: string, args: Record<string, unknown> = {}) => {
          const name = String(args.name ?? "");
          if (cmd === "secure_store_get") return vault.get(name) ?? null;
          if (cmd === "secure_store_set") {
            vault.set(name, String(args.value ?? ""));
            return null;
          }
          if (cmd === "secure_store_delete") {
            deleted.push(name);
            vault.delete(name);
            return null;
          }
          return null;
        },
      },
      configurable: true,
    });

    seedSettings({
      connectionMode: "homeAssistant",
      haBaseURL: "http://ha.local:8123",
    });

    app = new MenuMijiaWindowsApp(element("#app"));
    app.refreshDevices = async () => {};
    app.refreshHADevices = async () => {};
    await setImmediate();
    await setImmediate();

    assert.equal(app.settings.miSession?.userId, "99887766");
    assert.equal(app.settings.haToken, "live-ha-token");

    // Simulate main window writing stripped localStorage & emitting cross-window sync.
    writeSettingsForStorage({ ...app.settings, panelOpacity: 0.88 });
    window.dispatchEvent(new window.CustomEvent("menumijia:settings-sync"));
    await setImmediate();
    await setImmediate();

    // Toggling an unrelated preference in standalone Settings must not wipe vault credentials.
    app.settings.panelHeight = "tall";
    saveSettings(app);
    await setImmediate();
    await setImmediate();

    assert.equal(deleted.length, 0);
    assert.ok(vault.get("mi_session")?.includes("99887766"));
    assert.equal(vault.get("ha_token"), "live-ha-token");
    assert.equal(app.settings.miSession?.userId, "99887766");
    assert.equal(app.settings.haToken, "live-ha-token");
  });

  it("guards native close requests in standalone settings via menumijia:request-close-settings", async () => {
    const win = window as unknown as Record<string, unknown>;
    win.__MENUMIJIA_WINDOW_MODE__ = "settings";
    const invoked: string[] = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        metadata: { currentWindow: { label: "settings" } },
        invoke: async (cmd: string) => {
          invoked.push(cmd);
          return null;
        },
      },
      configurable: true,
    });
    seedSettings();
    app = new MenuMijiaWindowsApp(element("#app"));

    // Clean close request closes the native window immediately.
    window.dispatchEvent(new window.CustomEvent("menumijia:request-close-settings"));
    assert.equal(invoked.includes("close_settings_window"), true);

    // Dirty edits intercept native close and surface #settings-unsaved-confirm instead.
    invoked.length = 0;
    element('[data-settings-tab="connection"]').click();
    const haInput = element<HTMLInputElement>("#settings-ha-url");
    haInput.value = "http://dirty.local:8123";
    haInput.dispatchEvent(new window.Event("input", { bubbles: true }));

    window.dispatchEvent(new window.CustomEvent("menumijia:request-close-settings"));
    assert.equal(invoked.includes("close_settings_window"), false);
    assert.equal(element("#settings-unsaved-confirm").hidden, false);

    // Discarding closes the native window cleanly.
    element("#btn-discard-settings").click();
    assert.equal(invoked.includes("close_settings_window"), true);
  });

  it("invalidates main source-bound state when standalone settings changes source identity", () => {
    seedSettings({ connectionMode: "demo" });
    app = new MenuMijiaWindowsApp(element("#app"));
    const revBefore = app.sourceRevision;
    app.lastUndoAction = {
      summary: "old",
      steps: [],
      expiresAtMs: Date.now() + 60_000,
    };

    writeSettingsForStorage({
      ...app.settings,
      connectionMode: "homeAssistant",
      haBaseURL: "https://ha.local:8123",
    });
    window.dispatchEvent(new window.CustomEvent("menumijia:settings-sync"));

    assert.equal(app.sourceRevision > revBefore, true);
    assert.equal(app.lastUndoAction, null);
  });

  it("preserves classicStatusSummaryText in .cc-subtitle after incremental patchCloudPresentation", () => {
    seedSettings({ panelTheme: "classic" });
    app = new MenuMijiaWindowsApp(element("#app"));
    app.devices = [activeLight("l1", "客厅主灯")];
    app.environmentReadings = [
      { id: "env-1", label: "温湿度计", roomName: "客厅", temperature: 24.5, humidity: 52, battery: null },
    ];
    app.render();

    const expectedSubtitle = app.classicStatusSummaryText;
    assert.equal(element(".cc-subtitle").textContent, expectedSubtitle);

    patchCloudPresentation(app);
    assert.equal(element(".cc-subtitle").textContent, expectedSubtitle);
    assert.ok(element("#btn-filter-active"));
  });

  it("toggles active-device view filter from #btn-filter-active without persisting, preserves empty state when all turn off, and exits via click/room/kind/all", () => {
    seedSettings({ panelTheme: "classic", hideOfflineDevices: false });
    app = new MenuMijiaWindowsApp(element("#app"));
    const sensorDev: SmartDevice = {
      id: "sensor.temp",
      name: "客厅温湿度计",
      roomId: "room_living",
      roomName: "客厅",
      model: "miaomiaoc.sensor",
      isOnline: true,
      kind: { kind: "sensor", temperature: 24.5, humidity: 52, battery: 90 },
    };
    const offLight: SmartDevice = {
      ...activeLight("l_off", "次卧吸顶灯"),
      roomId: "room_bed",
      roomName: "卧室",
      kind: {
        kind: "light",
        entityId: "l_off",
        isOn: false,
        brightnessPercent: null,
        colorTempKelvin: null,
        minKelvin: 2700,
        maxKelvin: 6500,
        currentEffect: null,
        availableEffects: [],
      },
    };
    const offlineOnLight: SmartDevice = {
      ...activeLight("l_offline", "离线灯"),
      isOnline: false,
    };
    app.devices = [activeLight("l1", "客厅主灯"), offLight, offlineOnLight, sensorDev];
    app.render();

    assert.equal(app.activeDeviceCount, 1);
    const btn = element<HTMLButtonElement>("#btn-filter-active");
    assert.equal(btn.getAttribute("aria-pressed"), "false");
    assert.equal(btn.classList.contains("is-active"), false);
    assert.equal(app.presentationDevices.length, 4);
    assert.equal(document.querySelectorAll("[data-tile-id]").length, 3);

    btn.click();
    assert.equal(app.listCut.kind, "active");
    const activeBtn = element<HTMLButtonElement>("#btn-filter-active");
    assert.equal(activeBtn.getAttribute("aria-pressed"), "true");
    assert.equal(activeBtn.classList.contains("is-active"), true);
    assert.deepEqual(app.presentationDevices.map((d) => d.id), ["l1"]);
    assert.deepEqual(
      [...document.querySelectorAll<HTMLElement>("[data-tile-id]")].map((el) => el.dataset.tileId),
      ["l1"],
    );
    assert.equal("listCut" in JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "{}"), false);

    // Turning off the last active device keeps `.active` selected and shows the empty state with hint.
    app.devices = [
      {
        ...activeLight("l1", "客厅主灯"),
        kind: {
          kind: "light",
          entityId: "l1",
          isOn: false,
          brightnessPercent: null,
          colorTempKelvin: null,
          minKelvin: 2700,
          maxKelvin: 6500,
          currentEffect: null,
          availableEffects: [],
        },
      },
      offLight,
      offlineOnLight,
      sensorDev,
    ];
    app.render();
    assert.equal(app.listCut.kind, "active");
    assert.equal(element("#btn-filter-active").textContent, "全屋待机");
    assert.equal(element("#btn-filter-active").getAttribute("aria-pressed"), "true");
    assert.equal(element("#empty-active-devices .cc-empty-title").textContent, "当前没有开启中的设备");
    assert.ok(element("#empty-active-devices .cc-empty-subtitle").textContent?.length);

    const currentApp = app;
    const currentCutKind = (): string => currentApp.listCut.kind;

    // Clicking the summary button again returns to "all".
    element<HTMLButtonElement>("#btn-filter-active").click();
    assert.equal(currentCutKind(), "all");
    assert.equal(app.presentationDevices.length, 4);

    // Returning via "Show All Devices" empty-state button, room, kind, and 全部 pills all exit active.
    element<HTMLButtonElement>("#btn-filter-active").click();
    assert.equal(currentCutKind(), "active");
    element<HTMLButtonElement>("#btn-show-all-devices").click();
    assert.equal(currentCutKind(), "all");

    element<HTMLButtonElement>("#btn-filter-active").click();
    element<HTMLButtonElement>('.cc-room-pill[data-room="客厅"]').click();
    assert.equal(currentCutKind(), "room");

    element<HTMLButtonElement>("#btn-filter-active").click();
    element<HTMLButtonElement>('.cc-room-pill[data-kind="light"]').click();
    assert.equal(currentCutKind(), "deviceKind");

    element<HTMLButtonElement>("#btn-filter-active").click();
    element<HTMLButtonElement>('.cc-room-pill[data-room="全部"]').click();
    assert.equal(currentCutKind(), "all");
  });

  it("highlights and expands standalone settings anchor on mount and when already open, ignoring unknown anchors", async () => {
    const win = window as unknown as Record<string, unknown>;
    win.__MENUMIJIA_WINDOW_MODE__ = "settings";
    win.__MENUMIJIA_SETTINGS_TAB__ = "connection";
    win.__MENUMIJIA_SETTINGS_ANCHOR__ = "miCloudRegion";
    seedSettings({ connectionMode: "homeAssistant" });

    try {
      app = new MenuMijiaWindowsApp(element("#app"));
      assert.equal(app.isStandaloneSettingsWindow, true);
      assert.equal(app.settingsTab, "connection");

      const regionEl = document.querySelector<HTMLElement>('[data-settings-anchor="miCloudRegion"]');
      const xiaomiDetails = document.querySelector<HTMLDetailsElement>('details[data-conn-section="xiaomiCloud"]');
      assert.equal(regionEl?.getAttribute("data-settings-highlighted"), "miCloudRegion");
      assert.equal(xiaomiDetails?.open, true);

      // Async credential hydration triggers a post-mount re-render; active highlight and expansion stay intact.
      await setImmediate();
      assert.equal(
        document.querySelector<HTMLElement>('[data-settings-anchor="miCloudRegion"]')?.getAttribute("data-settings-highlighted"),
        "miCloudRegion",
      );
      assert.equal(document.querySelector<HTMLDetailsElement>('details[data-conn-section="xiaomiCloud"]')?.open, true);

      // Already open: switches tab and highlights new anchor.
      window.dispatchEvent(
        new window.CustomEvent("menumijia:select-settings-tab", {
          detail: { tab: "about", anchor: "softwareUpdate" },
        }),
      );
      assert.equal(app.settingsTab, "about");
      assert.equal(
        document.querySelector<HTMLElement>('[data-settings-anchor="softwareUpdate"]')?.getAttribute("data-settings-highlighted"),
        "softwareUpdate",
      );
      assertMissing(document.querySelector('[data-settings-highlighted="miCloudRegion"]'));

      // Already open with anchor only (no explicit tab): resolves target tab, expands <details>, highlights anchor.
      window.dispatchEvent(
        new window.CustomEvent("menumijia:select-settings-tab", {
          detail: { tab: null, anchor: "miAccount" },
        }),
      );
      assert.equal(app.settingsTab, "connection");
      assert.equal(
        document.querySelector<HTMLElement>('[data-settings-anchor="miAccount"]')?.getAttribute("data-settings-highlighted"),
        "miAccount",
      );
      assert.equal(document.querySelector<HTMLDetailsElement>('details[data-conn-section="xiaomiCloud"]')?.open, true);

      // Unknown anchor clears highlight and falls back to normal tab switch.
      window.dispatchEvent(
        new window.CustomEvent("menumijia:select-settings-tab", {
          detail: { tab: "about", anchor: "unknownAnchor" },
        }),
      );
      assert.equal(app.settingsTab, "about");
      assertMissing(document.querySelector("[data-settings-highlighted]"));

      // Cold mount with unknown anchor behaves like normal mount without highlight.
      app.dispose();
      app = null;
      document.documentElement.classList.remove("is-settings-window");
      document.body.innerHTML = '<div id="app"></div>';
      win.__MENUMIJIA_SETTINGS_TAB__ = "safety";
      win.__MENUMIJIA_SETTINGS_ANCHOR__ = "nonExistentAnchor";

      app = new MenuMijiaWindowsApp(element("#app"));
      assert.equal(app.settingsTab, "safety");
      assertMissing(document.querySelector("[data-settings-highlighted]"));
    } finally {
      delete win.__MENUMIJIA_WINDOW_MODE__;
      delete win.__MENUMIJIA_SETTINGS_TAB__;
      delete win.__MENUMIJIA_SETTINGS_ANCHOR__;
      document.documentElement.classList.remove("is-settings-window");
    }
  });

  it("never mounts main panel chrome behind standalone settings (Mica ghosting #676) or injects horizontal tab indicator into vertical settings nav", async () => {
    const win = window as unknown as Record<string, unknown>;
    win.__MENUMIJIA_WINDOW_MODE__ = "settings";
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      value: {
        metadata: { currentWindow: { label: "settings" } },
        invoke: async (cmd: string) => {
          if (cmd === "win_theme_state") {
            return {
              windowsBuild: 26300,
              supportsSystemBackdrop: true,
              appsUseLightTheme: true,
              systemUsesLightTheme: true,
              enableTransparency: true,
              accentDark: null,
              accentLight: null,
            };
          }
          return null;
        },
      },
      configurable: true,
    });
    seedSettings({
      connectionMode: "xiaomiCloud",
      cachedXiaomiDevices: [activeLight("mi.light_1", "读书灯")],
    });

    const assertNoMainPanelDom = () => {
      assertMissing(document.querySelector(".cc-header"));
      assertMissing(document.querySelector(".cc-classic-upper-stack"));
      assertMissing(document.querySelector(".cc-assistant-section"));
      assertMissing(document.querySelector(".cc-room-bar"));
      assertMissing(document.querySelector(".cc-kind-bar"));
      assertMissing(document.querySelector(".cc-home-summary-row"));
      assertMissing(document.querySelector(".cc-scroll-area"));
      assertMissing(document.querySelector(".cc-footer"));
      assertMissing(document.querySelector("[data-tile-id]"));
    };

    try {
      app = new MenuMijiaWindowsApp(element("#app"));
      await setImmediate();

      assert.equal(app.isStandaloneSettingsWindow, true);
      assert.equal(document.documentElement.dataset.nativeBackdrop, "mica");
      assert.ok(document.querySelector(".cc-settings-sheet"));
      assertNoMainPanelDom();

      // Vertical settings nav must never receive the horizontal `.cc-tab-indicator` pill.
      const nav = element<HTMLElement>(".cc-settings-nav");
      assert.equal(nav.classList.contains("cc-settings-tabs"), false);
      syncSlidingTabIndicators(document.body, { force: true });
      assertMissing(nav.querySelector(".cc-tab-indicator"));
      assert.equal(nav.hasAttribute("data-sliding-indicator"), false);

      // Switching tabs and re-rendering keeps main panel unmounted and nav free of indicators.
      element<HTMLButtonElement>('[data-settings-tab="connection"]').click();
      app.render();
      assertNoMainPanelDom();
      assertMissing(element(".cc-settings-nav").querySelector(".cc-tab-indicator"));

      // Reopening onboarding from standalone settings and pressing Esc returns to settings cleanly.
      element<HTMLButtonElement>('[data-settings-tab="general"]').click();
      element<HTMLButtonElement>("#btn-reopen-onboarding").click();
      assert.equal(app.activeSheet, "onboarding");
      assertNoMainPanelDom();
      window.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Escape", bubbles: true }));
      assert.equal(app.activeSheet, "settings");
      assert.ok(document.querySelector(".cc-settings-sheet"));
      assertNoMainPanelDom();

      // Also verify in-panel settings sheet (non-standalone) never gets a horizontal tab indicator.
      app.dispose();
      app = null;
      delete win.__MENUMIJIA_WINDOW_MODE__;
      document.documentElement.classList.remove("is-settings-window");
      delete document.documentElement.dataset.nativeBackdrop;
      Object.defineProperty(window, "__TAURI_INTERNALS__", { value: undefined, configurable: true });
      document.body.innerHTML = '<div id="app"></div>';

      seedSettings();
      app = new MenuMijiaWindowsApp(element("#app"));
      app.openSettingsSheet("general");
      syncSlidingTabIndicators(document.body, { force: true });
      assertMissing(element(".cc-settings-nav").querySelector(".cc-tab-indicator"));
      assert.equal(element(".cc-settings-nav").hasAttribute("data-sliding-indicator"), false);

      // CSS invariant: horizontal sliding-indicator rules must not target settings nav/tabs.
      const css = readFileSync(new URL("../src/ui/styles.css", import.meta.url), "utf8");
      assert.equal(css.includes(".cc-settings-tabs"), false);
    } finally {
      delete win.__MENUMIJIA_WINDOW_MODE__;
      document.documentElement.classList.remove("is-settings-window");
      delete document.documentElement.dataset.nativeBackdrop;
    }
  });
});
