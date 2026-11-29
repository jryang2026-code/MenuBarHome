import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { assertMissing } from "./dom.js";
import { closeTestWindow, element, mountTestWindow } from "./uiHarness.js";
import { setLanguage } from "../src/core/i18n.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { switchSource } from "../src/ui/sourceSwitch.js";
import {
  classifyProactiveSuggestionSource,
  maybeRefreshProactiveInBackground,
} from "../src/ui/proactive.js";
import {
  UNDO_AVAILABILITY_WINDOW_MS,
  UndoAvailabilityTracker,
  computeUndoAvailability,
} from "../src/ui/undoTracker.js";

let dom: Window;

async function click(selector: string): Promise<void> {
  element(selector).click();
  await setImmediate();
}

async function waitFor(predicate: () => boolean, timeoutMs = 2_000): Promise<void> {
  const deadline = performance.now() + timeoutMs;
  while (!predicate()) {
    if (performance.now() >= deadline) {
      assert.fail("Timed out waiting for expected UI state");
    }
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

describe("Wave 2 — A11 Persistent 10-Minute Undo Pill", () => {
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

  it("tracks the 10-minute undo window in UndoAvailabilityTracker and fires expiry cleanly", async () => {
    assert.equal(UNDO_AVAILABILITY_WINDOW_MS, 600_000);
    const tracker = new UndoAvailabilityTracker();
    assert.equal(tracker.isAvailable, false);
    assert.equal(tracker.remainingMs(1_000), 0);

    let expiredCount = 0;
    const baseNow = Date.now();
    tracker.syncAction({ summary: "关闭 客厅主灯", expiresAtMs: baseNow + 40 }, baseNow, () => {
      expiredCount += 1;
    });
    assert.equal(tracker.isAvailable, true);
    assert.equal(tracker.summary, "关闭 客厅主灯");
    assert.equal(tracker.remainingMs(baseNow + 15), 25);

    await waitFor(() => expiredCount === 1);
    assert.equal(tracker.isAvailable, false);
    tracker.dispose();
  });

  it("surfaces #btn-header-undo after transient banner collapse, localizes tooltip, executes undo, and clears on source/home/expiry", async () => {
    app = new MenuMijiaWindowsApp(element("#app"));
    const light = app.devices.find((d) => d.kind.kind === "light" && d.isOnline);
    assert.ok(light && light.kind.kind === "light", "expected an online demo light");
    const initialIsOn = light.kind.isOn;

    await app.executeIntents(
      [{ targetId: light.id, operation: { kind: "power", isOn: !initialIsOn } }],
      "切换客厅灯",
      "测试",
    );
    assert.ok(app.lastUndoAction, "undo action should be recorded with a 10-minute expiry");
    assert.ok(
      app.lastUndoAction.expiresAtMs - Date.now() > 500_000,
      "undo action window should span ~10 minutes",
    );

    assert.ok(document.querySelector("#btn-undo"), "transient banner undo button is visible first");
    assertMissing(document.querySelector("#btn-header-undo"));

    app.undoBannerUntilMs = Date.now() - 1;
    app.replyBanner = null;
    app.render();

    assertMissing(document.querySelector("#btn-undo"));
    const headerPill = element<HTMLButtonElement>("#btn-header-undo");
    assert.ok(headerPill.hasAttribute("data-persistent-undo"));
    assert.match(headerPill.textContent ?? "", /↶\s*撤销/);
    assert.match(headerPill.title, /撤销：.*剩余/);

    setLanguage("zh-Hant");
    app.render();
    assert.match(element("#btn-header-undo").title, /撤銷：.*剩餘/);

    setLanguage("en");
    app.render();
    assert.match(element("#btn-header-undo").textContent ?? "", /↶\s*Undo/);
    assert.match(element("#btn-header-undo").title, /Undo: .*left/);

    setLanguage("zh-Hans");
    app.render();

    await click("#btn-header-undo");
    const restored = app.devices.find((d) => d.id === light.id);
    assert.ok(restored && restored.kind.kind === "light");
    assert.equal(restored.kind.isOn, initialIsOn, "clicking #btn-header-undo restores pre-action state");
    assertMissing(document.querySelector("#btn-header-undo"));

    app.lastUndoAction = {
      summary: "关闭 书房台灯",
      steps: [{ deviceId: light.id, commands: [{ kind: "setLightPower", entityId: light.id, isOn: initialIsOn }] }],
      expiresAtMs: Date.now() + 350,
    };
    app.render();
    app.undoBannerUntilMs = Date.now() - 1;
    app.replyBanner = null;
    app.render();
    assert.ok(document.querySelector("#btn-header-undo"));

    await waitFor(() => document.querySelector("#btn-header-undo") === null, 2500);
    assert.equal(computeUndoAvailability(app).isAvailable, false);

    app.lastUndoAction = {
      summary: "关闭 餐厅灯",
      steps: [{ deviceId: light.id, commands: [{ kind: "setLightPower", entityId: light.id, isOn: initialIsOn }] }],
      expiresAtMs: Date.now() + 300_000,
    };
    app.render();
    app.undoBannerUntilMs = Date.now() - 1;
    app.replyBanner = null;
    app.render();
    assert.ok(document.querySelector("#btn-header-undo"));
    app.selectHome("home-2");
    assert.equal(app.lastUndoAction, null);
    assertMissing(document.querySelector("#btn-header-undo"));

    app.lastUndoAction = {
      summary: "关闭 卧室吸顶灯",
      steps: [{ deviceId: light.id, commands: [{ kind: "setLightPower", entityId: light.id, isOn: initialIsOn }] }],
      expiresAtMs: Date.now() + 300_000,
    };
    app.render();
    app.undoBannerUntilMs = Date.now() - 1;
    app.replyBanner = null;
    app.render();
    assert.ok(document.querySelector("#btn-header-undo"));
    switchSource(app, "test-source-switch");
    app.render();
    assertMissing(document.querySelector("#btn-header-undo"));
  });
});

describe("Wave 2 — A12 Proactive Suggestion Source Icons, Confidence Badges & Layout Weighting", () => {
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

  it("renders source icons, confidence badges in Top Island notification bar, and drops proactive paint during active gestures (§16)", async () => {
    app = new MenuMijiaWindowsApp(element("#app"));
    const light = app.devices.find((d) => d.kind.kind === "light" && d.isOnline);
    assert.ok(light && light.kind.kind === "light");
    const lightIsOn = light.kind.isOn;
    const climate = app.devices.find((d) => d.kind.kind === "climate" && d.isOnline) ?? light;

    const habitItem = {
      id: "habit:light-1",
      title: "打开客厅主灯",
      confidencePercent: 88,
      intents: [{ targetId: light.id, operation: { kind: "power" as const, isOn: !lightIsOn } }],
    };
    const seqItem = {
      id: "seq:follow-1",
      title: "调暗氛围灯",
      confidencePercent: 76,
      intents: [{ targetId: light.id, operation: { kind: "brightness" as const, percent: 35 } }],
    };
    const envItem = {
      id: "env:cool-1",
      title: "开启制冷",
      confidencePercent: 92,
      intents: [
        {
          targetId: climate.id,
          operation:
            climate.kind.kind === "climate"
              ? ({ kind: "hvacMode" as const, mode: "cool" } as const)
              : ({ kind: "brightness" as const, percent: 60 } as const),
        },
      ],
    };

    assert.equal(classifyProactiveSuggestionSource(app, habitItem).kind, "habit");
    assert.equal(classifyProactiveSuggestionSource(app, seqItem).kind, "sequence");
    assert.equal(classifyProactiveSuggestionSource(app, envItem).kind, "ambient");

    const { proactiveSignature } = await import("../src/ui/proactive.js");
    app.aiProactiveSignature = proactiveSignature(app);
    app.aiProactiveSuggestions = [habitItem, seqItem, envItem];
    app.render();

    assertMissing(document.querySelector(".cc-grok-sidebar"));
    assert.ok(document.querySelector('[data-proactive-bar] [data-grok-source="habit"]'));
    assert.ok(document.querySelector('[data-proactive-bar] [data-grok-source="sequence"]'));
    assert.match(
      document.querySelector('[data-proactive-bar] [data-grok-confidence="88"]')?.textContent ?? "",
      /88%/,
    );

    app.settings.connectionMode = "homeAssistant";
    app.settings.haBaseURL = "http://127.0.0.1:8123";
    app.settings.haToken = "token";
    app.settings.assistantBaseURL = "http://127.0.0.1:11434/v1";
    app.aiProactiveSignature = null;
    app.pendingCloudRender = false;
    app.pointerIsDown = true;

    let renderCallsDuringGesture = 0;
    const origRender = app.render.bind(app);
    app.render = () => {
      renderCallsDuringGesture += 1;
      origRender();
    };
    (app as unknown as { transport: (req: { body?: string }) => Promise<unknown> }).transport = async () => ({
      status: 200,
      headers: {},
      body: JSON.stringify({ choices: [{ message: { content: "[]" } }] }),
    });

    maybeRefreshProactiveInBackground(app);
    await waitFor(() => app?.isRefreshingProactive === false);
    assert.equal(renderCallsDuringGesture, 0, "proactive refresh must drop paint while pointerIsDown");
    assert.equal(app.pendingCloudRender, false, "dropped proactive paint must not queue pendingCloudRender");
  });

  it("boosts layout.pinnedDeviceIds and excludes layout.hiddenDeviceIds across proactive suggestions and background AI context", async () => {
    app = new MenuMijiaWindowsApp(element("#app"));
    const onlineLights = app.devices.filter((d) => d.kind.kind === "light" && d.isOnline);
    assert.ok(onlineLights.length >= 2, "expected at least two online demo lights");
    const firstLight = onlineLights[0]!;
    const pinnedLight = onlineLights[onlineLights.length - 1]!;
    assert.notEqual(firstLight.id, pinnedLight.id);

    app.settings.habitEntries = [];
    app.scenes = [];

    const extLayout = app.layout as typeof app.layout & {
      pinnedDeviceIds?: string[];
      hiddenDeviceIds?: string[];
    };
    extLayout.pinnedDeviceIds = [pinnedLight.id];
    extLayout.hiddenDeviceIds = [];
    app.render();

    const boosted = app.currentProactiveSuggestions();
    assert.ok(boosted.length >= 1);
    assert.equal(
      boosted[0]!.intents[0]?.targetId,
      pinnedLight.id,
      "pinnedDeviceIds promotes the pinned light to the top suggestion",
    );

    const { proactiveSignature } = await import("../src/ui/proactive.js");
    app.aiProactiveSignature = proactiveSignature(app);
    app.aiProactiveSuggestions = [
      {
        id: "habit:hidden-pinned",
        title: "控制已隐藏灯",
        confidencePercent: 95,
        intents: [{ targetId: pinnedLight.id, operation: { kind: "power", isOn: true } }],
      },
    ];
    extLayout.hiddenDeviceIds = [pinnedLight.id];
    app.render();

    const afterHide = app.currentProactiveSuggestions();
    assert.ok(
      afterHide.every((item) => item.intents.every((i) => i.targetId !== pinnedLight.id)),
      "hiddenDeviceIds must never appear in currentProactiveSuggestions",
    );

    let capturedRequestBody = "";
    app.settings.connectionMode = "homeAssistant";
    app.settings.haBaseURL = "http://127.0.0.1:8123";
    app.settings.haToken = "token";
    app.settings.assistantBaseURL = "http://127.0.0.1:11434/v1";
    app.aiProactiveSignature = null;
    (app as unknown as { transport: (req: { body?: string }) => Promise<unknown> }).transport = async (req) => {
      capturedRequestBody = String(req.body ?? "");
      return {
        status: 200,
        headers: {},
        body: JSON.stringify({ choices: [{ message: { content: "[]" } }] }),
      };
    };
    maybeRefreshProactiveInBackground(app);
    await waitFor(() => app?.isRefreshingProactive === false);
    assert.ok(capturedRequestBody.length > 0, "background proactive request was sent");
    assert.equal(
      capturedRequestBody.includes(pinnedLight.id),
      false,
      "hiddenDeviceIds must be excluded from background proactive AI context",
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
    element<HTMLInputElement>("#camera-stream-url-input").value = "https://example.com/camera/live.mp4";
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
    element<HTMLInputElement>("#camera-stream-url-input").value = "https://example.com/camera/snapshot.jpg";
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
