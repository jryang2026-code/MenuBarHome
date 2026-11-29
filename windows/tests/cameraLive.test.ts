import assert from "node:assert/strict";
import { afterEach, beforeEach, describe, it } from "node:test";
import { setImmediate } from "node:timers/promises";
import type { Window } from "happy-dom";

import { assertMissing } from "./dom.js";
import { closeTestWindow, element, mountTestWindow } from "./uiHarness.js";
import { MenuMijiaWindowsApp } from "../src/ui/app.js";
import { STORAGE_KEY } from "../src/ui/appConstants.js";
import { CameraLiveController } from "../src/ui/cameraLive.js";
import { DEVICE_CATEGORY_IDS } from "../src/core/capabilityManifest.js";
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
  await closeTestWindow(dom);
});

describe("CameraLiveController HA loopback proxy, rotation, HUD & B3 degrade", () => {
  it("tears down HA proxy on modal close, hide, and camera category disable", async () => {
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

    // Reopen, then disable camera category -> closes live view and stops proxy.
    live.openCameraLiveView("cam-a");
    await waitFor(() => ctx.proxyStarts.length === 2);
    const withoutCamera = DEVICE_CATEGORY_IDS.filter((c) => c !== "camera");
    assert.equal(ctx.app.setEnabledDeviceCategories(withoutCamera), true);
    assert.equal(live.activeLiveCameraId, null);
    assert.ok(ctx.getProxyStops() >= 2);
    live.openCameraLiveView("cam-a");
    assert.equal(ctx.app.replyBanner?.text, "该设备类型已关闭");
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
    const customUrl = "https://example.com/silent.mp4";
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
});
