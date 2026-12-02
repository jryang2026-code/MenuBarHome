import { t } from "../core/i18n.js";
import type { DeviceCommand, DeviceIntent, SmartDevice } from "../core/models.js";
import { KIND_CHIP, type DeviceKindTag } from "./listCut.js";
import {
  isDevicePinned,
  moveInOrder,
  pinnedDeviceIds,
  type LayoutPrefs,
  type TileSize,
} from "./panelPrefs.js";
import type { PendingHighRiskConfirmation, PersistedSettings } from "./appTypes.js";
import { snapshotRoomsForHost } from "./roomOrderEditor.js";

export interface LayoutGestureHost {
  readonly root: HTMLElement;
  readonly devices: readonly SmartDevice[];
  readonly settings: PersistedSettings;
  readonly layout: LayoutPrefs;
  readonly pageKey: string;
  expandedDeviceId: string | null;
  draggingId: string | null;
  dragPointer: { x: number; y: number; grabX: number; grabY: number } | null;
  lastSwap: { slot: string; at: number } | null;
  ctxMenu: {
    x: number;
    y: number;
    deviceId?: string;
    roomTarget?: { readonly roomId: string; readonly originalName: string };
    kindTarget?: DeviceKindTag;
    roomBar?: boolean;
  } | null;
  dimPreview: { id: string; percent: number } | null;
  suppressNextClick: boolean;
  pointerIsDown: boolean;
  isEditingLayout: boolean;
  readonly pendingHighRisk: PendingHighRiskConfirmation | null;
  readonly pipeline?: {
    patchDimPreview(
      host: { readonly root: HTMLElement },
      deviceId: string,
      percent: number | null,
    ): void;
  };
  tileSize(device: SmartDevice): Exclude<TileSize, "auto">;
  applyDragOffset(): void;
  executeSingleCommand(
    device: SmartDevice,
    command: DeviceCommand,
    summary: string,
    intent?: DeviceIntent,
    readBackPower?: boolean,
  ): Promise<void>;
  render(): void;
  saveLayout(): void;
  startEditing(): void;
  swapIfNeeded(x: number, y: number): void;
}

  export function bindLayoutGestures(host: LayoutGestureHost): void {
    let press: {
      pointerId: number;
      id: string;
      x: number;
      y: number;
      timer: number;
      dimming: boolean;
      el: HTMLElement;
    } | null = null;

    const activePointerId = (): number | null => press?.pointerId ?? null;

    const isInitiatorEvent = (e: PointerEvent): boolean => {
      const currentId = activePointerId();
      return currentId !== null && (e.pointerId ?? 0) === currentId;
    };

    const beginDrag = (id: string, el: HTMLElement, x: number, y: number) => {
      const r = el.getBoundingClientRect();
      host.draggingId = id;
      host.dragPointer = { x, y, grabX: x - r.left, grabY: y - r.top };
      host.lastSwap = null;
      host.suppressNextClick = true;
    };

    host.root.addEventListener(
      "pointerdown",
      () => {
        host.pointerIsDown = true;
      },
      { capture: true },
    );
    /**
     * A cancelled gesture (pointer cancel, window blur) ends the press without sending anything: the
     * pending dim preview and the long-press timer are dropped, so the next plain click on the tile is
     * a plain click instead of a brightness write against a stale preview.
     */
    const cancelGesture = (): void => {
      host.pointerIsDown = false;
      if (press) {
        window.clearTimeout(press.timer);
        press = null;
      }
      // Both a dim preview and a reorder drag live in the rendered DOM (the preview fill and the
      // dragged card's translate/is-dragging), so dropping either needs a repaint: the release that
      // follows a cancel no longer sees a press and would not render on its own.
      const droppedPreview = host.dimPreview !== null;
      const droppedDrag = host.draggingId !== null;
      host.dimPreview = null;
      host.draggingId = null;
      host.dragPointer = null;
      host.lastSwap = null;
      host.suppressNextClick = false;
      if (droppedPreview || droppedDrag) host.render();
    };

    window.addEventListener(
      "pointerup",
      (e) => {
        if (activePointerId() !== null && !isInitiatorEvent(e)) return;
        host.pointerIsDown = false;
      },
      { capture: true },
    );
    window.addEventListener("pointercancel", (e) => {
      if (activePointerId() !== null && !isInitiatorEvent(e)) return;
      cancelGesture();
    });
    window.addEventListener("blur", cancelGesture);

    host.root.addEventListener("pointerdown", (e) => {
      if (e.button !== 0 || activePointerId() !== null) return;
      const pointerId = e.pointerId ?? 0;
      const target = e.target as HTMLElement;
      const el = target.closest<HTMLElement>("[data-tile-id]");
      if (!el || target.closest(".cc-inline-slider-wrap, .cc-hero-primary-bar, input")) return;
      const id = el.dataset.tileId as string;
      const currentPress = { pointerId, id, x: e.clientX, y: e.clientY, timer: 0, dimming: false, el };
      const powerControl = target.closest("[data-toggle-device], [data-high-risk-confirm]");
      const armed = host.pendingHighRisk;
      const awaitingConfirmation = armed?.deviceId === id && armed.expiresAtMs > Date.now();
      currentPress.timer = host.isEditingLayout || powerControl || awaitingConfirmation
        ? 0
        : window.setTimeout(() => {
            if (press !== currentPress || currentPress.dimming) return;
            beginDrag(id, el, currentPress.x, currentPress.y);
            host.startEditing();
          }, 650);
      press = currentPress;
    });

    window.addEventListener("pointermove", (e) => {
      if (!isInitiatorEvent(e)) return;
      if (!press) return;
      const dx = e.clientX - press.x;
      const dy = e.clientY - press.y;
      const moved = Math.hypot(dx, dy);
      if (host.draggingId) {
        if (host.dragPointer) { host.dragPointer.x = e.clientX; host.dragPointer.y = e.clientY; }
        host.applyDragOffset();
        const prevSlot = host.lastSwap?.slot ?? null;
        const draggedId = host.draggingId;
        host.swapIfNeeded(e.clientX, e.clientY);
        const nextSlot = host.lastSwap?.slot ?? null;
        if (nextSlot && nextSlot !== prevSlot) {
          const sep = nextSlot.lastIndexOf("|");
          const targetId = sep > 0 ? nextSlot.slice(0, sep) : "";
          const after = sep > 0 && nextSlot.slice(sep + 1) === "true";
          const draggedPinned = isDevicePinned(draggedId, host.layout);
          const targetPinned = Boolean(targetId && isDevicePinned(targetId, host.layout));
          if (draggedPinned && targetPinned) {
            const pins = pinnedDeviceIds(host.layout);
            host.layout.pinnedDeviceIds = moveInOrder(pins, pins, draggedId, targetId, after);
            host.saveLayout();
            host.render();
          }
        }
        return;
      }
      if (host.isEditingLayout) {
        if (moved > 3) {
          beginDrag(press.id, press.el, press.x, press.y);
          host.render();
        }
        return;
      }
      const dev = host.devices.find((d) => d.id === press?.id);
      const isExpanded = dev ? host.expandedDeviceId === dev.id : false;
      const canDim =
        !isExpanded &&
        dev?.kind.kind === "light" &&
        dev.isOnline &&
        dev.kind.brightnessWritable !== false;
      if (!press.dimming && moved > 8) {
        window.clearTimeout(press.timer);
        if (canDim && Math.abs(dx) > Math.abs(dy)) press.dimming = true; else { press = null; return; }
      }
      if (press.dimming) {
        const tile = host.root.querySelector<HTMLElement>(`[data-tile-id="${CSS.escape(press.id)}"]`);
        if (!tile) return;
        const r = tile.getBoundingClientRect();
        const percent = Math.max(1, Math.min(100, Math.round(((e.clientX - r.left) / r.width) * 100)));
        host.dimPreview = { id: press.id, percent };
        host.suppressNextClick = true;
        if (host.pipeline) {
          host.pipeline.patchDimPreview(host, press.id, percent);
        } else {
          host.render();
        }
      }
    });

    window.addEventListener("pointerup", (e) => {
      if (!isInitiatorEvent(e)) return;
      if (!press) return;
      window.clearTimeout(press.timer);
      const finished = press;
      press = null;
      if (host.draggingId) {
        host.draggingId = null;
        host.dragPointer = null;
        host.render();
        return;
      }
      if (finished.dimming && host.dimPreview) {
        const dev = host.devices.find((d) => d.id === finished.id);
        const percent = host.dimPreview.percent;
        host.dimPreview = null;
        if (dev && dev.kind.kind === "light" && dev.kind.brightnessWritable !== false) {
          void host.executeSingleCommand(dev, { kind: "setLightBrightness", entityId: dev.kind.entityId, percent }, t("已将{name}亮度设为 {percent}%", { name: dev.name, percent: percent }), { targetId: dev.id, operation: { kind: "brightness", percent } });
        }
      }
    });

    // A long-press or dim drag ends with a click on the card; swallow it so nothing toggles.
    host.root.addEventListener("click", (e) => {
      if (host.suppressNextClick || host.isEditingLayout) {
        if ((e.target as HTMLElement).closest("[data-tile-id]")) {
          e.stopPropagation();
          e.preventDefault();
        }
        host.suppressNextClick = false;
      }
    }, true);

    host.root.addEventListener("contextmenu", (e) => {
      const target = e.target as HTMLElement;
      const el = target.closest<HTMLElement>("[data-tile-id]");
      if (el) {
        e.preventDefault();
        host.ctxMenu = { x: e.clientX, y: e.clientY, deviceId: el.dataset.tileId as string };
        host.render();
        return;
      }
      const roomPill = target.closest<HTMLElement>(".cc-room-pill[data-room-id]");
      if (roomPill) {
        const roomId = roomPill.dataset.roomId ?? "";
        if (!roomId) return;
        e.preventDefault();
        const originalName =
          snapshotRoomsForHost(host.devices).find((r) => r.id === roomId)?.name ??
          roomPill.dataset.room ??
          roomId;
        host.ctxMenu = { x: e.clientX, y: e.clientY, roomTarget: { roomId, originalName } };
        host.render();
        return;
      }
      const kindPill = target.closest<HTMLElement>(".cc-room-pill[data-kind]");
      if (kindPill) {
        const rawKind = kindPill.dataset.kind ?? "";
        if (!rawKind || !(rawKind in KIND_CHIP)) return;
        e.preventDefault();
        host.ctxMenu = { x: e.clientX, y: e.clientY, kindTarget: rawKind as DeviceKindTag };
        host.render();
        return;
      }
      if (target.closest(".cc-room-bar")) {
        e.preventDefault();
        host.ctxMenu = { x: e.clientX, y: e.clientY, roomBar: true };
        host.render();
      }
    });
  }
