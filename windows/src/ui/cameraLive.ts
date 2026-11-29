import { controlTargetRejectionMessage } from "../core/capabilityReferenceVerdict.js";
import { t } from "../core/i18n.js";
import { haConnectionScope, resolveDisabledHaDeviceByEntity } from "../core/miAccountControl.js";
import { cameraSupportsLiveView, type SmartDevice } from "../core/models.js";
import type { MenuMijiaWindowsApp } from "./app.js";
import { SF_ICONS } from "./appConstants.js";
import type { PersistedSettings } from "./appTypes.js";
import { computeQuarterTurnScale, renderCameraLiveModalView } from "./cameraLiveModalView.js";
import {
  getHostDualSourceState,
  isDualSourceEnabled,
  isHostHaEnabled,
  resolveHostMiSelectionState,
  type DualSourceInspectableHost,
} from "./cloudRefresh.js";
import { writeSettingsForStorage } from "./settings.js";
import { hasPendingUrlConfirmation, rejectIfControlBlockedWhileLocked } from "./speechGuard.js";
import { invokeTauriVoid } from "./transport.js";
import { tr3 } from "./undoTracker.js";

export type CameraRotationDeg = 0 | 90 | 180 | 270;

export interface HaCameraProxySession {
  readonly generation?: number;
  readonly streamUrl: string;
  readonly snapshotUrl: string;
}

export function normalizeCameraRotation(value: unknown): CameraRotationDeg {
  return value === 90 || value === 180 || value === 270 ? value : 0;
}

export function nextCameraRotation(deg: CameraRotationDeg): CameraRotationDeg {
  switch (deg) {
    case 0: return 90;
    case 90: return 180;
    case 180: return 270;
    case 270: return 0;
  }
}

export interface CameraLiveHost extends DualSourceInspectableHost {
  readonly root: HTMLElement;
  readonly settings: PersistedSettings;
  readonly devices: readonly SmartDevice[];
  readonly endpointSubmission: Promise<unknown>;
  readonly transport?: unknown;
  readonly specResolver?: unknown;
  readonly prompt?: unknown;
  readonly ctxMenu?: unknown;
  readonly isRecordingHotkey?: boolean;
  readonly activeSheet?: string;
  replyBanner: { text: string; source: string; isError?: boolean } | null;
  render(): void;
  escapeHtml(value: string): string;
  saveSettings(): void;
  shouldKeepPopoverPinned(): boolean;
  readonly pipeline?: {
    readonly cameraStandby: {
      resumeFromStandby(root: HTMLElement): void;
      enterWarmStandby(root: HTMLElement): void;
      cancel(): void;
    };
  };
}

export class CameraLiveController {
  public static readonly CAMERA_ROTATIONS_STORAGE_KEY = "menubarmijia.cameraRotations";

  private categoryEnabled = true;
  private activeLiveCameraSnapshot: SmartDevice | null = null;
  private proxyActive = false;
  private proxyGenerationCounter = 0;
  private activeProxyGeneration: number | null = null;
  private triedSnapshotFallback = false;
  private escapeKeyDisposer: (() => void) | null = null;

  public activeLiveCameraId: string | null = null;
  public liveCameraHidden = false;
  public liveCameraStreamURL: string | null = null;
  public liveCameraSnapshotURL: string | null = null;
  public liveCameraLoading = false;
  public liveCameraError: string | null = null;
  public liveCameraShowingURLInput = false;
  public cameraStreamURLs: Record<string, string> = {};
  public cameraRotations: Record<string, CameraRotationDeg> = {};
  public liveCameraMuted = true;
  public liveCameraHasAudioTrack: boolean | null = null;
  public liveCameraImgEl: HTMLImageElement | null = null;
  public liveCameraRawMediaEl: HTMLImageElement | HTMLVideoElement | null = null;
  public liveCameraToken = 0;

  constructor(public readonly host: CameraLiveHost) {
    this.cameraStreamURLs = { ...(host.settings.cameraStreamURLs ?? {}) };
    this.cameraRotations = loadPersistedCameraRotations();
  }

  public get cameraCategoryEnabled(): boolean {
    return this.categoryEnabled;
  }

  public setCameraCategoryEnabled(enabled: boolean): void {
    if (this.categoryEnabled === enabled) return;
    this.categoryEnabled = enabled;
    if (enabled) return;
    const closing = this.activeLiveCameraId !== null;
    this.closeCameraLiveView(false);
    invokeTauriVoid("stop_ha_camera_proxy");
    if (closing) this.host.render();
  }

  private resolveCameraSource(dev: SmartDevice): {
    readonly backend: "xiaomiCloud" | "homeAssistant" | "demo";
    readonly sourceDev: SmartDevice;
  } {
    const route = isDualSourceEnabled(this.host)
      ? (getHostDualSourceState(this.host)?.routes[dev.id] ??
        this.host.dualSourceCoordinator?.getLastMerged()?.routes[dev.id])
      : undefined;
    const sourceDev = route?.sourceDevice ?? dev;
    const backend: "xiaomiCloud" | "homeAssistant" | "demo" =
      route?.backend ??
      (dev.sourceBackend === "xiaomiCloud" || dev.sourceBackend === "homeAssistant"
        ? dev.sourceBackend
        : this.host.settings.connectionMode);
    return { backend, sourceDev };
  }

  private hasHigherPriorityOverlayOpen(): boolean {
    return (
      (this.host.prompt !== undefined && this.host.prompt !== null) ||
      (this.host.ctxMenu !== undefined && this.host.ctxMenu !== null) ||
      Boolean(this.host.isRecordingHotkey) ||
      (typeof this.host.activeSheet === "string" && this.host.activeSheet !== "none") ||
      hasPendingUrlConfirmation(this.host as unknown as MenuMijiaWindowsApp)
    );
  }

  private syncModalEscapeListener(): void {
    const shouldListen = this.activeLiveCameraId !== null && !this.liveCameraHidden;
    if (!shouldListen) {
      this.escapeKeyDisposer?.();
      this.escapeKeyDisposer = null;
      return;
    }
    if (this.escapeKeyDisposer) return;
    const ownerWin = this.host.root.ownerDocument?.defaultView ?? window;
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.key !== "Escape") return;
      if (this.activeLiveCameraId === null || this.liveCameraHidden || !this.host.root.isConnected) {
        this.syncModalEscapeListener();
        return;
      }
      if (this.hasHigherPriorityOverlayOpen()) return;
      event.preventDefault();
      event.stopPropagation();
      event.stopImmediatePropagation();
      this.closeCameraLiveView();
    };
    ownerWin.addEventListener("keydown", onKeyDown, true);
    this.escapeKeyDisposer = () => ownerWin.removeEventListener("keydown", onKeyDown, true);
  }

  public openCameraLiveView(
    deviceId: string,
    options?: { readonly alreadyCountedLockBlock?: boolean },
  ): void {
    if (!this.categoryEnabled) {
      this.host.replyBanner = {
        text: controlTargetRejectionMessage(
          { code: "categoryDisabled", disabledCategory: "camera" },
          this.host.settings.interfaceLanguage,
        ),
        source: t("控制失败"),
        isError: true,
      };
      this.host.render();
      return;
    }
    const dev = this.host.devices.find((d) => d.id === deviceId);
    if (!dev) {
      const state = resolveHostMiSelectionState(this.host);
      const disabledHaSnap = resolveDisabledHaDeviceByEntity(deviceId, state.knownDisabledHaDevices);
      if (disabledHaSnap) {
        const msg = controlTargetRejectionMessage(
          { code: "connectionScopeDisabled", connection: "home-assistant", scope: disabledHaSnap.scope },
          this.host.settings.interfaceLanguage,
        );
        this.host.replyBanner = { text: msg, source: t("控制失败"), isError: true };
        this.host.render();
      }
      return;
    }
    if (dev.kind.kind !== "camera" || !cameraSupportsLiveView(dev.kind)) return;
    if (this.resolveCameraSource(dev).backend === "homeAssistant" && !isHostHaEnabled(this.host)) {
      const scope = haConnectionScope(this.host.settings.haBaseURL, this.host.settings.haToken) ?? "ha:disabled";
      const msg = controlTargetRejectionMessage(
        { code: "connectionScopeDisabled", connection: "home-assistant", scope },
        this.host.settings.interfaceLanguage,
      );
      this.host.replyBanner = { text: msg, source: t("控制失败"), isError: true };
      this.host.render();
      return;
    }
    if (this.activeLiveCameraId === deviceId) {
      this.host.pipeline?.cameraStandby.resumeFromStandby(this.host.root);
      this.liveCameraHidden = false;
      this.syncModalEscapeListener();
      invokeTauriVoid("set_pin_popover", { pin: true });
      if (options?.alreadyCountedLockBlock) {
        this.liveCameraLoading = false;
        this.liveCameraError = t("屏幕已锁定，已拦截设备控制指令");
      } else if (
        dev.kind.isOn &&
        !this.liveCameraImgEl &&
        !this.liveCameraRawMediaEl &&
        !this.liveCameraLoading &&
        !this.liveCameraError
      ) {
        this.reconnectCameraLiveView();
      }
      this.host.render();
      return;
    }
    if (this.activeLiveCameraId !== null) {
      this.stopLiveTransport();
    }
    this.host.pipeline?.cameraStandby.cancel();
    this.activeLiveCameraId = dev.id;
    this.activeLiveCameraSnapshot = dev;
    this.liveCameraMuted = true;
    this.liveCameraHasAudioTrack = null;
    this.liveCameraHidden = false;
    this.syncModalEscapeListener();
    this.liveCameraError = null;
    this.liveCameraShowingURLInput = false;
    this.liveCameraStreamURL = null;
    this.liveCameraSnapshotURL = null;
    this.liveCameraLoading = false;
    this.triedSnapshotFallback = false;
    invokeTauriVoid("set_pin_popover", { pin: true });

    if (options?.alreadyCountedLockBlock) {
      this.liveCameraError = t("屏幕已锁定，已拦截设备控制指令");
    } else if (dev.kind.isOn) {
      this.startCameraPlayback(dev);
    } else if (this.host.settings.blockControlWhileLocked && window.__TAURI_INTERNALS__?.invoke) {
      void (async () => {
        if (this.activeLiveCameraId !== dev.id) return;
        await rejectIfControlBlockedWhileLocked(this.host, {
          beforeRender: () => {
            if (this.activeLiveCameraId === dev.id) {
              this.liveCameraLoading = false;
              this.liveCameraError = t("屏幕已锁定，已拦截设备控制指令");
            }
          },
        });
      })();
    }
    this.host.render();
  }

  public resolveHaCameraProxyPath(dev: SmartDevice): string | null {
    if (!isHostHaEnabled(this.host)) return null;
    const { backend, sourceDev } = this.resolveCameraSource(dev);
    if (backend !== "homeAssistant" || sourceDev.kind.kind !== "camera" || !cameraSupportsLiveView(sourceDev.kind)) {
      return null;
    }
    const snap = sourceDev.kind.snapshotPath?.trim() ?? "";
    if (snap) return snap.replace(/^\/api\/camera_proxy\//i, "/api/camera_proxy_stream/");
    const entity = sourceDev.kind.streamEntityId?.trim() ?? "";
    return entity ? `/api/camera_proxy_stream/${entity}` : null;
  }

  public resolveHaCameraStreamUrl(dev: SmartDevice): string | null {
    const rawPath = this.resolveHaCameraProxyPath(dev);
    if (!rawPath) return null;
    const streamPath = rawPath.replace(/^\/api\/camera_proxy\//i, "/api/camera_proxy_stream/");
    if (/^https?:\/\//i.test(streamPath)) return streamPath;
    const rawBase = this.host.settings.haBaseURL.trim().replace(/\/+$/, "");
    const base = /^\/api(?:\/|$)/i.test(streamPath) ? rawBase.replace(/\/api$/i, "") : rawBase;
    if (!base) return null;
    return `${base}${streamPath.startsWith("/") ? "" : "/"}${streamPath}`;
  }

  public normalizeWindowsCameraStreamUrl(rawUrl: string): string {
    return rawUrl.trim().replace(/^(https?):\/\/localhost:(\d+)(\/|$)/i, "$1://127.0.0.1:$2$3");
  }

  public needsHaCameraProxy(url: string): boolean {
    if (!window.__TAURI_INTERNALS__?.invoke) return false;
    const trimmed = url.trim();
    if (/^\/api\/camera_proxy(?:_stream)?\//i.test(trimmed)) return true;
    try {
      const parsed = new URL(trimmed);
      return (
        (parsed.protocol === "http:" || parsed.protocol === "https:") &&
        /\/api\/camera_proxy(?:_stream)?\//i.test(parsed.pathname)
      );
    } catch {
      return false;
    }
  }

  private startCameraPlayback(dev: SmartDevice, streamUrlOverride?: string | null): void {
    const customUrl = this.cameraStreamURLs[dev.id] ?? streamUrlOverride ?? null;
    if (customUrl) {
      const normalized = this.normalizeWindowsCameraStreamUrl(customUrl);
      if (this.needsHaCameraProxy(normalized)) {
        void this.startHaCameraProxy(dev.id, normalized);
      } else {
        this.liveCameraStreamURL = normalized;
        this.liveCameraSnapshotURL = null;
        this.liveCameraLoading = false;
      }
      return;
    }
    const proxyPath = this.resolveHaCameraProxyPath(dev);
    if (proxyPath && window.__TAURI_INTERNALS__?.invoke) {
      void this.startHaCameraProxy(dev.id, proxyPath);
      return;
    }
    this.liveCameraStreamURL = this.resolveHaCameraStreamUrl(dev);
    this.liveCameraSnapshotURL = null;
    this.liveCameraLoading = false;
  }

  public async startHaCameraProxy(devId: string, pathOrUrl: string): Promise<boolean> {
    const invoke = window.__TAURI_INTERNALS__?.invoke;
    if (!this.categoryEnabled || !invoke) return false;
    const token = this.liveCameraToken;
    this.liveCameraLoading = true;
    this.liveCameraError = null;
    this.liveCameraStreamURL = null;
    this.liveCameraSnapshotURL = null;
    this.triedSnapshotFallback = false;
    this.host.render();
    try {
      await this.host.endpointSubmission;
      if (this.liveCameraToken !== token || this.activeLiveCameraId !== devId || !this.categoryEnabled) {
        return false;
      }
      const generation = ++this.proxyGenerationCounter;
      this.proxyActive = true;
      this.activeProxyGeneration = generation;
      const session = await invoke<HaCameraProxySession>("start_ha_camera_proxy", {
        baseUrl: this.host.settings.haBaseURL,
        path: pathOrUrl,
        token: this.host.settings.haToken || null,
        generation,
      });
      if (this.liveCameraToken !== token || this.activeLiveCameraId !== devId || !this.categoryEnabled) {
        const staleGeneration = typeof session?.generation === "number" ? session.generation : generation;
        invokeTauriVoid("stop_ha_camera_proxy", { generation: staleGeneration });
        return false;
      }
      if (session && typeof session.streamUrl === "string" && session.streamUrl) {
        this.activeProxyGeneration = typeof session.generation === "number" ? session.generation : generation;
        this.liveCameraStreamURL = session.streamUrl;
        this.liveCameraSnapshotURL = typeof session.snapshotUrl === "string" && session.snapshotUrl
          ? session.snapshotUrl
          : null;
        this.liveCameraError = null;
        this.liveCameraLoading = false;
        this.host.render();
        this.attachLiveMedia();
        return true;
      }
      this.proxyActive = false;
      this.activeProxyGeneration = null;
      invokeTauriVoid("stop_ha_camera_proxy", {
        generation: typeof session?.generation === "number" ? session.generation : generation,
      });
      this.liveCameraError = t("实时画面连接失败，请点右上角重新连接");
      this.liveCameraLoading = false;
      this.host.render();
    } catch (err) {
      if (this.liveCameraToken === token && this.activeLiveCameraId === devId) {
        this.proxyActive = false;
        this.activeProxyGeneration = null;
        this.liveCameraStreamURL = null;
        this.liveCameraSnapshotURL = null;
        this.liveCameraError = err instanceof Error ? err.message : String(err);
        this.liveCameraLoading = false;
        this.host.render();
      }
    }
    return false;
  }

  /** Tears down the active live view immediately when closing or hiding the modal. */
  public hideCameraLiveView(): void {
    if (this.activeLiveCameraId === null) return;
    this.closeCameraLiveView();
  }

  public closeCameraLiveView(render = true): void {
    this.host.pipeline?.cameraStandby.cancel();
    this.liveCameraHidden = false;
    this.stopLiveTransport();
    this.activeLiveCameraId = null;
    this.activeLiveCameraSnapshot = null;
    this.syncModalEscapeListener();
    this.liveCameraMuted = true;
    this.liveCameraHasAudioTrack = null;
    this.liveCameraStreamURL = null;
    this.liveCameraSnapshotURL = null;
    this.liveCameraLoading = false;
    this.liveCameraError = null;
    this.liveCameraShowingURLInput = false;
    invokeTauriVoid("set_pin_popover", { pin: this.host.shouldKeepPopoverPinned() });
    if (render) this.host.render();
  }

  private carryOverCameraLiveState(fromId: string, toId: string): void {
    const copy = <T>(record: Record<string, T>): Record<string, T> | null => {
      const value = record[fromId];
      if (value === undefined || record[toId] !== undefined) return null;
      return { ...record, [toId]: value };
    };
    const rotations = copy(this.cameraRotations);
    if (rotations) {
      this.cameraRotations = rotations;
      savePersistedRecord(CameraLiveController.CAMERA_ROTATIONS_STORAGE_KEY, rotations);
    }
    const streamUrls = copy(this.cameraStreamURLs);
    if (streamUrls) {
      this.cameraStreamURLs = streamUrls;
      this.host.settings.cameraStreamURLs = { ...this.cameraStreamURLs };
      writeSettingsForStorage(this.host.settings);
    }
  }

  public retargetActiveLiveCamera(deviceId: string): boolean {
    const previousId = this.activeLiveCameraId;
    if (previousId === null) return false;
    const dev = this.host.devices.find((d) => d.id === deviceId);
    if (!dev || dev.kind.kind !== "camera" || !cameraSupportsLiveView(dev.kind)) return false;
    if (previousId === dev.id) return true;
    this.carryOverCameraLiveState(previousId, dev.id);
    const pendingStart =
      this.liveCameraLoading &&
      !this.liveCameraImgEl &&
      !this.liveCameraRawMediaEl;
    const preservedStreamUrl =
      this.cameraStreamURLs[dev.id] ?? (pendingStart ? this.liveCameraStreamURL : null);
    this.activeLiveCameraId = dev.id;
    this.activeLiveCameraSnapshot = dev;
    this.syncModalEscapeListener();
    if (pendingStart) {
      this.reconnectCameraLiveView(preservedStreamUrl);
      return true;
    }
    this.host.render();
    return true;
  }

  public activeLiveCameraUsesHomeAssistant(): boolean {
    const activeId = this.activeLiveCameraId;
    if (!activeId) return false;
    const dev =
      this.host.devices.find((d) => d.id === activeId) ??
      (this.activeLiveCameraSnapshot?.id === activeId ? this.activeLiveCameraSnapshot : undefined);
    if (!dev) {
      return (
        activeId.startsWith("ha:") ||
        activeId.startsWith("camera.") ||
        (!isDualSourceEnabled(this.host) && this.host.settings.connectionMode === "homeAssistant")
      );
    }
    return this.resolveCameraSource(dev).backend === "homeAssistant";
  }

  public closeHomeAssistantCameraLiveView(): boolean {
    if (this.activeLiveCameraId !== null && this.activeLiveCameraUsesHomeAssistant()) {
      this.closeCameraLiveView();
      return true;
    }
    return false;
  }

  public stopLiveTransport(): void {
    this.liveCameraToken += 1;
    this.triedSnapshotFallback = false;
    const imgEl = this.liveCameraImgEl;
    this.liveCameraImgEl = null;
    imgEl?.removeAttribute("src");
    imgEl?.remove();
    const rawMedia = this.liveCameraRawMediaEl;
    this.liveCameraRawMediaEl = null;
    if (rawMedia?.tagName === "VIDEO") {
      const video = rawMedia as HTMLVideoElement;
      video.pause();
      video.removeAttribute("src");
      video.load();
    } else {
      rawMedia?.removeAttribute("src");
    }
    rawMedia?.remove();
    this.liveCameraHasAudioTrack = null;
    const generation = this.activeProxyGeneration;
    this.activeProxyGeneration = null;
    if (this.proxyActive) {
      this.proxyActive = false;
      if (generation !== null) {
        invokeTauriVoid("stop_ha_camera_proxy", { generation });
      } else {
        invokeTauriVoid("stop_ha_camera_proxy");
      }
    }
  }

  public cameraRotation(deviceId: string | null = this.activeLiveCameraId): CameraRotationDeg {
    if (!deviceId) return 0;
    return normalizeCameraRotation(this.cameraRotations[deviceId]);
  }

  public rotateActiveCamera(): void {
    const id = this.activeLiveCameraId;
    if (!id) return;
    const next = nextCameraRotation(this.cameraRotation(id));
    this.cameraRotations = { ...this.cameraRotations, [id]: next };
    savePersistedRecord(CameraLiveController.CAMERA_ROTATIONS_STORAGE_KEY, this.cameraRotations);
    this.applyRotationToLiveMedia();
    this.syncCameraRotateControl();
  }

  public applyRotationToLiveMedia(): void {
    const el =
      this.liveCameraImgEl ??
      this.liveCameraRawMediaEl ??
      this.host.root.querySelector<HTMLImageElement | HTMLVideoElement>("#cc-camera-live-img, #cc-camera-video");
    if (!el) return;
    const deg = this.cameraRotation(this.activeLiveCameraId);
    el.dataset.rotation = String(deg);
    if (deg === 0) { el.style.transform = ""; return; }
    if (deg === 180) { el.style.transform = "rotate(180deg)"; return; }
    const stage = el.parentElement ?? this.host.root.querySelector<HTMLElement>(".cc-camera-stage");
    const scale = computeQuarterTurnScale(el, stage);
    el.style.transform = `rotate(${deg}deg) scale(${scale})`;
  }

  public attachLiveMedia(): void {
    const stage = this.host.root.querySelector<HTMLElement>(".cc-camera-stage");
    if (!stage) return;
    const rawMedia = stage.querySelector<HTMLImageElement | HTMLVideoElement>("#cc-camera-live-img, #cc-camera-video");
    if (!rawMedia) return;
    if (this.liveCameraRawMediaEl) {
      if (this.liveCameraRawMediaEl !== rawMedia) {
        rawMedia.replaceWith(this.liveCameraRawMediaEl);
      }
      this.applyRotationToLiveMedia();
      return;
    }
    this.liveCameraRawMediaEl = rawMedia;
    if (rawMedia.tagName === "VIDEO") {
      const updateVideoOnly = (hasAudio: boolean) => {
        if (this.liveCameraHasAudioTrack === hasAudio) return;
        this.liveCameraHasAudioTrack = hasAudio;
        if (!hasAudio) {
          (rawMedia as HTMLVideoElement).muted = true;
          this.liveCameraMuted = true;
        }
        this.host.render();
      };
      rawMedia.addEventListener("loadedmetadata", () => {
        if (this.liveCameraRawMediaEl !== rawMedia) return;
        this.applyRotationToLiveMedia();
        const tracks = (rawMedia as HTMLVideoElement & { audioTracks?: { readonly length: number } }).audioTracks;
        if (tracks !== undefined && typeof tracks.length === "number") {
          updateVideoOnly(tracks.length > 0);
        }
      });
      rawMedia.addEventListener("timeupdate", () => {
        if (this.liveCameraRawMediaEl !== rawMedia) return;
        const video = rawMedia as HTMLVideoElement & { webkitAudioDecodedByteCount?: number };
        if (typeof video.webkitAudioDecodedByteCount === "number" && video.webkitAudioDecodedByteCount > 0) {
          updateVideoOnly(true);
        }
      });
      rawMedia.addEventListener("volumechange", () => {
        if (this.liveCameraRawMediaEl !== rawMedia) return;
        const video = rawMedia as HTMLVideoElement;
        this.liveCameraMuted = video.muted || video.volume === 0;
        this.syncCameraMuteControl();
      });
    } else {
      rawMedia.addEventListener("load", () => {
        if (this.liveCameraRawMediaEl === rawMedia) this.applyRotationToLiveMedia();
      });
      rawMedia.addEventListener("error", () => {
        if (this.liveCameraRawMediaEl !== rawMedia) return;
        if (this.liveCameraSnapshotURL && !this.triedSnapshotFallback) {
          this.triedSnapshotFallback = true;
          rawMedia.src = `${this.liveCameraSnapshotURL}?_t=${Date.now()}`;
          return;
        }
        this.stopLiveTransport();
        this.liveCameraStreamURL = null;
        this.liveCameraSnapshotURL = null;
        this.liveCameraLoading = false;
        this.liveCameraError = t("实时画面连接失败，请点右上角重新连接");
        this.host.render();
      });
    }
    this.applyRotationToLiveMedia();
  }

  public reconnectCameraLiveView(streamUrlOverride?: string | null): void {
    const dev = this.host.devices.find((d) => d.id === this.activeLiveCameraId);
    if (!dev || dev.kind.kind !== "camera" || !cameraSupportsLiveView(dev.kind)) return;
    this.stopLiveTransport();
    this.liveCameraError = null;
    this.liveCameraLoading = false;
    this.liveCameraStreamURL = null;
    this.liveCameraSnapshotURL = null;
    if (dev.kind.isOn) {
      this.startCameraPlayback(dev, streamUrlOverride);
    }
    this.host.render();
  }

  public renderCameraLiveModal(): string {
    return renderCameraLiveModalView(this);
  }

  public async commitCameraStreamUrl(): Promise<void> {
    const id = this.activeLiveCameraId;
    if (!id) return;
    const input = this.host.root.querySelector<HTMLInputElement>("#camera-stream-url-input");
    const val = input?.value.trim() ?? "";
    const dev = this.host.devices.find((d) => d.id === id) ??
      (this.activeLiveCameraSnapshot?.id === id ? this.activeLiveCameraSnapshot : undefined);
    if (val) this.cameraStreamURLs[id] = val;
    else delete this.cameraStreamURLs[id];
    this.host.settings.cameraStreamURLs = { ...this.cameraStreamURLs };
    this.host.saveSettings();
    this.stopLiveTransport();
    this.liveCameraStreamURL = null;
    this.liveCameraSnapshotURL = null;
    this.liveCameraError = null;
    this.liveCameraLoading = false;
    this.liveCameraShowingURLInput = false;
    if (dev && dev.kind.kind === "camera" && dev.kind.isOn) {
      this.startCameraPlayback(dev);
    }
    this.host.render();
  }

  bindEvents(): void {
    this.syncModalEscapeListener();
    this.host.root.querySelector<HTMLElement>(".cc-camera-live-sheet")?.addEventListener("keydown", (event) => {
      if (event.key === "Escape" && !this.liveCameraHidden && !this.hasHigherPriorityOverlayOpen()) {
        event.preventDefault();
        event.stopPropagation();
        this.closeCameraLiveView();
      }
    });
    this.host.root.querySelector("#btn-close-camera-live")?.addEventListener("click", () => {
      this.closeCameraLiveView();
    });
    this.host.root.querySelector("#btn-reload-camera-live")?.addEventListener("click", () => {
      this.reconnectCameraLiveView();
    });
    this.host.root.querySelector("#btn-rotate-camera-live")?.addEventListener("click", () => {
      this.rotateActiveCamera();
    });
    this.host.root.querySelector("#cc-camera-mute")?.addEventListener("click", () => {
      const muted = !this.liveCameraMuted;
      const video = this.host.root.querySelector<HTMLVideoElement>("#cc-camera-video");
      if (video) {
        video.muted = muted;
        if (!muted && video.volume === 0) video.volume = 1;
      }
      this.liveCameraMuted = muted;
      this.syncCameraMuteControl();
    });
    this.host.root.querySelectorAll<HTMLElement>("[data-cameraswitch]").forEach((btn) => {
      btn.addEventListener("click", () => {
        const targetId = btn.dataset.cameraswitch ?? "";
        if (!targetId || targetId === this.activeLiveCameraId) return;
        this.openCameraLiveView(targetId);
      });
    });
    this.attachLiveMedia();
    this.host.root.querySelectorAll<HTMLElement>("#btn-toggle-camera-url, [data-toggle-camera-url]").forEach((btn) => {
      btn.addEventListener("click", () => {
        this.liveCameraShowingURLInput = !this.liveCameraShowingURLInput;
        this.host.render();
      });
    });
    this.host.root.querySelector("#btn-copy-camera-diag")?.addEventListener("click", () => {
      const dev = this.host.devices.find((d) => d.id === this.activeLiveCameraId);
      if (!dev || dev.kind.kind !== "camera") return;
      const redact = (raw: string) =>
        raw
          .replace(/https?:\/\/[^\s"'<>]+/gi, "<redacted-url>")
          .replace(/\b(?:\d{1,3}\.){3}\d{1,3}\b/g, "<redacted-ip>")
          .replace(/\b[0-9a-fA-F]{24,}\b/g, "<redacted-token>");
      const report = [
        "MenuBarHome Camera Diagnostics (Windows)",
        `model: ${dev.model}`,
        `online: ${dev.isOnline}`,
        `isOn: ${dev.kind.isOn}`,
        `connectionMode: ${this.host.settings.connectionMode}`,
        `hasCustomURL: ${Boolean(this.cameraStreamURLs[dev.id])}`,
        `error: ${redact(this.liveCameraError ?? "none")}`,
      ].join("\n");
      void navigator.clipboard?.writeText(report).catch(() => {});
      this.host.replyBanner = { text: t("已复制脱敏诊断信息"), source: t("摄像机诊断") };
      this.host.render();
    });
    this.host.root.querySelector("#btn-save-camera-url")?.addEventListener("click", () => {
      void this.commitCameraStreamUrl();
    });
  }

  public rotateButtonTitle(rotation: CameraRotationDeg): string {
    return rotation === 0
      ? tr3("旋转画面 90°", "旋轉畫面 90°", "Rotate video 90°")
      : tr3("旋转画面 90°（当前 {rotation}°）", "旋轉畫面 90°（目前 {rotation}°）", "Rotate video 90° (currently {rotation}°)", { rotation });
  }

  private syncCameraRotateControl(): void {
    const button = this.host.root.querySelector<HTMLElement>("#btn-rotate-camera-live");
    if (!button) return;
    const rotation = this.cameraRotation(this.activeLiveCameraId);
    const label = this.rotateButtonTitle(rotation);
    button.dataset.rotation = String(rotation);
    button.title = label;
    button.setAttribute("aria-label", label);
    button.setAttribute("aria-pressed", String(rotation !== 0));
    button.classList.toggle("is-active", rotation !== 0);
  }

  private syncCameraMuteControl(): void {
    const button = this.host.root.querySelector<HTMLElement>("#cc-camera-mute");
    if (!button) return;
    const label = t(this.liveCameraMuted ? "开启声音" : "关闭声音");
    const icon = button.querySelector<HTMLElement>("[data-camera-mute-icon]");
    const text = button.querySelector<HTMLElement>("[data-camera-mute-text]");
    if (icon) icon.innerHTML = this.liveCameraMuted ? SF_ICONS.speakerSlash : SF_ICONS.speakerWave;
    else button.innerHTML = this.liveCameraMuted ? SF_ICONS.speakerSlash : SF_ICONS.speakerWave;
    if (text) text.textContent = label;
    button.title = label;
    button.setAttribute("aria-label", label);
    button.setAttribute("aria-pressed", String(this.liveCameraMuted));
    button.classList.toggle("is-active", !this.liveCameraMuted);
  }
}

function loadRawStorageMap(key: string): Record<string, unknown> {
  try {
    const raw = globalThis.localStorage?.getItem(key);
    if (!raw) return {};
    const parsed = JSON.parse(raw) as unknown;
    return parsed && typeof parsed === "object" && !Array.isArray(parsed)
      ? (parsed as Record<string, unknown>)
      : {};
  } catch {
    return {};
  }
}

function savePersistedRecord(key: string, record: Readonly<Record<string, unknown>>): void {
  try {
    globalThis.localStorage?.setItem(key, JSON.stringify(record));
  } catch {
    // Ignore quota or sandboxed storage errors.
  }
}

function loadPersistedCameraRotations(): Record<string, CameraRotationDeg> {
  const raw = loadRawStorageMap(CameraLiveController.CAMERA_ROTATIONS_STORAGE_KEY);
  const out: Record<string, CameraRotationDeg> = {};
  for (const [id, value] of Object.entries(raw)) {
    if (value === 0 || value === 90 || value === 180 || value === 270) out[id] = value;
  }
  return out;
}
