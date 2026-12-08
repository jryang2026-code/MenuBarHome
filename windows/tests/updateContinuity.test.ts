import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  UPDATE_RELEASES_URL,
  UPDATE_RETRY_COOLDOWN_MS,
  UPDATE_STORAGE_KEY,
  parseLatestRelease,
  parseUpdateState,
  serializeUpdateState,
} from "../src/core/updateChecker.js";
import { startTimerLoop } from "../src/ui/appLifecycle.js";
import { FakeLifecycleScheduler } from "./helpers/fixtures.js";
import { clickElement, closeTestWindow, flushAsync, mountTestWindow, startDemoApp } from "./uiHarness.js";

const VERSION = "9.9.9";
const RELEASE_PAGE = "https://github.com/jryang2026-code/MenuBarHome/releases/tag/v9.9.9";
const releaseBody = JSON.stringify({
  tag_name: "v9.9.9",
  html_url: RELEASE_PAGE,
  assets: [
    { name: "MenuBarHome-9.9.9.update.json" },
    { name: "MenuBarHome-9.9.9-windows-x64-setup.exe", size: 10 },
    { name: "MenuBarHome-9.9.9-windows-x64.msi", size: 20 },
  ],
});

describe("Windows update continuity", () => {
  it("keeps a cached release through an offline automatic check, then recovers on the same day", async () => {
    const dom = mountTestWindow();
    const realNow = Date.now;
    const start = new Date(2026, 11, 8, 10, 0).getTime();
    const scheduler = new FakeLifecycleScheduler(start);
    Date.now = () => scheduler.now();
    let calls = 0;
    let online = false;
    Object.defineProperty(window.navigator, "onLine", { get: () => online, configurable: true });
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      configurable: true,
      value: { invoke: async (cmd: string, args?: Record<string, unknown>) => {
        if (cmd !== "native_http") return null;
        assert.equal(args?.["url"], UPDATE_RELEASES_URL);
        calls += 1;
        if (!online) throw new Error("offline fixture");
        return { status: 200, body: releaseBody, headers: {} };
      } },
    });
    const priorSuccess = start - 24 * 60 * 60 * 1000;
    localStorage.setItem(UPDATE_STORAGE_KEY, serializeUpdateState({
      lastCheckedAtMs: priorSuccess, release: parseLatestRelease(releaseBody),
    }));
    const app = startDemoApp({ autoCheckUpdates: true, interfaceLanguage: "zh-Hans" });
    app.settings.connectionMode = "homeAssistant";
    app.isPanelVisible = () => false;
    startTimerLoop(app, { scheduler });
    try {
      await app.checkForAppUpdate(false);
      assert.equal(calls, 1);
      assert.equal(app.updateState.lastCheckedAtMs, priorSuccess);
      assert.equal(app.updateState.lastFailedAtMs, start);
      assert.equal(app.updateState.release?.version, VERSION);
      assert.deepEqual(parseUpdateState(localStorage.getItem(UPDATE_STORAGE_KEY)), app.updateState);

      online = true;
      window.dispatchEvent(new window.Event("online"));
      scheduler.advanceBy(UPDATE_RETRY_COOLDOWN_MS - 1);
      await flushAsync();
      assert.equal(calls, 1, "network recovery does not ignore the cooldown");
      scheduler.advanceBy(1);
      await flushAsync();
      assert.equal(calls, 2, "a restored connection is checked the same day");
      assert.equal(app.updateState.lastCheckedAtMs, scheduler.now());
      assert.equal(app.updateState.lastFailedAtMs, undefined);

      await app.checkForAppUpdate(false);
      assert.equal(calls, 2, "successful checks still consume the daily limit");
    } finally {
      app.dispose();
      Date.now = realNow;
      await closeTestWindow(dom);
    }
  });

  it("passes both installer formats to native and shows manual download for an unknown installation", async () => {
    const dom = mountTestWindow();
    const commands: Array<[string, Record<string, unknown> | undefined]> = [];
    Object.defineProperty(window, "__TAURI_INTERNALS__", {
      configurable: true,
      value: { invoke: async (cmd: string, args?: Record<string, unknown>) => {
        commands.push([cmd, args]);
        return cmd === "install_update" ? false : null;
      } },
    });
    const app = startDemoApp({ autoCheckUpdates: false, interfaceLanguage: "zh-Hans" });
    try {
      app.settings.connectionMode = "homeAssistant";
      app.availableUpdate = parseLatestRelease(releaseBody);
      app.activeSheet = "settings";
      app.settingsTab = "general";
      app.render();
      await clickElement("#btn-install-update");
      assert.deepEqual(commands.find(([cmd]) => cmd === "install_update")?.[1], {
        assets: app.availableUpdate?.installerAssets,
      });
      assert.ok(commands.some(([cmd, args]) => cmd === "open_release_page" && args?.["url"] === RELEASE_PAGE));
      assert.match(app.updateStatusMessage?.text ?? "", /无法匹配当前安装格式/);
      assert.equal(app.isInstallingUpdate, false);
    } finally {
      app.dispose();
      await closeTestWindow(dom);
    }
  });
});
