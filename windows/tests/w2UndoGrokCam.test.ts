import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { assertMissing } from "./dom.js";
import { closeTestWindow, element, mountTestWindow } from "./uiHarness.js";
import { setLanguage } from "../src/core/i18n.js";
import { MenuMijiaWindowsApp, undoBannerMs } from "../src/ui/app.js";

let dom: Window;

async function click(selector: string): Promise<void> {
  element(selector).click();
  await setImmediate();
}

describe("Wave 2 — Recently Used Suggestions (pure frequency + recency, <= 4)", () => {
  let app: MenuMijiaWindowsApp | null = null;

  beforeEach(() => {
    dom = mountTestWindow();
    localStorage.setItem(
      "menumijia.windows.settings.v2",
      JSON.stringify({
        connectionMode: "demo",
        hasCompletedOnboarding: true,
        panelTheme: "fluent",
      }),
    );
  });

  afterEach(async () => {
    app?.dispose();
    app = null;
    setLanguage("zh-Hans");
    await closeTestWindow(dom);
  });

  it("renders recently-used suggestions from habitEntries only and excludes hiddenDeviceIds", async () => {
    app = new MenuMijiaWindowsApp(element("#app"));
    const onlineLights = app.devices.filter((d) => d.kind.kind === "light" && d.isOnline);
    assert.ok(onlineLights.length >= 2, "expected at least two online demo lights");
    const firstLight = onlineLights[0]!;
    const secondLight = onlineLights[1]!;

    app.settings.habitEntries = [];
    app.render();
    assert.deepEqual(app.currentProactiveSuggestions(), []);

    const firstIsOn = firstLight.kind.kind === "light" && firstLight.kind.isOn;
    const secondIsOn = secondLight.kind.kind === "light" && secondLight.kind.isOn;
    app.settings.habitEntries = [
      {
        targetId: firstLight.id,
        operationKey: firstIsOn ? "power:off" : "power:on",
        count: 5,
        lastRecordedAtMs: Date.UTC(2026, 10, 30, 1, 0, 0),
      },
      {
        targetId: secondLight.id,
        operationKey: secondIsOn ? "power:off" : "power:on",
        count: 2,
        lastRecordedAtMs: Date.UTC(2026, 10, 30, 2, 0, 0),
      },
    ];
    app.render();

    assertMissing(document.querySelector(".cc-grok-sidebar"));
    assert.ok(document.querySelector('[data-proactive-bar] [data-proactive-id]'));
    const ranked = app.currentProactiveSuggestions();
    assert.equal(ranked.length, 2);
    assert.equal(ranked[0]!.intents[0]?.targetId, firstLight.id);

    app.layout.hiddenDeviceIds = [firstLight.id];
    app.render();

    const afterHide = app.currentProactiveSuggestions();
    assert.ok(
      afterHide.every((item) => item.intents.every((i) => i.targetId !== firstLight.id)),
      "hiddenDeviceIds must never appear in currentProactiveSuggestions",
    );
  });
});

describe("Wave 2 — A1 Camera Adaptive Frame Pacing (>5fps), Fast Switch, HUD Mute & Escape", () => {
  let app: MenuMijiaWindowsApp | null = null;

  beforeEach(() => {
    dom = mountTestWindow();
  });

  afterEach(async () => {
    app?.dispose();
    app = null;
    setLanguage("zh-Hans");
    await closeTestWindow(dom);
  });

  it("exposes clear HUD mute button for audio-capable streams in Tauri, video-only hover reasons, and closes modal on Escape without hiding panel", async () => {
    const tauriCalls: string[] = [];
    const invoke = async (command: string): Promise<unknown> => {
      tauriCalls.push(command);
      return undefined;
    };
    Object.defineProperty(window, "__TAURI_INTERNALS__", { value: { invoke }, configurable: true });

    localStorage.setItem(
      "menumijia.windows.settings.v2",
      JSON.stringify({
        connectionMode: "demo",
        hasCompletedOnboarding: true,
        panelTheme: "fluent",
      }),
    );
    app = new MenuMijiaWindowsApp(element("#app"));

    await click('[data-open-camera="camera.living_cam"]');
    const demoBadge = element("#cc-camera-audio-badge");
    assert.equal(demoBadge.textContent, "仅画面");
    assert.equal(demoBadge.dataset.videoOnlyReason, "demo");
    assert.match(demoBadge.title, /演示预览|音视频流/);

    await click("#btn-toggle-camera-url");
    element<HTMLInputElement>("#camera-stream-url-input").value = "http://127.0.0.1:8080/camera/live.mp4";
    await click("#btn-save-camera-url");

    const video = element<HTMLVideoElement>("#cc-camera-video");
    const muteBtn = element<HTMLButtonElement>("#cc-camera-mute");
    assert.equal(video.muted, true);
    assert.equal(muteBtn.getAttribute("aria-pressed"), "true");
    assert.match(muteBtn.textContent ?? "", /开启声音/);

    await click("#cc-camera-mute");
    assert.equal(video.muted, false);
    assert.equal(muteBtn.getAttribute("aria-pressed"), "false");
    assert.equal(muteBtn.getAttribute("title"), "关闭声音");
    assert.match(muteBtn.textContent ?? "", /关闭声音/);

    await click("#btn-toggle-camera-url");
    element<HTMLInputElement>("#camera-stream-url-input").value = "http://127.0.0.1:8080/camera/snapshot.jpg";
    await click("#btn-save-camera-url");
    const snapBadge = element("#cc-camera-audio-badge");
    assert.equal(snapBadge.textContent, "仅画面");
    assert.equal(snapBadge.dataset.videoOnlyReason, "snapshot");
    assert.match(snapBadge.title, /抓拍|MJPEG/);

    app.ctxMenu = { x: 10, y: 10, roomBar: true };
    app.render();
    assert.equal(app.cameraLive.liveCameraHidden, false);

    const hidePanelBefore = tauriCalls.filter((c) => c === "hide_panel").length;
    window.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
    await setImmediate();

    assert.equal(app.ctxMenu, null, "first Escape closes higher-priority context menu");
    assert.equal(app.cameraLive.liveCameraHidden, false, "first Escape leaves camera modal open");
    assert.equal(tauriCalls.filter((c) => c === "hide_panel").length, hidePanelBefore);

    window.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
    await setImmediate();

    assert.equal(app.cameraLive.activeLiveCameraId, null, "second Escape closes the live camera modal back to panel");
    assertMissing(document.querySelector(".cc-camera-live-sheet"));
    assert.equal(
      tauriCalls.filter((c) => c === "hide_panel").length,
      hidePanelBefore,
      "Escape on camera modal must not collapse the main panel window",
    );
  });
});

describe("Undo retry banner window — partial failure and high-risk arming", () => {
  let app: MenuMijiaWindowsApp | null = null;
  beforeEach(() => {
    dom = mountTestWindow();
    localStorage.setItem("menumijia.windows.settings.v2", JSON.stringify({ connectionMode: "demo", hasCompletedOnboarding: true }));
  });
  afterEach(async () => { app?.dispose(); app = null; setLanguage("zh-Hans"); await closeTestWindow(dom); });

  it("re-arms a fresh banner window and timer after a slow partial undo failure and on high-risk arming", async () => {
    const realNow = Date.now, origSet = window.setTimeout.bind(window), origClear = window.clearTimeout.bind(window);
    let fakeNow = 1_700_000_000_000, nextId = 10_000;
    const timers: Array<{ id: number; dueAt: number; fn: () => void; cleared: boolean }> = [];
    Date.now = () => fakeNow;
    Object.defineProperty(window, "setTimeout", {
      configurable: true,
      value: (fn: TimerHandler, ms = 0) =>
        typeof fn === "function"
          ? (timers.push({ id: ++nextId, dueAt: fakeNow + Math.max(0, ms), fn: fn as () => void, cleared: false }), nextId)
          : origSet(fn, ms),
    });
    Object.defineProperty(window, "clearTimeout", {
      configurable: true,
      value: (id?: number) => { const hit = timers.find((t) => t.id === id); if (hit) hit.cleared = true; origClear(id); },
    });
    const advance = (ms: number): void => {
      fakeNow += ms;
      for (const t of [...timers]) if (!t.cleared && t.dueAt <= fakeNow) { t.cleared = true; t.fn(); }
    };

    try {
      app = new MenuMijiaWindowsApp(element("#app"));
      const [light1, light2] = app.devices.filter((d) => d.kind.kind === "light" && d.isOnline);
      const plug = app.devices.find((d) => d.kind.kind === "plug" && d.isOnline);
      assert.ok(light1?.kind.kind === "light" && light2?.kind.kind === "light" && plug?.kind.kind === "plug");
      light1.kind = { ...light1.kind, isOn: true };
      light2.kind = { ...light2.kind, isOn: true };
      plug.kind = { ...plug.kind, isOn: true };
      let failSecondRestore = false;
      app.applyCommand = async (cmd) => {
        if (cmd.kind === "setLightPower") {
          const dev = app!.devices.find((d) => d.kind.kind === "light" && d.kind.entityId === cmd.entityId);
          if (failSecondRestore && cmd.isOn && dev?.id === light2.id) {
            advance(15_000); // 15 s HA timeout exceeds the original 10 s banner window
            app!.replyBanner = { text: "请求超时", source: "控制失败", isError: true };
            return false;
          }
          if (dev?.kind.kind === "light") dev.kind = { ...dev.kind, isOn: cmd.isOn };
        } else if (cmd.kind === "setSwitch") {
          const dev = app!.devices.find((d) => d.kind.kind === "plug" && d.kind.switchEntityId === cmd.entityId);
          if (dev?.kind.kind === "plug") dev.kind = { ...dev.kind, isOn: cmd.isOn };
        }
        return true;
      };

      const currentUndo = () => app!.lastUndoAction;
      const runAllOff = () => app!.executeIntents(
        [{ targetId: light1.id, operation: { kind: "power", isOn: false } }, { targetId: light2.id, operation: { kind: "power", isOn: false } }],
        "已关闭 2 台设备", "一键全关",
      );
      await runAllOff();
      failSecondRestore = true;
      await app.performUndo();
      assert.equal(light1.kind.isOn, true);
      assert.equal(light2.kind.isOn, false);
      assert.match(app.replyBanner?.text ?? "", /撤销未完成，1 项待恢复/);
      assert.equal(currentUndo()?.expiresAtMs, fakeNow + undoBannerMs(1));
      assert.ok(document.querySelector("#btn-undo"));

      advance(5_000);
      failSecondRestore = false;
      await app.performUndo();
      assert.equal(light2.kind.isOn, true);
      assert.equal(currentUndo(), null);

      // Fresh retry timer auto-expires once its 10 s window elapses.
      await runAllOff();
      failSecondRestore = true;
      await app.performUndo();
      advance(undoBannerMs(1));
      assert.equal(currentUndo(), null);
      assertMissing(document.querySelector("#btn-undo"));

      // Sibling retry site: high-risk confirmation arming near expiry grants a fresh window past original deadline.
      await app.executeIntents([{ targetId: plug.id, operation: { kind: "power", isOn: false } }], "已关闭插座", "实时控制");
      advance(9_000);
      await app.performUndo();
      assert.equal(plug.kind.isOn, false);
      assert.equal(currentUndo()?.expiresAtMs, fakeNow + undoBannerMs(1));
      advance(3_000);
      assert.ok(document.querySelector("#btn-undo"));
      await app.performUndo();
      assert.equal(plug.kind.isOn, true);
      assert.equal(currentUndo(), null);
    } finally {
      Date.now = realNow;
      Object.defineProperty(window, "setTimeout", { configurable: true, value: origSet });
      Object.defineProperty(window, "clearTimeout", { configurable: true, value: origClear });
    }
  });
});
