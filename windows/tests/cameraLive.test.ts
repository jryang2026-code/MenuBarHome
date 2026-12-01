import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { assertMissing } from "./dom.js";
import { closeTestWindow, element, mountTestWindow } from "./uiHarness.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import {
  CameraLiveController,
  evaluateCustomCameraStreamUrl,
} from "../src/ui/cameraLive.js";
import { setLanguage } from "../src/core/i18n.js";
import type { SmartDevice } from "../src/core/models.js";

let dom: Window;

async function click(selector: string): Promise<void> {
  element(selector).click();
  await setImmediate();
}

async function waitFor(predicate: () => boolean, timeoutMs = 2_000): Promise<void> {
  const deadline = performance.now() + timeoutMs;
  while (!predicate()) {
    if (performance.now() >= deadline) assert.fail("Timed out waiting for camera live UI state");
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

interface MockHaCamera {
  readonly id: string;
  readonly entityId: string;
  readonly name: string;
  readonly room?: string;
}

async function mountHaCameraApp(options: {
  cameras: readonly MockHaCamera[];
  cameraStreamURLs?: Record<string, string>;
  startResult?: (args: Record<string, unknown>) => Promise<unknown> | unknown;
}) {
  const proxyStarts: Array<Record<string, unknown>> = [];
  const proxyStopCalls: Array<Record<string, unknown>> = [];
  let seq = 0;

  const invoke = async (name: string, args: Record<string, unknown> = {}): Promise<unknown> => {
    if (name === "secure_store_get") return args["name"] === "ha_token" ? "ha-secret-token" : null;
    if (name === "start_ha_camera_proxy") {
      proxyStarts.push(args);
      if (options.startResult) return options.startResult(args);
      seq += 1;
      const generation = typeof args["generation"] === "number" ? args["generation"] : seq;
      const tok = String(seq).padStart(32, "a");
      return {
        generation,
        streamUrl: `http://127.0.0.1:${45000 + seq}/${tok}/stream`,
        snapshotUrl: `http://127.0.0.1:${45000 + seq}/${tok}/snapshot`,
      };
    }
    if (name === "stop_ha_camera_proxy") {
      proxyStopCalls.push(args);
      return undefined;
    }
    if (name === "ha_snapshot") {
      return {
        areas: [{ area_id: "living", name: "客厅" }],
        devices: options.cameras.map((c) => ({ id: c.id, name: c.name, area_id: "living" })),
        entities: options.cameras.map((c) => ({ entity_id: c.entityId, device_id: c.id, area_id: "living" })),
        states: options.cameras.map((c) => ({
          entity_id: c.entityId,
          state: "streaming",
          attributes: {
            friendly_name: c.name,
            entity_picture: `/api/camera_proxy/${c.entityId}?token=ent-${c.id}`,
          },
        })),
      };
    }
    return undefined;
  };

  Object.defineProperty(window, "__TAURI_INTERNALS__", { value: { invoke }, configurable: true });
  localStorage.setItem(
    STORAGE_KEY,
    JSON.stringify({
      connectionMode: "homeAssistant",
      hasCompletedOnboarding: true,
      haBaseURL: "http://192.168.1.50:8123",
      ...(options.cameraStreamURLs ? { cameraStreamURLs: options.cameraStreamURLs } : {}),
    }),
  );

  const app = new MenuMijiaWindowsApp(element("#app"));
  await waitFor(() => options.cameras.every((c) => app.devices.some((d) => d.id === c.id)));
  return { app, proxyStarts, proxyStopCalls, getProxyStops: () => proxyStopCalls.length };
}

beforeEach(() => {
  dom = mountTestWindow();
  localStorage.setItem(
    "menumijia.windows.update.v1",
    JSON.stringify({ lastCheckedAtMs: Date.now(), release: null }),
  );
});

afterEach(async () => {
  setLanguage("zh-Hans");
  await closeTestWindow(dom);
});

describe("CameraLiveController HA loopback proxy, rotation, HUD & B3 degrade", () => {
  it("tears down HA proxy on modal close and hide", async () => {
    const ctx = await mountHaCameraApp({
      cameras: [{ id: "cam-a", entityId: "camera.living", name: "客厅摄像机" }],
    });
    const live = ctx.app.cameraLive;
    ctx.app.settings.interfaceLanguage = "zh-Hans";

    await click('[data-open-camera="cam-a"]');
    await waitFor(() => ctx.proxyStarts.length === 1 && document.querySelector("#cc-camera-live-img") !== null);
    assert.equal(ctx.proxyStarts[0]?.["baseUrl"], "http://192.168.1.50:8123");
    assert.equal(ctx.proxyStarts[0]?.["path"], "/api/camera_proxy_stream/camera.living?token=ent-cam-a");

    // hideCameraLiveView tears down immediately (no warm standby).
    live.hideCameraLiveView();
    assert.equal(live.activeLiveCameraId, null);
    assert.equal(ctx.getProxyStops(), 1);
  });

  it("refuses live view for Xiaomi cloud cameras without supportsLiveView (B3)", async () => {
    const ctx = await mountHaCameraApp({
      cameras: [{ id: "ha-cam", entityId: "camera.entry", name: "HA玄关摄像机" }],
    });
    const miCam: SmartDevice = {
      id: "mi-cam",
      name: "米家摄像机",
      roomId: "living",
      roomName: "客厅",
      model: "chuangmi.camera.81ac1",
      isOnline: true,
      sourceBackend: "xiaomiCloud",
      kind: {
        kind: "camera",
        entityId: "miot:mi-cam:2",
        isOn: true,
        powerWritable: true,
        nightShot: "Auto",
        availableNightShots: ["Off", "On", "Auto"],
        motionDetectionEntityId: null,
        isMotionDetectionOn: null,
        streamEntityId: null,
        supportsLiveView: false,
      },
    };
    ctx.app.devices = [...ctx.app.devices, miCam];
    ctx.app.render();

    assertMissing(document.querySelector('[data-open-camera="mi-cam"]'));
    ctx.app.cameraLive.openCameraLiveView("mi-cam");
    assert.equal(ctx.app.cameraLive.activeLiveCameraId, null);
    assert.equal(ctx.proxyStarts.length, 0);

    // Multi-camera switcher only lists cameras with live view support.
    await click('[data-open-camera="ha-cam"]');
    await waitFor(() => ctx.proxyStarts.length === 1);
    assertMissing(document.querySelector(".cc-camera-switcher"));
  });

  it("cycles 90° rotation with aspect-fit scaling and preserves the exact <img> element across renders", async () => {
    const ctx = await mountHaCameraApp({
      cameras: [{ id: "cam-rot", entityId: "camera.study", name: "书房摄像机" }],
    });
    await click('[data-open-camera="cam-rot"]');
    await waitFor(() => document.querySelector("#cc-camera-live-img") !== null);

    const initialImg = element<HTMLImageElement>("#cc-camera-live-img");
    await click("#btn-rotate-camera-live");
    assert.equal(element("#cc-camera-live-img"), initialImg);
    assert.match(initialImg.style.transform, /^rotate\(90deg\) scale\(/);

    await click("#btn-rotate-camera-live");
    assert.equal(initialImg.style.transform, "rotate(180deg)");

    await click("#btn-rotate-camera-live");
    assert.match(initialImg.style.transform, /^rotate\(270deg\) scale\(/);
    const stored = JSON.parse(
      localStorage.getItem(CameraLiveController.CAMERA_ROTATIONS_STORAGE_KEY) ?? "{}",
    ) as Record<string, number>;
    assert.equal(stored["cam-rot"], 270);

    ctx.app.render();
    assert.equal(element("#cc-camera-live-img"), initialImg);
    assert.match(initialImg.style.transform, /^rotate\(270deg\) scale\(/);
  });

  it("switches between multiple HA cameras in HUD and tears down previous proxy", async () => {
    const ctx = await mountHaCameraApp({
      cameras: [
        { id: "cam-a", entityId: "camera.entry", name: "玄关摄像机" },
        { id: "cam-b", entityId: "camera.balcony", name: "阳台摄像机" },
      ],
    });
    await click('[data-open-camera="cam-a"]');
    await waitFor(() => ctx.proxyStarts.length === 1);
    assert.equal(document.querySelectorAll("[data-cameraswitch]").length, 2);

    await click('[data-cameraswitch="cam-b"]');
    await waitFor(() => ctx.proxyStarts.length === 2);
    assert.equal(ctx.getProxyStops(), 1);
    assert.equal(ctx.app.cameraLive.activeLiveCameraId, "cam-b");
    assert.equal(element('[data-cameraswitch="cam-b"]').classList.contains("is-active"), true);
  });

  it("carries rotation & custom stream URL across retargetActiveLiveCamera and detects video-only <video> tracks", async () => {
    const ctx = await mountHaCameraApp({
      cameras: [{ id: "cam-a", entityId: "camera.living", name: "客厅摄像机" }],
    });
    const ctrl = ctx.app.cameraLive;
    const customUrl = "http://127.0.0.1:8080/silent.mp4";
    await click('[data-open-camera="cam-a"]');
    await click("#btn-toggle-camera-url");
    element<HTMLInputElement>("#camera-stream-url-input").value = customUrl;
    await click("#btn-save-camera-url");

    const video = element<HTMLVideoElement>("#cc-camera-video");
    Object.defineProperty(video, "audioTracks", { configurable: true, value: { length: 0 } });
    video.dispatchEvent(new window.Event("loadedmetadata"));
    await setImmediate();
    assert.equal(ctrl.liveCameraHasAudioTrack, false);
    assert.equal(element("#cc-camera-audio-badge").getAttribute("data-video-only-reason"), "video-only-track");
    assertMissing(document.querySelector("#cc-camera-mute"));

    ctrl.rotateActiveCamera();
    const source = ctx.app.devices.find((d) => d.id === "cam-a")!;
    ctx.app.devices = [...ctx.app.devices, { ...source, id: "ha-cam-a" }];
    assert.equal(ctrl.retargetActiveLiveCamera("ha-cam-a"), true);
    assert.equal(ctrl.cameraRotation("ha-cam-a"), 90);
    assert.equal(ctrl.cameraStreamURLs["ha-cam-a"], customUrl);
    ctrl.reconnectCameraLiveView();
    assert.equal(ctrl.liveCameraStreamURL, customUrl);
  });

  it("surfaces redacted error diagnostics when HA camera proxy startup fails", async () => {
    const ctx = await mountHaCameraApp({
      cameras: [{ id: "cam-err", entityId: "camera.err", name: "故障摄像机" }],
      startResult: () => {
        throw new Error("connect http://192.168.1.50:8123 failed token 0123456789abcdef0123456789abcdef");
      },
    });
    await click('[data-open-camera="cam-err"]');
    await waitFor(() => Boolean(ctx.app.cameraLive.liveCameraError));
    let copied = "";
    Object.defineProperty(globalThis.navigator, "clipboard", {
      configurable: true,
      value: { writeText: async (text: string) => { copied = text; } },
    });
    await click("#btn-copy-camera-diag");
    assert.match(copied, /<redacted-url>/);
    assert.doesNotMatch(copied, /192\.168\.1\.50|0123456789abcdef/);
  });

  it("keeps camera B live when switching or reconnecting while camera A start is still pending", async () => {
    let resolveA!: (value: unknown) => void;
    const promiseA = new Promise((resolve) => {
      resolveA = resolve;
    });
    const tokA = "a".repeat(32);
    const tokB = "b".repeat(32);
    const ctx = await mountHaCameraApp({
      cameras: [
        { id: "cam-a", entityId: "camera.entry", name: "玄关摄像机" },
        { id: "cam-b", entityId: "camera.balcony", name: "阳台摄像机" },
      ],
      startResult: (args) => {
        const path = String(args["path"] ?? "");
        const generation = Number(args["generation"]);
        if (path.includes("camera.entry")) return promiseA;
        return {
          generation,
          streamUrl: `http://127.0.0.1:45002/${tokB}/stream`,
          snapshotUrl: `http://127.0.0.1:45002/${tokB}/snapshot`,
        };
      },
    });

    await click('[data-open-camera="cam-a"]');
    await waitFor(() => ctx.proxyStarts.length === 1);
    assert.equal(ctx.proxyStarts[0]?.["generation"], 1);

    // Switch to camera B before camera A's proxy finishes starting:
    // stop_ha_camera_proxy must be scoped to generation 1 (never unconditional).
    await click('[data-cameraswitch="cam-b"]');
    await waitFor(() => ctx.proxyStarts.length === 2 && document.querySelector("#cc-camera-live-img") !== null);
    assert.equal(ctx.proxyStarts[1]?.["generation"], 2);
    assert.equal(ctx.proxyStopCalls.length, 1);
    assert.deepEqual(ctx.proxyStopCalls[0], { generation: 1 });
    assert.equal(ctx.app.cameraLive.activeLiveCameraId, "cam-b");
    assert.equal(ctx.app.cameraLive.liveCameraStreamURL, `http://127.0.0.1:45002/${tokB}/stream`);

    // Camera A resolves late: must only stop generation 1, never tear down camera B.
    resolveA({
      generation: 1,
      streamUrl: `http://127.0.0.1:45001/${tokA}/stream`,
      snapshotUrl: `http://127.0.0.1:45001/${tokA}/snapshot`,
    });
    await setImmediate();
    await new Promise((resolve) => setTimeout(resolve, 20));

    assert.equal(ctx.app.cameraLive.activeLiveCameraId, "cam-b");
    assert.equal(ctx.app.cameraLive.liveCameraStreamURL, `http://127.0.0.1:45002/${tokB}/stream`);
    assert.equal(ctx.proxyStopCalls.length, 2);
    assert.deepEqual(ctx.proxyStopCalls[1], { generation: 1 });
    assert.equal(element<HTMLImageElement>("#cc-camera-live-img").getAttribute("src"), `http://127.0.0.1:45002/${tokB}/stream`);

    // Reconnecting while a start is pending also scopes its stop to the superseded generation.
    ctx.app.cameraLive.reconnectCameraLiveView();
    await waitFor(() => ctx.proxyStarts.length === 3);
    assert.equal(ctx.proxyStarts[2]?.["generation"], 3);
    assert.deepEqual(ctx.proxyStopCalls.at(-1), { generation: 2 });
  });

  it("switches to the error screen with copy diagnostics after both stream and snapshot fail", async () => {
    const ctx = await mountHaCameraApp({
      cameras: [{ id: "cam-fail", entityId: "camera.fail", name: "故障摄像机" }],
    });
    ctx.app.settings.interfaceLanguage = "zh-Hans";

    await click('[data-open-camera="cam-fail"]');
    await waitFor(() => ctx.proxyStarts.length === 1 && document.querySelector("#cc-camera-live-img") !== null);
    const img = element<HTMLImageElement>("#cc-camera-live-img");

    // First error falls back from /stream to /snapshot.
    img.dispatchEvent(new window.Event("error"));
    assert.match(img.src, /\/snapshot\?_t=\d+/);
    assert.equal(ctx.app.cameraLive.liveCameraError, null);
    assert.equal(ctx.getProxyStops(), 0);

    // Second error (snapshot also fails) tears down proxy and shows error UI with diagnostics button.
    img.dispatchEvent(new window.Event("error"));
    await setImmediate();
    assert.equal(ctx.app.cameraLive.liveCameraError, "实时画面连接失败，请点右上角重新连接");
    assert.equal(ctx.getProxyStops(), 1);
    assert.deepEqual(ctx.proxyStopCalls[0], { generation: 1 });
    assertMissing(document.querySelector("#cc-camera-live-img"));
    assert.ok(document.querySelector(".cc-camera-stage.is-error"));
    assert.ok(document.querySelector("#btn-copy-camera-diag"));
  });

  it("classifies playable vs unplayable custom camera URLs against 1.5.0 CSP, WebView2, and HA proxy rules (#623)", () => {
    const haCtx = { haBaseURL: "http://192.168.1.50:8123", haEnabled: true };
    const haSubpathCtx = { haBaseURL: "http://192.168.1.50:8123/ha", haEnabled: true };

    // Unplayable formats (even on 127.0.0.1: WebView2 lacks native HLS/DASH/FLV demuxer after go2rtc removal)
    for (const url of [
      "http://127.0.0.1:1984/api/stream.m3u8?src=cam",
      "http://192.168.1.10:1984/api/stream.m3u8?src=cam",
      "https://example.com/live.m3u8",
      "http://127.0.0.1:8080/live.mpd",
      "http://127.0.0.1:8080/live.flv",
      "http://127.0.0.1:1984/api/ws?src=cam",
      "http://127.0.0.1:1984/stream.html?src=cam",
    ]) {
      assert.deepEqual(evaluateCustomCameraStreamUrl(url, haCtx), { playable: false, reason: "unsupportedFormat" });
    }

    // Unsupported protocols
    for (const url of ["rtsp://192.168.1.10:554/stream1", "ws://127.0.0.1:1984/api/ws", "xiaomi://cam", "file:///a.mp4"]) {
      assert.deepEqual(evaluateCustomCameraStreamUrl(url, haCtx), { playable: false, reason: "unsupportedProtocol" });
    }

    // CSP-blocked non-loopback direct URLs, IPv6 loopback, mismatched HA origin, or HA unavailable
    for (const url of [
      "http://192.168.1.10:8080/live.mp4",
      "http://192.168.1.10:8080/mjpeg",
      "https://example.com/frame.jpeg",
      "http://[::1]:8080/live.mp4",
      "http://192.168.1.99:8123/api/camera_proxy_stream/camera.door",
    ]) {
      assert.deepEqual(evaluateCustomCameraStreamUrl(url, haCtx), { playable: false, reason: "cspBlocked" });
    }
    assert.deepEqual(
      evaluateCustomCameraStreamUrl("/api/camera_proxy_stream/camera.door", { haBaseURL: "", haEnabled: true }),
      { playable: false, reason: "cspBlocked" },
    );
    assert.deepEqual(
      evaluateCustomCameraStreamUrl("/api/camera_proxy_stream/camera.door", { haBaseURL: haCtx.haBaseURL, haEnabled: false }),
      { playable: false, reason: "cspBlocked" },
    );

    // Invalid URLs / path traversal / embedded credentials
    for (const url of [
      "not-a-url",
      "http://user:pass@127.0.0.1:8080/live.mp4",
      "/api/camera_proxy_stream/../secrets",
      "http://192.168.1.50:8123/foo/../api/camera_proxy_stream/camera.door",
      "http://192.168.1.50:8123/api/camera_proxy_stream/camera.door#frag",
    ]) {
      assert.deepEqual(evaluateCustomCameraStreamUrl(url, haCtx), { playable: false, reason: "invalidUrl" });
    }

    // Playable direct loopback URLs (including CSP3 https upgrade on 127.0.0.1)
    assert.deepEqual(evaluateCustomCameraStreamUrl("http://127.0.0.1:8080/live.mp4", haCtx), {
      playable: true, route: "direct", normalizedUrl: "http://127.0.0.1:8080/live.mp4",
    });
    assert.deepEqual(evaluateCustomCameraStreamUrl("http://localhost:8080/snapshot.jpg", haCtx), {
      playable: true, route: "direct", normalizedUrl: "http://127.0.0.1:8080/snapshot.jpg",
    });
    assert.deepEqual(evaluateCustomCameraStreamUrl("https://localhost:8443/live.mp4", haCtx), {
      playable: true, route: "direct", normalizedUrl: "https://127.0.0.1:8443/live.mp4",
    });
    assert.deepEqual(evaluateCustomCameraStreamUrl("http://127.0.0.1:1984/api/stream.mjpeg?src=cam", haCtx), {
      playable: true, route: "direct", normalizedUrl: "http://127.0.0.1:1984/api/stream.mjpeg?src=cam",
    });

    // Playable HA proxy paths and same-origin URLs (root and subpath)
    assert.deepEqual(evaluateCustomCameraStreamUrl("/api/camera_proxy_stream/camera.door?token=abc", haCtx), {
      playable: true, route: "haProxy", normalizedUrl: "/api/camera_proxy_stream/camera.door?token=abc",
    });
    assert.deepEqual(evaluateCustomCameraStreamUrl("http://192.168.1.50:8123/api/camera_proxy_stream/camera.door", haCtx), {
      playable: true, route: "haProxy", normalizedUrl: "http://192.168.1.50:8123/api/camera_proxy_stream/camera.door",
    });
    assert.deepEqual(evaluateCustomCameraStreamUrl("/api/camera_proxy/camera.door", haSubpathCtx), {
      playable: true, route: "haProxy", normalizedUrl: "/api/camera_proxy/camera.door",
    });
    assert.deepEqual(evaluateCustomCameraStreamUrl("http://192.168.1.50:8123/ha/api/camera_proxy_stream/camera.door", haSubpathCtx), {
      playable: true, route: "haProxy", normalizedUrl: "http://192.168.1.50:8123/ha/api/camera_proxy_stream/camera.door",
    });
  });

  it("falls back to HA proxy when a saved 1.4.x .m3u8 or LAN URL is unplayable without deleting the stored value (#623)", async () => {
    const staleM3u8 = "http://192.168.1.10:1984/api/stream.m3u8?src=living";
    const staleLanMjpeg = "http://192.168.1.10:8080/mjpeg";
    const ctx = await mountHaCameraApp({
      cameras: [
        { id: "cam-m3u8", entityId: "camera.living", name: "客厅摄像机" },
        { id: "cam-lan", entityId: "camera.porch", name: "门廊摄像机" },
      ],
      cameraStreamURLs: { "cam-m3u8": staleM3u8, "cam-lan": staleLanMjpeg },
    });

    await click('[data-open-camera="cam-m3u8"]');
    await waitFor(() => ctx.proxyStarts.length === 1 && document.querySelector("#cc-camera-live-img") !== null);
    assert.equal(ctx.proxyStarts[0]?.["path"], "/api/camera_proxy_stream/camera.living?token=ent-cam-m3u8");
    assertMissing(document.querySelector("#cc-camera-video"));
    assert.equal(ctx.app.cameraLive.liveCameraError, null);
    assert.equal(ctx.app.cameraLive.cameraStreamURLs["cam-m3u8"], staleM3u8);
    const savedBefore = JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "{}") as { cameraStreamURLs?: Record<string, string> };
    assert.equal(savedBefore.cameraStreamURLs?.["cam-m3u8"], staleM3u8);

    await click('[data-cameraswitch="cam-lan"]');
    await waitFor(() => ctx.proxyStarts.length === 2 && document.querySelector("#cc-camera-live-img") !== null);
    assert.equal(ctx.proxyStarts[1]?.["path"], "/api/camera_proxy_stream/camera.porch?token=ent-cam-lan");
    assert.equal(ctx.app.cameraLive.cameraStreamURLs["cam-lan"], staleLanMjpeg);
    const savedAfter = JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "{}") as { cameraStreamURLs?: Record<string, string> };
    assert.equal(savedAfter.cameraStreamURLs?.["cam-lan"], staleLanMjpeg);
  });

  it("shows an actionable error instead of a blank video when a saved .m3u8 has no HA proxy path (#623)", async () => {
    // Case 1: demo camera (no HA proxy path) with a saved 1.4.x loopback .m3u8 URL.
    const staleLoopbackM3u8 = "http://127.0.0.1:1984/api/stream.m3u8?src=living";
    localStorage.setItem(
      STORAGE_KEY,
      JSON.stringify({
        connectionMode: "demo",
        hasCompletedOnboarding: true,
        cameraStreamURLs: { "camera.living_cam": staleLoopbackM3u8 },
      }),
    );
    const demoApp = new MenuMijiaWindowsApp(element("#app"));
    await click('[data-open-camera="camera.living_cam"]');
    assertMissing(document.querySelector("#cc-camera-video"));
    assertMissing(document.querySelector("#cc-camera-live-img"));
    const errorStage = element(".cc-camera-stage.is-error");
    assert.match(errorStage.textContent ?? "", /\.m3u8|转码/);
    assert.ok(errorStage.querySelector('[data-toggle-camera-url="1"]'));
    // Stored URL remains untouched until the user explicitly edits or clears it.
    assert.equal(demoApp.cameraLive.cameraStreamURLs["camera.living_cam"], staleLoopbackM3u8);
    const persisted = JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "{}") as { cameraStreamURLs?: Record<string, string> };
    assert.equal(persisted.cameraStreamURLs?.["camera.living_cam"], staleLoopbackM3u8);

    // User can act on the error button to clear the stale URL and recover.
    await click('.cc-camera-stage.is-error [data-toggle-camera-url="1"]');
    assert.equal(element<HTMLInputElement>("#camera-stream-url-input").value, staleLoopbackM3u8);
    element<HTMLInputElement>("#camera-stream-url-input").value = "";
    await click("#btn-save-camera-url");
    assert.equal(demoApp.cameraLive.cameraStreamURLs["camera.living_cam"], undefined);
    assert.ok(document.querySelector(".cc-camera-stage.is-demo"));
    demoApp.cameraLive.closeCameraLiveView();
    demoApp.dispose();

    // Case 2: HA camera when haBaseURL is missing (no usable HA proxy endpoint).
    document.body.innerHTML = '<div id="app"></div>';
    const staleLanM3u8 = "http://192.168.1.10:1984/api/stream.m3u8?src=entry";
    const ctx = await mountHaCameraApp({
      cameras: [{ id: "cam-no-ha", entityId: "camera.entry", name: "玄关摄像机" }],
      cameraStreamURLs: { "cam-no-ha": staleLanM3u8 },
    });
    ctx.app.settings.haBaseURL = "";
    await click('[data-open-camera="cam-no-ha"]');
    assert.equal(ctx.proxyStarts.length, 0);
    assertMissing(document.querySelector("#cc-camera-video"));
    assertMissing(document.querySelector("#cc-camera-live-img"));
    assert.match(element(".cc-camera-stage.is-error").textContent ?? "", /\.m3u8|转码/);
    assert.equal(ctx.app.cameraLive.cameraStreamURLs["cam-no-ha"], staleLanM3u8);
  });

  it("keeps playable custom URLs taking precedence over default HA proxy (#623)", async () => {
    const localMp4 = "http://127.0.0.1:8080/live.mp4";
    const customHaUrl = "http://192.168.1.50:8123/api/camera_proxy_stream/camera.override?token=tok";
    const ctx = await mountHaCameraApp({
      cameras: [
        { id: "cam-mp4", entityId: "camera.living", name: "客厅摄像机" },
        { id: "cam-ha-custom", entityId: "camera.porch", name: "门廊摄像机" },
      ],
      cameraStreamURLs: { "cam-mp4": localMp4, "cam-ha-custom": customHaUrl },
    });

    await click('[data-open-camera="cam-mp4"]');
    assert.equal(ctx.proxyStarts.length, 0);
    assert.equal(element<HTMLVideoElement>("#cc-camera-video").getAttribute("src"), localMp4);

    await click('[data-cameraswitch="cam-ha-custom"]');
    await waitFor(() => ctx.proxyStarts.length === 1 && document.querySelector("#cc-camera-live-img") !== null);
    assert.equal(ctx.proxyStarts[0]?.["path"], customHaUrl);
  });

  it("rejects saving unplayable URLs in zh-Hans and en while preserving active playback and allowing clear (#623)", async () => {
    const ctx = await mountHaCameraApp({
      cameras: [{ id: "cam-save", entityId: "camera.living", name: "客厅摄像机" }],
    });
    await click('[data-open-camera="cam-save"]');
    await waitFor(() => ctx.proxyStarts.length === 1 && document.querySelector("#cc-camera-live-img") !== null);

    await click("#btn-toggle-camera-url");
    const badM3u8 = "http://192.168.1.10:1984/api/stream.m3u8?src=cam";
    element<HTMLInputElement>("#camera-stream-url-input").value = badM3u8;
    await click("#btn-save-camera-url");

    assert.equal(ctx.app.cameraLive.cameraStreamURLs["cam-save"], undefined);
    assert.equal(ctx.app.cameraLive.liveCameraShowingURLInput, true);
    assert.equal(element<HTMLInputElement>("#camera-stream-url-input").value, badM3u8);
    assert.match(element("#camera-stream-url-error").textContent ?? "", /\.m3u8/);
    assert.equal(ctx.getProxyStops(), 0);
    assert.ok(document.querySelector("#cc-camera-live-img"));

    // Verify English copy for CSP-blocked LAN URL and RTSP.
    setLanguage("en");
    element<HTMLInputElement>("#camera-stream-url-input").value = "http://192.168.1.10:8080/mjpeg";
    await click("#btn-save-camera-url");
    assert.match(element("#camera-stream-url-error").textContent ?? "", /CSP|127\.0\.0\.1/);
    assert.equal(ctx.app.cameraLive.cameraStreamURLs["cam-save"], undefined);

    element<HTMLInputElement>("#camera-stream-url-input").value = "rtsp://192.168.1.10:554/stream1";
    await click("#btn-save-camera-url");
    assert.match(element("#camera-stream-url-error").textContent ?? "", /RTSP/i);
    assert.equal(ctx.app.cameraLive.cameraStreamURLs["cam-save"], undefined);

    // Toggling URL input clears pending error and draft (§13).
    await click("#btn-toggle-camera-url");
    assert.equal(ctx.app.cameraLive.liveCameraUrlInputError, null);
    assert.equal(ctx.app.cameraLive.liveCameraUrlDraft, null);

    // Saving a playable loopback URL succeeds, and clearing to "" restores HA proxy.
    await click("#btn-toggle-camera-url");
    element<HTMLInputElement>("#camera-stream-url-input").value = "http://localhost:8080/live.mp4";
    await click("#btn-save-camera-url");
    assertMissing(document.querySelector("#camera-stream-url-error"));
    assert.equal(ctx.app.cameraLive.liveCameraShowingURLInput, false);
    assert.equal(element<HTMLVideoElement>("#cc-camera-video").getAttribute("src"), "http://127.0.0.1:8080/live.mp4");

    await click("#btn-toggle-camera-url");
    element<HTMLInputElement>("#camera-stream-url-input").value = "";
    await click("#btn-save-camera-url");
    assert.equal(ctx.app.cameraLive.cameraStreamURLs["cam-save"], undefined);
    await waitFor(() => ctx.proxyStarts.length === 2 && document.querySelector("#cc-camera-live-img") !== null);
  });
});
