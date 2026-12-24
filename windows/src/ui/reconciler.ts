import { resolveLanguage, tr3, type LanguagePreference } from "../core/i18n.js";
import { devicePresentsAsActive, type FacetControl, type SmartDevice } from "../core/models.js";
import { availableQuickActions } from "../core/quickActions.js";
import { sharedSensorHistoryStore, startOfLocalDayMs, startOfLocalHourMs } from "../core/sensorHistory.js";
import { getTemperatureUnit } from "../core/temperature.js";
import { normalizeSearch } from "../core/panelSearch.js";
import { getDomMorphEpoch, hasMatchingDomShape, inputKeepsDraft, morphMatchingDom, parseSingleElement, syncSvgElement } from "./dom.js";
import { syncLiquidGlassSlider } from "./liquidGlassSlider.js";
import {
  APPLE_SPRINGS,
  buildOrbBounceKeyframes,
  buildSpringSurfaceKeyframes,
  buildSpringTranslateKeyframes,
} from "./motionSpring.js";
import { renderHomeSummaryRow, renderPanel, syncStatusSubtitleDom } from "./panelView.js";
import { syncPanelSelection } from "./panelKeyboard.js";
import { syncSettingsSaveHint } from "./settingsEvents.js";
import { captureSettingsDraft, restoreSettingsDraft } from "./settingsViews.js";
import { buildPanelDeviceGridModel, renderLongTailBarHtml } from "./panelSplitTiles.js";
import { scopedKey, spans } from "./panelPrefs.js";
import { renderClassicUnifiedUpperStack } from "./activityStackView.js";
import { patchConnectionStatusFooter, resolveConnectionStatus } from "./connectionStatus.js";
import { effectivePanelHomeTitle, isConnectionsAndDiagModalOpen } from "./connectionsAndDiagView.js";
import { hasPendingUrlConfirmation, quickActionScopeDevices } from "./speechGuard.js";
import { getUnsupportedLightEffects } from "./commandDispatch.js";
import { readPanelQuickDrawerExpanded } from "./panelQuickDrawer.js";
import { kindChips, showsKindRow } from "./listCut.js";
import { syncSensorHistoryHost } from "./sensorHistoryView.js";
import { isLocalLightGroupId } from "../core/localLightGroup.js";
import type { MenuMijiaWindowsApp } from "./app.js";

export function prefersReducedMotion(): boolean {
  return (
    typeof window !== "undefined" &&
    typeof window.matchMedia === "function" &&
    window.matchMedia("(prefers-reduced-motion: reduce)").matches
  );
}

type ControlIdentityKey = string;

const SURFACE_MOTION = {
  decelerateEasing: "cubic-bezier(0, 0, 0, 1)",
  accelerateEasing: "cubic-bezier(0.7, 0, 1, 0.5)",
  linearEasing: "linear",
  fastEnterDurationMs: 167,
  dialogExitDurationMs: 150,
  menuExitDurationMs: 120,
  backdropEnterKeyframes: [{ opacity: 0 }, { opacity: 1 }] as Keyframe[],
  backdropExitKeyframes: [{ opacity: 1 }, { opacity: 0 }] as Keyframe[],
  dialogEnterKeyframes: [
    { opacity: 0, transform: "scale(1.05)" },
    { opacity: 1, transform: "scale(1)" },
  ] as Keyframe[],
  dialogExitKeyframes: [
    { opacity: 1, transform: "scale(1)" },
    { opacity: 0, transform: "scale(0.98)" },
  ] as Keyframe[],
  menuEnterKeyframes: [
    { opacity: 0, transform: "translateY(-8px)" },
    { opacity: 1, transform: "translateY(0)" },
  ] as Keyframe[],
  menuExitKeyframes: [
    { opacity: 1, transform: "translateY(0)" },
    { opacity: 0, transform: "translateY(-6px)" },
  ] as Keyframe[],
} as const;

const STATE_ONLY_DATA_ATTRS = new Set([
  "data-rotation",
  "data-copied",
  "data-tile-size",
  "data-min-c",
  "data-max-c",
  "data-keyboard-nav",
  "data-scheme",
  "data-flyout-edge",
  "data-exit-ghost",
  "data-activity-count",
  "data-activity-expanded",
  "data-sensor-metric-active",
  "data-sensor-window-active",
  "data-liquid-slider",
  "data-tick-active",
  "data-snap-step",
  "data-upper-stack",
  "data-upper-card-id",
  "data-upper-dismissible",
  "data-upper-kind",
  "data-stack-peek",
  "data-stack-dragging",
  "data-sliding-indicator",
]);

const GHOST_CLASS_RENAMES: ReadonlyArray<readonly [string, string]> = [
  ["cc-settings-sheet", "cc-settings-sheet-ghost"],
  ["cc-camera-live-sheet", "cc-camera-live-sheet-ghost"],
  ["cc-sheet", "cc-sheet-ghost"],
  ["cc-sheet-body", "cc-sheet-body-ghost"],
  ["cc-menu", "cc-menu-ghost"],
  ["cc-prompt", "cc-prompt-ghost"],
  ["cc-tile", "cc-tile-ghost"],
  ["win-notif-card", "win-notif-card-ghost"],
  ["cc-live-banner", "cc-live-banner-ghost"],
];

function hasStableControlId(id: string): boolean {
  return Boolean(id && !id.startsWith("panel-device-"));
}

function extractControlIdentityKey(el: Element): ControlIdentityKey | null {
  if (el.hasAttribute("data-exit-ghost")) return null;

  const tileId = el.getAttribute("data-tile-id");
  if (tileId) {
    return `tile:${tileId}`;
  }

  if (el.classList.contains("cc-sheet-backdrop")) {
    if (el.querySelector(".cc-camera-live-sheet")) return "overlay:sheet-backdrop:camera";
    if (el.querySelector(".cc-settings-sheet")) return "overlay:sheet-backdrop:settings";
    return "overlay:sheet-backdrop:onboarding";
  }
  if (el.classList.contains("cc-sheet")) {
    if (el.classList.contains("cc-camera-live-sheet")) return "overlay:sheet:camera";
    if (el.classList.contains("cc-settings-sheet")) return "overlay:sheet:settings";
    return "overlay:sheet:onboarding";
  }
  if (el.classList.contains("cc-menu-scrim")) return "overlay:menu-scrim";
  if (el.classList.contains("cc-menu")) {
    return el.classList.contains("cc-home-menu") ? "overlay:menu:home" : "overlay:menu:context";
  }
  if (el.classList.contains("cc-prompt-backdrop")) return "overlay:prompt-backdrop";
  if (el.classList.contains("cc-prompt")) return "overlay:prompt";
  if (el.classList.contains("cc-camera-stage")) return "slot:camera-stage";

  if (el.hasAttribute("data-notif-card")) {
    return `notif:${el.getAttribute("data-notif-card")}`;
  }
  if (el.hasAttribute("data-activity-card")) {
    return `notif:activity:${el.getAttribute("data-activity-card")}`;
  }
  if (el.hasAttribute("data-upper-card-id")) {
    return `notif:upper:${el.getAttribute("data-upper-card-id")}`;
  }
  if (el.hasAttribute("data-stack-peek")) {
    return `slot:stack-peek:${el.getAttribute("data-stack-peek")}`;
  }
  if (el.classList.contains("cc-live-banner")) return "notif:live-banner";
  if (el.hasAttribute("data-ha-error")) return "notif:ha-error";
  if (el.hasAttribute("data-mi-expiry-warning")) return "notif:mi-expiry";
  if (el.classList.contains("win-notif-card")) {
    if (el.querySelector(".cc-suggestion-row")) return "notif:pending-suggestions";
  }

  if (hasStableControlId(el.id)) return `id:${el.id}`;
  if (el.hasAttribute("data-overlay-key")) return `overlay:${el.getAttribute("data-overlay-key")}`;
  if (el.hasAttribute("data-room")) return `room:${el.getAttribute("data-room")}`;
  if (el.hasAttribute("data-kind")) return `kind:${el.getAttribute("data-kind")}`;
  if (el.hasAttribute("data-settings-tab")) return `tab:${el.getAttribute("data-settings-tab")}`;
  if (el.hasAttribute("data-settings-panel")) return `panel:${el.getAttribute("data-settings-panel")}`;

  if (el.classList.contains("cc-header")) return "slot:header";
  if (el.hasAttribute("data-activity-stack")) return "slot:activity-stack";
  if (el.hasAttribute("data-sensor-history-drawer")) {
    return `slot:sensor-history:${el.getAttribute("data-sensor-history-drawer")}`;
  }
  if (el.classList.contains("cc-scroll-area")) return "slot:scroll-area";
  if (el.classList.contains("cc-quick-strip")) return "slot:quick-strip";
  if (el.classList.contains("cc-room-bar")) return "slot:room-bar";
  if (el.classList.contains("cc-kind-scroll")) return "slot:kind-scroll";
  if (el.classList.contains("cc-tab-indicator")) return "slot:tab-indicator";
  if (el.classList.contains("cc-footer")) return "slot:footer";
  if (el.classList.contains("cc-tile-fill")) return "slot:tile-fill";
  if (el.classList.contains("cc-tile-header")) return "slot:tile-header";
  if (el.classList.contains("cc-expander-grid")) return "slot:expander-grid";
  if (el.classList.contains("cc-tile-drawer")) return "slot:tile-drawer";
  if (el.classList.contains("cc-climate-more")) return "slot:climate-more";
  if (el.tagName.toUpperCase() === "SECTION" && el.classList.contains("cc-group")) {
    const collapseKey = el.querySelector(":scope > [data-collapse]")?.getAttribute("data-collapse") ?? "rest";
    return `slot:group:${collapseKey}`;
  }

  const actionPairs: string[] = [];
  for (const attr of Array.from(el.attributes)) {
    if (attr.name.startsWith("data-") && !STATE_ONLY_DATA_ATTRS.has(attr.name)) {
      actionPairs.push(`${attr.name}=${attr.value}`);
    }
  }
  if (actionPairs.length > 0) {
    actionPairs.sort();
    return `action:${actionPairs.join("&")}`;
  }

  return null;
}

function structuralClassSignature(el: Element): string {
  for (const cls of Array.from(el.classList)) {
    if (
      cls.startsWith("is-") ||
      cls.startsWith("has-") ||
      cls.startsWith("palette-") ||
      cls.startsWith("scheme-")
    ) {
      continue;
    }
    return cls;
  }
  return "";
}

interface ReconcileOptions {
  readonly activeDraftElement?: Element | null;
  readonly protectedMediaNodes?: ReadonlySet<Element>;
}

function isProtectedCameraMedia(el: Element, options?: ReconcileOptions): boolean {
  if (el.id === "cc-camera-live-img" || el.id === "cc-camera-video") return true;
  return Boolean(options?.protectedMediaNodes?.has(el));
}

function retainsLiveCameraMediaAttr(
  isProtectedMedia: boolean,
  attrName: string,
  desired: Element,
): boolean {
  return isProtectedMedia && (attrName === "src" || attrName === "style") && !desired.hasAttribute(attrName);
}

function preservesLocalDetailsOpen(current: Element, desired: Element): boolean {
  return (
    current.tagName.toUpperCase() === "DETAILS" &&
    current.classList.contains("cc-conn-secondary") &&
    desired.classList.contains("cc-conn-secondary") &&
    current.getAttribute("data-conn-section") === desired.getAttribute("data-conn-section")
  );
}

function syncElementAttributesAndProps(
  current: Element,
  desired: Element,
  options?: ReconcileOptions,
): void {
  const tag = current.tagName.toUpperCase();
  const isRangeDraftOwner =
    tag === "INPUT" &&
    (current as HTMLInputElement).type === "range" &&
    current === options?.activeDraftElement;
  const isDraftOwner =
    isRangeDraftOwner ||
    (current === options?.activeDraftElement &&
      (tag === "INPUT" || tag === "TEXTAREA") &&
      inputKeepsDraft(current as HTMLInputElement | HTMLTextAreaElement));
  const isActiveLiquidWrap =
    current.classList.contains("cc-liquid-slider") &&
    Boolean(options?.activeDraftElement && current.contains(options.activeDraftElement));
  const isProtectedMedia = isProtectedCameraMedia(current, options);
  const keepDetailsOpen = preservesLocalDetailsOpen(current, desired);

  for (const attr of Array.from(current.attributes)) {
    if (attr.name === "value" && isDraftOwner) continue;
    if ((attr.name === "aria-valuenow" || attr.name === "aria-valuetext" || attr.name === "style") && isRangeDraftOwner) {
      continue;
    }
    if ((attr.name === "style" || attr.name === "class") && isActiveLiquidWrap) continue;
    if (attr.name === "open" && keepDetailsOpen) continue;
    if (retainsLiveCameraMediaAttr(isProtectedMedia, attr.name, desired)) {
      continue;
    }
    if (!desired.hasAttribute(attr.name)) {
      current.removeAttribute(attr.name);
    }
  }

  for (const attr of Array.from(desired.attributes)) {
    if (attr.name === "value" && isDraftOwner) continue;
    if ((attr.name === "aria-valuenow" || attr.name === "aria-valuetext" || attr.name === "style") && isRangeDraftOwner) {
      continue;
    }
    if ((attr.name === "style" || attr.name === "class") && isActiveLiquidWrap) continue;
    if (isProtectedMedia && attr.name === "src" && !attr.value) continue;
    if (current.getAttribute(attr.name) !== attr.value) {
      current.setAttribute(attr.name, attr.value);
    }
  }

  if (tag === "INPUT") {
    const currentInput = current as HTMLInputElement;
    const desiredInput = desired as HTMLInputElement;
    const desiredValue = desiredInput.getAttribute("value") ?? desiredInput.value;
    if (!isDraftOwner && currentInput.value !== desiredValue) {
      currentInput.value = desiredValue;
    }
    const desiredChecked = desiredInput.hasAttribute("checked");
    if (currentInput.checked !== desiredChecked) {
      currentInput.checked = desiredChecked;
    }
    const desiredDisabled = desiredInput.hasAttribute("disabled");
    if (currentInput.disabled !== desiredDisabled) {
      currentInput.disabled = desiredDisabled;
    }
  } else if (tag === "TEXTAREA") {
    const currentArea = current as HTMLTextAreaElement;
    const desiredArea = desired as HTMLTextAreaElement;
    if (!isDraftOwner && currentArea.value !== desiredArea.value) {
      currentArea.value = desiredArea.value;
    }
    const desiredDisabled = desiredArea.hasAttribute("disabled");
    if (currentArea.disabled !== desiredDisabled) {
      currentArea.disabled = desiredDisabled;
    }
  } else if (tag === "SELECT") {
    const currentSelect = current as HTMLSelectElement;
    const desiredSelect = desired as HTMLSelectElement;
    const desiredDisabled = desiredSelect.hasAttribute("disabled");
    if (currentSelect.disabled !== desiredDisabled) {
      currentSelect.disabled = desiredDisabled;
    }
  } else if (tag === "OPTION") {
    const currentOption = current as HTMLOptionElement;
    const desiredOption = desired as HTMLOptionElement;
    const desiredSelected = desiredOption.hasAttribute("selected");
    if (currentOption.selected !== desiredSelected) {
      currentOption.selected = desiredSelected;
    }
  } else if (tag === "DETAILS") {
    const currentDetails = current as HTMLDetailsElement;
    const desiredDetails = desired as HTMLDetailsElement;
    if (!keepDetailsOpen) {
      const desiredOpen = desiredDetails.hasAttribute("open");
      if (currentDetails.open !== desiredOpen) {
        currentDetails.open = desiredOpen;
      }
    }
  }
}

function isExitGhostNode(node: Node): boolean {
  return node.nodeType === 1 && (node as Element).hasAttribute("data-exit-ghost");
}

function nextNonGhostSibling(node: Node | null): ChildNode | null {
  let cur = node ? node.nextSibling : null;
  while (cur && isExitGhostNode(cur)) {
    cur = cur.nextSibling;
  }
  return cur;
}

function firstNonGhostChild(parent: Element): ChildNode | null {
  let cur = parent.firstChild;
  while (cur && isExitGhostNode(cur)) {
    cur = cur.nextSibling;
  }
  return cur;
}

function reconcileElementTree(
  current: Element,
  desired: Element,
  options?: ReconcileOptions,
): void {
  const tag = current.tagName.toUpperCase();
  syncElementAttributesAndProps(current, desired, options);

  if (tag === "SVG") {
    syncSvgElement(current, desired);
    return;
  }

  if (current.classList.contains("cc-camera-stage")) {
    const existingMedia = current.querySelector("#cc-camera-live-img, #cc-camera-video");
    if (existingMedia && desired.children.length === 0) {
      return;
    }
  }

  const currentNodes = Array.from(current.childNodes).filter((node) => !isExitGhostNode(node));
  const desiredNodes = Array.from(desired.childNodes);

  const keyedCurrent = new Map<ControlIdentityKey, Element>();
  const unkeyedCurrentTexts: ChildNode[] = [];
  const unkeyedCurrentBySig = new Map<string, Element[]>();
  for (const node of currentNodes) {
    if (node.nodeType === 3) {
      unkeyedCurrentTexts.push(node);
    } else if (node.nodeType === 1) {
      const el = node as Element;
      const key = extractControlIdentityKey(el);
      if (key) {
        if (!keyedCurrent.has(key)) keyedCurrent.set(key, el);
      } else {
        const cTag = el.tagName.toUpperCase();
        const sigKey = cTag === "SVG" ? "SVG" : `${cTag}|${structuralClassSignature(el)}`;
        const bucket = unkeyedCurrentBySig.get(sigKey);
        if (bucket) bucket.push(el);
        else unkeyedCurrentBySig.set(sigKey, [el]);
      }
    }
  }

  const matchedCurrent: Array<ChildNode | null> = new Array(desiredNodes.length).fill(null);
  const desiredKeys: Array<ControlIdentityKey | null> = new Array(desiredNodes.length).fill(null);
  const usedCurrent = new Set<ChildNode>();

  for (let i = 0; i < desiredNodes.length; i += 1) {
    const dNode = desiredNodes[i]!;
    if (dNode.nodeType !== 1) continue;
    const dEl = dNode as Element;
    const key = extractControlIdentityKey(dEl);
    desiredKeys[i] = key;
    if (!key) continue;
    const candidate = keyedCurrent.get(key);
    if (
      candidate &&
      !usedCurrent.has(candidate) &&
      candidate.tagName.toUpperCase() === dEl.tagName.toUpperCase()
    ) {
      matchedCurrent[i] = candidate;
      usedCurrent.add(candidate);
    }
  }

  let textCursor = 0;
  const sigCursors = new Map<string, number>();
  for (let i = 0; i < desiredNodes.length; i += 1) {
    if (matchedCurrent[i] !== null) continue;
    const dNode = desiredNodes[i]!;
    if (dNode.nodeType === 3) {
      if (textCursor < unkeyedCurrentTexts.length) {
        const candidate = unkeyedCurrentTexts[textCursor++]!;
        matchedCurrent[i] = candidate;
        usedCurrent.add(candidate);
      }
      continue;
    }
    if (dNode.nodeType === 1) {
      if (desiredKeys[i] !== null) continue;
      const dEl = dNode as Element;
      const dTag = dEl.tagName.toUpperCase();
      const sigKey = dTag === "SVG" ? "SVG" : `${dTag}|${structuralClassSignature(dEl)}`;
      const bucket = unkeyedCurrentBySig.get(sigKey);
      if (bucket) {
        const cursor = sigCursors.get(sigKey) ?? 0;
        if (cursor < bucket.length) {
          const candidate = bucket[cursor]!;
          sigCursors.set(sigKey, cursor + 1);
          matchedCurrent[i] = candidate;
          usedCurrent.add(candidate);
        }
      }
    }
  }

  for (const cNode of currentNodes) {
    if (!usedCurrent.has(cNode)) {
      if (cNode.nodeType === 1 && isProtectedCameraMedia(cNode as Element, options)) {
        continue;
      }
      cNode.remove();
    }
  }

  let cursor = firstNonGhostChild(current);
  for (let i = 0; i < desiredNodes.length; i += 1) {
    const dNode = desiredNodes[i]!;
    const match = matchedCurrent[i]!;
    if (match) {
      if (match === cursor) {
        cursor = nextNonGhostSibling(cursor);
      } else {
        current.insertBefore(match, cursor);
      }
      if (match.nodeType === 3) {
        if (match.nodeValue !== dNode.nodeValue) {
          match.nodeValue = dNode.nodeValue;
        }
      } else if (match.nodeType === 1) {
        reconcileElementTree(match as Element, dNode as Element, options);
      }
    } else {
      const clone = dNode.cloneNode(true);
      current.insertBefore(clone, cursor);
    }
  }

  if (tag === "SELECT") {
    const currentSelect = current as HTMLSelectElement;
    const desiredSelect = desired as HTMLSelectElement;
    const selectedOpt =
      Array.from(desiredSelect.options).find((opt) => opt.hasAttribute("selected")) ??
      desiredSelect.options[desiredSelect.selectedIndex];
    const targetValue = selectedOpt ? selectedOpt.value : desiredSelect.value;
    if (currentSelect.value !== targetValue) {
      currentSelect.value = targetValue;
    }
  }

  if (
    current.classList.contains("cc-liquid-slider") &&
    options?.activeDraftElement?.tagName.toUpperCase() === "INPUT" &&
    current.contains(options.activeDraftElement)
  ) {
    syncLiquidGlassSlider(
      options.activeDraftElement as HTMLInputElement,
      options.activeDraftElement.getAttribute("aria-valuetext") ?? undefined,
    );
  }
}

const SLIDING_TAB_TRACK_SELECTOR = ".cc-room-scroll, .cc-kind-scroll";

interface SlidingTrackCacheEntry {
  key: string;
  width: number | null;
  dirty: boolean;
}

const slidingTrackCache = new WeakMap<HTMLElement, SlidingTrackCacheEntry>();
const observedSlidingTracks = new WeakSet<HTMLElement>();
let sharedTrackResizeObserver: ResizeObserver | null | undefined;

function getTrackResizeObserver(): ResizeObserver | null {
  if (sharedTrackResizeObserver !== undefined) return sharedTrackResizeObserver;
  if (typeof ResizeObserver === "function") {
    sharedTrackResizeObserver = new ResizeObserver((entries) => {
      for (const entry of entries) {
        const cached = slidingTrackCache.get(entry.target as HTMLElement);
        if (cached) {
          const nextW = Math.round(entry.contentRect.width);
          if (cached.width !== nextW) cached.dirty = true;
        }
      }
    });
  } else {
    sharedTrackResizeObserver = null;
  }
  return sharedTrackResizeObserver;
}

function slidingTabSignature(el: Element): string {
  const attr =
    el.getAttribute("data-room-id") ??
    el.getAttribute("data-room") ??
    el.getAttribute("data-kind") ??
    el.getAttribute("data-settings-tab") ??
    "";
  return `${attr}=${el.textContent?.trim() ?? ""}`;
}

function slidingTrackTabKey(track: HTMLElement, active: HTMLElement): string {
  let tabSig = "";
  const children = track.children;
  for (let i = 0; i < children.length; i += 1) {
    const child = children[i]!;
    if (child.classList.contains("cc-tab-indicator")) continue;
    tabSig += `|${slidingTabSignature(child)}`;
  }
  return `${slidingTabSignature(active)}::${tabSig}`;
}

export function syncSlidingTabIndicators(
  root: ParentNode,
  options?: { readonly force?: boolean },
): void {
  const tracks: HTMLElement[] = [];
  if ("matches" in root && typeof root.matches === "function" && root.matches(SLIDING_TAB_TRACK_SELECTOR)) {
    tracks.push(root as HTMLElement);
  }
  tracks.push(...Array.from(root.querySelectorAll<HTMLElement>(SLIDING_TAB_TRACK_SELECTOR)));
  const doc = ("ownerDocument" in root ? root.ownerDocument : root) as Document | null;
  const ro = getTrackResizeObserver();
  for (const track of new Set(tracks)) {
    if (doc && !track.querySelector(":scope > .cc-tab-indicator")) {
      const indicator = doc.createElement("span");
      indicator.className = "cc-tab-indicator";
      indicator.setAttribute("aria-hidden", "true");
      track.insertBefore(indicator, track.firstChild);
    }
    const active = track.querySelector<HTMLElement>(":scope > .is-active");
    if (!active) {
      slidingTrackCache.delete(track);
      track.style.setProperty("--tab-x", "0px");
      track.style.setProperty("--tab-w", "0px");
      track.setAttribute("data-sliding-indicator", "none");
      continue;
    }
    if (ro && !observedSlidingTracks.has(track)) {
      observedSlidingTracks.add(track);
      ro.observe(track);
    }
    const key = slidingTrackTabKey(track, active);
    const cached = slidingTrackCache.get(track);
    if (
      cached &&
      !cached.dirty &&
      !options?.force &&
      cached.key === key &&
      (ro !== null || cached.width === track.clientWidth)
    ) {
      continue;
    }
    let x = active.offsetLeft, w = active.offsetWidth;
    if (w === 0) {
      const activeRect = active.getBoundingClientRect();
      if (activeRect.width > 0) {
        x = activeRect.left - track.getBoundingClientRect().left + track.scrollLeft;
        w = activeRect.width;
      }
    }
    track.style.setProperty("--tab-x", `${Math.round(x * 100) / 100}px`);
    track.style.setProperty("--tab-w", `${Math.round(w * 100) / 100}px`);
    track.setAttribute("data-sliding-indicator", w > 0 ? "ready" : "pending");
    if (w > 0) {
      slidingTrackCache.set(track, { key, width: ro ? null : track.clientWidth, dirty: false });
    } else {
      slidingTrackCache.delete(track);
    }
  }
}

function preserveSlidingTrackState(existingPopover: Element, desiredPopover: Element): void {
  for (const sel of [".cc-room-scroll:not(.cc-kind-scroll)", ".cc-kind-scroll"]) {
    const prevTrack = existingPopover.querySelector<HTMLElement>(sel);
    const nextTrack = desiredPopover.querySelector<HTMLElement>(sel);
    if (!prevTrack || !nextTrack) continue;
    const state = prevTrack.getAttribute("data-sliding-indicator");
    if (state) nextTrack.setAttribute("data-sliding-indicator", state);
    for (const prop of ["--tab-x", "--tab-w"]) {
      const val = prevTrack.style.getPropertyValue(prop);
      if (val) nextTrack.style.setProperty(prop, val);
    }
  }
}

function resolveOriginSurfaceAnim(
  originRect: DOMRect | null | undefined,
  surfaceRect: DOMRect | null | undefined,
  fallbackTx: number,
  fallbackTy: number,
  direction: "enter" | "exit",
): { readonly keyframes: Keyframe[]; readonly durationMs: number; readonly easing: string } {
  let tx = fallbackTx, ty = fallbackTy;
  if (originRect && surfaceRect && originRect.width > 0 && originRect.height > 0 && surfaceRect.width > 0 && surfaceRect.height > 0) {
    tx = Math.round((originRect.left + originRect.width / 2 - (surfaceRect.left + surfaceRect.width / 2)) * 0.18 * 100) / 100;
    ty = Math.round((originRect.top + originRect.height / 2 - (surfaceRect.top + surfaceRect.height / 2)) * 0.18 * 100) / 100;
  }
  return {
    keyframes: buildSpringSurfaceKeyframes({ tx, ty, fromScale: 0.94, direction, spec: APPLE_SPRINGS.snappy }),
    durationMs: APPLE_SPRINGS.snappy.durationMs,
    easing: SURFACE_MOTION.linearEasing,
  };
}

function animateFlipShift(el: HTMLElement, dx: number, dy: number): void {
  el.animate?.(buildSpringTranslateKeyframes(dx, dy, APPLE_SPRINGS.reveal), {
    duration: APPLE_SPRINGS.reveal.durationMs,
    easing: SURFACE_MOTION.linearEasing,
  });
}

function groupFlipKey(el: Element, index: number): string {
  const collapse = el.querySelector(":scope > [data-collapse]")?.getAttribute("data-collapse");
  if (collapse) return `collapse:${collapse}`;
  const gid = el.getAttribute("data-group-id");
  return gid ? `gid:${gid}` : `idx:${index}`;
}

function sanitizeDepartureGhost(sourceEl: HTMLElement): HTMLElement {
  const clone = sourceEl.cloneNode(true) as HTMLElement;
  const allNodes = [clone, ...Array.from(clone.querySelectorAll<HTMLElement>("*"))];
  for (const node of allNodes) {
    node.removeAttribute("id");
    for (const attr of Array.from(node.attributes)) {
      if (attr.name.startsWith("data-")) {
        node.removeAttribute(attr.name);
      }
    }
    for (const [liveClass, ghostClass] of GHOST_CLASS_RENAMES) {
      if (node.classList.contains(liveClass)) {
        node.classList.remove(liveClass);
        node.classList.add(ghostClass);
      }
    }
    const tag = node.tagName.toUpperCase();
    if (tag === "BUTTON" || tag === "INPUT" || tag === "SELECT" || tag === "TEXTAREA") {
      node.setAttribute("tabindex", "-1");
      (node as HTMLButtonElement).disabled = true;
    }
  }
  clone.setAttribute("data-exit-ghost", "true");
  clone.setAttribute("inert", "");
  (clone as HTMLElement & { inert?: boolean }).inert = true;
  clone.setAttribute("aria-hidden", "true");
  clone.style.pointerEvents = "none";
  return clone;
}

interface RegisteredRenderListener {
  readonly target: EventTarget;
  readonly type: string;
  readonly listener: EventListenerOrEventListenerObject;
  readonly capture: boolean;
}

function findEventTargetPrototype(root: Element): {
  addEventListener: typeof EventTarget.prototype.addEventListener;
} {
  let proto: object | null = Object.getPrototypeOf(root);
  while (proto && !Object.prototype.hasOwnProperty.call(proto, "addEventListener")) {
    proto = Object.getPrototypeOf(proto);
  }
  return (proto ?? root) as {
    addEventListener: typeof EventTarget.prototype.addEventListener;
  };
}

export class RenderEventScope {
  private registered: RegisteredRenderListener[] = [];
  private active = false;

  public abort(): void {
    if (this.registered.length > 0) {
      const list = this.registered.splice(0);
      for (const item of list) {
        try {
          item.target.removeEventListener(item.type, item.listener, item.capture);
        } catch {}
      }
    }
  }

  public rebind(root: HTMLElement, bindFn: () => void): void {
    this.abort();
    this.bindWithinCurrentScope(root, bindFn);
  }

  public bindWithinCurrentScope(root: HTMLElement, bindFn: () => void): void {
    if (this.active) {
      bindFn();
      return;
    }
    const registered = this.registered;
    const proto = findEventTargetPrototype(root);
    const originalAddEventListener = proto.addEventListener;
    this.active = true;

    proto.addEventListener = function scopedAddEventListener(
      this: EventTarget,
      type: string,
      listener: EventListenerOrEventListenerObject | null,
      options?: boolean | AddEventListenerOptions,
    ): void {
      const candidate = this as unknown as Element | null;
      if (
        listener &&
        candidate &&
        candidate.nodeType === 1 &&
        candidate !== root &&
        root.contains(candidate) &&
        candidate.id !== "cc-camera-live-img" &&
        candidate.id !== "cc-camera-video"
      ) {
        const capture = typeof options === "boolean" ? options : Boolean(options?.capture);
        registered.push({ target: this, type, listener, capture });
      }
      return originalAddEventListener.call(this, type, listener, options);
    };

    try {
      bindFn();
    } finally {
      this.active = false;
      proto.addEventListener = originalAddEventListener;
    }
  }
}

function hasActiveWebAnimations(ownerWin: Window & typeof globalThis): boolean {
  const proto = ownerWin.HTMLElement?.prototype;
  if (!proto || typeof proto.animate !== "function") return false;
  if ("happyDOM" in ownerWin) {
    return proto.animate !== ownerWin.Element?.prototype?.animate;
  }
  return true;
}

class CameraStandbyController {
  private activeCancel: (() => void) | null = null;

  public constructor(private readonly originRectProvider?: () => DOMRect | null) {}

  private findCameraBackdrop(root: HTMLElement): {
    backdrop: HTMLElement;
    sheet: HTMLElement;
  } | null {
    const sheet = root.querySelector<HTMLElement>(".cc-camera-live-sheet");
    const backdrop = sheet?.closest<HTMLElement>(".cc-sheet-backdrop") ?? null;
    if (!sheet || !backdrop) return null;
    return { backdrop, sheet };
  }

  public cancel(): void {
    if (this.activeCancel) {
      const fn = this.activeCancel;
      this.activeCancel = null;
      fn();
    }
  }

  public resumeFromStandby(root: HTMLElement): void {
    this.cancel();
    const pair = this.findCameraBackdrop(root);
    if (!pair) return;
    pair.backdrop.style.display = "";
    pair.backdrop.style.pointerEvents = "";
  }

  public enterWarmStandby(root: HTMLElement): void {
    this.cancel();
    const pair = this.findCameraBackdrop(root);
    if (!pair) return;
    const { backdrop, sheet } = pair;
    const ownerWin = (root.ownerDocument?.defaultView ?? window) as Window & typeof globalThis;

    if (prefersReducedMotion() || !hasActiveWebAnimations(ownerWin) || typeof sheet.animate !== "function") {
      backdrop.style.display = "none";
      backdrop.style.pointerEvents = "";
      return;
    }

    backdrop.style.display = "";
    backdrop.style.pointerEvents = "none";

    const exitAnim = resolveOriginSurfaceAnim(
      this.originRectProvider?.(),
      sheet.getBoundingClientRect(),
      0,
      10,
      "exit",
    );
    const sheetAnim = sheet.animate(exitAnim.keyframes, { duration: exitAnim.durationMs, easing: exitAnim.easing });
    sheetAnim?.finished?.catch?.(() => {});

    if (!sheetAnim || typeof sheetAnim.finished?.then !== "function") {
      backdrop.style.display = "none";
      backdrop.style.pointerEvents = "";
      return;
    }

    const backdropAnim =
      typeof backdrop.animate === "function"
        ? backdrop.animate(SURFACE_MOTION.backdropExitKeyframes as Keyframe[], {
            duration: exitAnim.durationMs,
            easing: SURFACE_MOTION.accelerateEasing,
          })
        : null;
    backdropAnim?.finished?.catch?.(() => {});

    let settled = false;
    const timer = window.setTimeout(() => finish(true), exitAnim.durationMs + 60);
    const finish = (applyDisplayNone: boolean) => {
      if (settled) return;
      settled = true;
      window.clearTimeout(timer);
      if (this.activeCancel === cancelFn) {
        this.activeCancel = null;
      }
      try {
        sheetAnim.cancel?.();
        backdropAnim?.cancel?.();
      } catch {}
      backdrop.style.pointerEvents = "";
      if (applyDisplayNone) {
        backdrop.style.display = "none";
      }
    };
    const cancelFn = () => finish(false);
    this.activeCancel = cancelFn;

    void sheetAnim.finished.then(
      () => finish(true),
      () => finish(true),
    );
  }
}

export function syncDocumentLanguage(
  doc: Document | null | undefined,
  preference: LanguagePreference,
): "zh-CN" | "zh-TW" | "en" {
  const navLangs =
    typeof window !== "undefined" && window.navigator?.languages
      ? window.navigator.languages
      : typeof navigator !== "undefined"
        ? navigator.languages
        : [];
  const resolved = resolveLanguage(preference, navLangs);
  const langTag: "zh-CN" | "zh-TW" | "en" =
    resolved === "zh-Hant" ? "zh-TW" : resolved === "en" ? "en" : "zh-CN";
  if (doc?.documentElement) {
    doc.documentElement.lang = langTag;
  }
  return langTag;
}

interface LayerSnapshot {
  readonly activeSheet: string | null;
  readonly expandedDeviceId: string | null;
  readonly isCameraOpen: boolean;
  readonly cameraDeviceId: string | null;
  readonly isMenuOpen: boolean;
  readonly isPromptOpen: boolean;
}

function isSheetOpen(sheet: string | null | undefined): boolean {
  return Boolean(sheet && sheet !== "none");
}

interface StagedDepartureGhost {
  readonly ghost: HTMLElement;
  readonly rect: DOMRect;
  readonly keyframes: readonly Keyframe[];
  readonly durationMs: number;
  readonly easing?: string;
  readonly zIndex: string;
}

function selectorForTriggerElement(el: Element | null, root: HTMLElement): string | null {
  if (!el || !root.contains(el) || el === root) return null;
  const target = el.closest<HTMLElement>("button, [tabindex], summary, input, select, textarea") ?? (el as HTMLElement);
  if (hasStableControlId(target.id)) {
    return `#${target.id}`;
  }
  const priorityAttrs = [
    "data-expand-device",
    "data-body-device",
    "data-toggle-device",
    "data-open-camera",
    "data-tile-id",
    "data-room",
    "data-kind",
    "data-settings-tab",
  ];
  for (const attr of priorityAttrs) {
    const val = target.getAttribute(attr);
    if (val !== null) {
      return `[${attr}="${val.replace(/"/g, '\\"')}"]`;
    }
  }
  return null;
}

export class PanelRenderPipeline {
  public readonly eventScope = new RenderEventScope();
  public readonly cameraStandby = new CameraStandbyController(
    () => this.layerOriginRects.get("camera") ?? null,
  );

  private prevLayers: LayerSnapshot = {
    activeSheet: null,
    expandedDeviceId: null,
    isCameraOpen: false,
    cameraDeviceId: null,
    isMenuOpen: false,
    isPromptOpen: false,
  };
  private hasRenderedOnce = false;
  private focusOrigins = new Map<string, string>();
  private layerOriginRects = new Map<"sheet" | "camera", DOMRect>();
  private lastTriggerCapture: { readonly rect: DOMRect; readonly timestampMs: number } | null = null;
  private activeGhostCleanups = new Set<() => void>();
  private activeExpanderCleanups = new Map<string, () => void>();
  private rootCleanups = new Set<() => void>();
  private boundTriggerRoots = new WeakSet<HTMLElement>();
  private lastFastChromeKey: string | null = null;
  private lastFastTopologyKey: string | null = null;
  private lastTileStateKeys = new Map<string, string>();
  private lastFastHomeSummaryHtml: string | null = null;
  private lastFastAllOffHtml: string | null = null;
  private lastFastAllOffHelper: string | null = null;
  private lastSensorWindowAnchor: string | null = null;
  private lastOwnedMorphEpoch = -1;

  public recordTriggerOrigin(trigger: Element | DOMRect | null | undefined): void {
    if (!trigger) return;
    const rect = "getBoundingClientRect" in trigger && typeof trigger.getBoundingClientRect === "function"
      ? trigger.getBoundingClientRect()
      : (trigger as DOMRect);
    if (rect.width > 0 && rect.height > 0) this.lastTriggerCapture = { rect, timestampMs: Date.now() };
  }

  private ensureRootListeners(root: HTMLElement): void {
    if (this.boundTriggerRoots.has(root)) return;
    this.boundTriggerRoots.add(root);
    const onTrigger = (event: Event) => {
      const target = (event.target as Element | null)?.closest?.(
        "button, [data-open-camera], [data-expand-device], [data-body-device], [data-tile-id], [tabindex], summary",
      );
      if (target && root.contains(target)) this.recordTriggerOrigin(target);
    };
    const ownerWin = root.ownerDocument?.defaultView, onResize = () => syncSlidingTabIndicators(root, { force: true });
    root.addEventListener("pointerdown", onTrigger, true);
    root.addEventListener("click", onTrigger, true);
    ownerWin?.addEventListener("resize", onResize);
    this.rootCleanups.add(() => {
      root.removeEventListener("pointerdown", onTrigger, true);
      root.removeEventListener("click", onTrigger, true);
      ownerWin?.removeEventListener("resize", onResize);
      this.boundTriggerRoots.delete(root);
    });
  }

  private captureLayerOriginRect(layerKey: "sheet" | "camera", scope: ParentNode | null, fallbackSelector: string): void {
    if (this.lastTriggerCapture && Date.now() - this.lastTriggerCapture.timestampMs <= 600) {
      this.layerOriginRects.set(layerKey, this.lastTriggerCapture.rect);
      this.lastTriggerCapture = null;
      return;
    }
    if (!scope) return;
    try {
      const rect = scope.querySelector<HTMLElement>(fallbackSelector)?.getBoundingClientRect();
      if (rect && rect.width > 0 && rect.height > 0) this.layerOriginRects.set(layerKey, rect);
    } catch {}
  }

  private mountCollapsingExpander(tileEl: HTMLElement, tileId: string, clone: HTMLElement): void {
    this.activeExpanderCleanups.get(tileId)?.();
    clone.classList.remove("is-collapsed");
    clone.style.transition = "none";
    tileEl.appendChild(clone);
    void clone.offsetHeight;
    clone.style.removeProperty("transition");
    clone.classList.add("is-collapsed");
    let cleaned = false;
    const cleanup = () => {
      if (cleaned) return;
      cleaned = true;
      window.clearTimeout(timer);
      clone.removeEventListener("transitionend", onEnd);
      this.activeGhostCleanups.delete(cleanup);
      if (this.activeExpanderCleanups.get(tileId) === cleanup) this.activeExpanderCleanups.delete(tileId);
      clone.remove();
    };
    const onEnd = (event: Event) => {
      if (event.target !== clone) return;
      const prop = (event as TransitionEvent).propertyName;
      if (typeof prop === "string" && prop !== "" && prop !== "grid-template-rows") return;
      cleanup();
    };
    const timer = window.setTimeout(cleanup, 420);
    (timer as unknown as { unref?: () => void })?.unref?.();
    clone.addEventListener("transitionend", onEnd);
    this.activeGhostCleanups.add(cleanup);
    this.activeExpanderCleanups.set(tileId, cleanup);
  }

  public recordFocusOrigin(
    layerKey: string,
    explicitTrigger?: Element | string | null,
    root?: HTMLElement,
  ): void {
    if (typeof explicitTrigger === "string" && explicitTrigger) {
      this.focusOrigins.set(layerKey, explicitTrigger);
      return;
    }
    if (explicitTrigger && typeof explicitTrigger === "object" && "nodeType" in explicitTrigger && root) {
      const sel = selectorForTriggerElement(explicitTrigger, root);
      if (sel) {
        this.focusOrigins.set(layerKey, sel);
      }
    }
  }

  public restoreFocusOrigin(root: HTMLElement, layerKey: string, fallbackSelector?: string): boolean {
    const selector = this.focusOrigins.get(layerKey) ?? fallbackSelector ?? null;
    this.focusOrigins.delete(layerKey);
    const candidates = [selector, fallbackSelector].filter((s): s is string => Boolean(s));
    for (const sel of candidates) {
      try {
        const target = root.querySelector<HTMLElement>(sel);
        if (target && typeof target.focus === "function") {
          target.focus();
          return true;
        }
      } catch {}
    }
    return false;
  }

  public clearTransientState(): void {
    for (const cleanup of Array.from(this.activeGhostCleanups)) {
      cleanup();
    }
    this.activeGhostCleanups.clear();
    this.activeExpanderCleanups.clear();
    for (const cleanup of Array.from(this.rootCleanups)) {
      cleanup();
    }
    this.rootCleanups.clear();
    this.cameraStandby.cancel();
    this.focusOrigins.clear();
    this.layerOriginRects.clear();
    this.lastTriggerCapture = null;
    this.hasRenderedOnce = false;
    this.lastFastChromeKey = null;
    this.lastFastTopologyKey = null;
    this.lastTileStateKeys.clear();
    this.lastFastHomeSummaryHtml = null;
    this.lastFastAllOffHtml = null;
    this.lastFastAllOffHelper = null;
    this.lastOwnedMorphEpoch = -1;
    this.prevLayers = {
      activeSheet: null,
      expandedDeviceId: null,
      isCameraOpen: false,
      cameraDeviceId: null,
      isMenuOpen: false,
      isPromptOpen: false,
    };
  }

  public patchPopover(
    host: MenuMijiaWindowsApp,
    popoverClass: string,
    innerContent: string,
    extraPopoverAttrs?: Readonly<Record<string, string | null>>,
  ): void {
    const existingPopover = host.root.querySelector<HTMLElement>(":scope > .cc-popover");
    const heldAllOff = existingPopover?.querySelector<HTMLElement>("#btn-all-off.is-holding") ?? null;
    const attrParts: string[] = [];
    if (extraPopoverAttrs) {
      for (const [name, value] of Object.entries(extraPopoverAttrs)) {
        if (value !== null && value !== undefined) {
          attrParts.push(`${name}="${host.escapeHtml(value)}"`);
        }
      }
    }
    const attrSuffix = attrParts.length > 0 ? ` ${attrParts.join(" ")}` : "";
    const desiredPopover = parseSingleElement(
      `<div class="${popoverClass}"${attrSuffix}>${innerContent}</div>`,
    );

    this.eventScope.abort();

    if (existingPopover && desiredPopover) {
      for (const preservedAttr of ["data-keyboard-nav", "data-flyout-edge"]) {
        if (
          existingPopover.hasAttribute(preservedAttr) &&
          !desiredPopover.hasAttribute(preservedAttr)
        ) {
          desiredPopover.setAttribute(
            preservedAttr,
            existingPopover.getAttribute(preservedAttr) ?? "",
          );
        }
      }
      const activeElement = host.root.ownerDocument.activeElement;
      const activeDraggingRange = host.pointerIsDown
        ? existingPopover.querySelector<HTMLInputElement>(".cc-liquid-slider.is-dragging input.cc-range")
        : null;
      const activeDraftElement =
        activeDraggingRange ??
        (activeElement &&
        existingPopover.contains(activeElement) &&
        (activeElement.tagName === "INPUT" || activeElement.tagName === "TEXTAREA") &&
        inputKeepsDraft(activeElement as HTMLInputElement | HTMLTextAreaElement)
          ? activeElement
          : null);
      const protectedMediaNodes = new Set<Element>();
      if (host.cameraLive.liveCameraImgEl) protectedMediaNodes.add(host.cameraLive.liveCameraImgEl);
      if (host.cameraLive.liveCameraRawMediaEl) protectedMediaNodes.add(host.cameraLive.liveCameraRawMediaEl);
      preserveSlidingTrackState(existingPopover, desiredPopover);

      if (!activeDraftElement && protectedMediaNodes.size === 0 && hasMatchingDomShape(existingPopover, desiredPopover)) {
        morphMatchingDom(existingPopover, desiredPopover);
      } else {
        reconcileElementTree(existingPopover, desiredPopover, {
          activeDraftElement,
          protectedMediaNodes,
        });
      }
      if (heldAllOff && heldAllOff.parentNode) {
        const freshAllOff = heldAllOff.cloneNode(true) as HTMLElement;
        freshAllOff.classList.remove("is-holding");
        heldAllOff.parentNode.replaceChild(freshAllOff, heldAllOff);
      }
    } else if (desiredPopover) {
      host.root.replaceChildren(desiredPopover);
    } else {
      host.root.innerHTML = `<div class="${popoverClass}"${attrSuffix}>${innerContent}</div>`;
    }
  }

  public patchDimPreview(
    host: { readonly root: HTMLElement },
    deviceId: string,
    percent: number | null,
  ): void {
    const escaped = deviceId.replace(/\\/g, "\\\\").replace(/"/g, '\\"');
    let tile: HTMLElement | null = null;
    try {
      tile = host.root.querySelector<HTMLElement>(`[data-tile-id="${escaped}"]`);
    } catch {
      for (const candidate of host.root.querySelectorAll<HTMLElement>("[data-tile-id]")) {
        if (candidate.getAttribute("data-tile-id") === deviceId) {
          tile = candidate;
          break;
        }
      }
    }
    if (!tile) return;

    let fillEl = tile.querySelector<HTMLElement>(".cc-tile-fill");

    if (percent === null) {
      tile.classList.remove("is-dimming");
      this.lastTileStateKeys.delete(deviceId);
      return;
    }

    tile.classList.add("is-dimming");
    this.lastTileStateKeys.delete(deviceId);
    if (percent > 0) {
      if (!fillEl) {
        fillEl = tile.ownerDocument.createElement("span");
        fillEl.className = "cc-tile-fill";
        tile.insertBefore(fillEl, tile.firstChild);
      }
      fillEl.setAttribute("style", `width:${percent}%;--fill-scale:${(percent / 100).toFixed(3)}`);
    } else if (fillEl) {
      fillEl.remove();
    }

    const statusEl = tile.querySelector<HTMLElement>(".cc-tile-status");
    if (statusEl) {
      const label = `${percent}%`;
      statusEl.textContent = label;
      statusEl.setAttribute("title", label);
    }
  }

  public updateSliderThumbBadge(slider: HTMLInputElement, text: string, visible: boolean): void {
    const parent = slider.parentElement;
    if (!parent) return;
    let badge = parent.querySelector<HTMLElement>(".cc-slider-thumb-badge");
    if (!visible) {
      if (badge) {
        badge.classList.remove("is-visible");
        badge.setAttribute("aria-hidden", "true");
      }
      return;
    }
    if (!badge) {
      badge = slider.ownerDocument.createElement("span");
      badge.className = "cc-slider-thumb-badge";
      badge.setAttribute("aria-hidden", "true");
      parent.appendChild(badge);
    }
    const min = Number(slider.min || "0");
    const max = Number(slider.max || "100");
    const val = Number(slider.value || "0");
    const ratio = max > min ? Math.max(0, Math.min(1, (val - min) / (max - min))) : 0;
    const leftPct =
      slider.offsetWidth > 0 && parent.clientWidth > 0
        ? ((slider.offsetLeft + 8 + ratio * Math.max(0, slider.offsetWidth - 16)) / parent.clientWidth) * 100
        : ratio * 100;
    badge.textContent = text;
    badge.classList.add("is-visible");
    badge.style.setProperty("--thumb-ratio", ratio.toFixed(4));
    badge.style.setProperty("--thumb-left", `${leftPct.toFixed(2)}%`);
    badge.style.left = `${leftPct.toFixed(2)}%`;
  }

  private snapshotLayers(host: MenuMijiaWindowsApp): LayerSnapshot {
    return {
      activeSheet: host.activeSheet,
      expandedDeviceId: host.expandedDeviceId,
      isCameraOpen:
        host.cameraLive.activeLiveCameraId !== null &&
        !host.cameraLive.liveCameraHidden,
      cameraDeviceId: host.cameraLive.activeLiveCameraId,
      isMenuOpen: host.isHomeMenuOpen || host.ctxMenu !== null,
      isPromptOpen: host.prompt !== null,
    };
  }

  private mountDepartureGhost(popover: HTMLElement, staged: StagedDepartureGhost): void {
    const popoverRect = popover.getBoundingClientRect();
    const { ghost, rect, keyframes, durationMs, zIndex } = staged;
    ghost.style.position = "absolute";
    ghost.style.top = `${Math.max(0, rect.top - popoverRect.top)}px`;
    ghost.style.left = `${Math.max(0, rect.left - popoverRect.left)}px`;
    if (rect.width > 0) ghost.style.width = `${rect.width}px`;
    if (rect.height > 0) ghost.style.height = `${rect.height}px`;
    ghost.style.pointerEvents = "none";
    ghost.style.zIndex = zIndex;

    popover.appendChild(ghost);
    const anim = ghost.animate(keyframes as Keyframe[], {
      duration: durationMs,
      easing: staged.easing ?? SURFACE_MOTION.accelerateEasing,
      fill: "forwards",
    });
    anim?.finished?.catch?.(() => {});

    if (!anim || typeof anim.finished?.then !== "function") {
      ghost.remove();
      return;
    }

    let cleaned = false;
    const timer = window.setTimeout(() => cleanup(), durationMs + 60);
    const cleanup = () => {
      if (cleaned) return;
      cleaned = true;
      window.clearTimeout(timer);
      this.activeGhostCleanups.delete(cleanup);
      try {
        anim.cancel?.();
      } catch {}
      ghost.remove();
    };
    this.activeGhostCleanups.add(cleanup);
    void anim.finished.then(cleanup, cleanup);
  }

  private readonly facetStaticSigCache = new WeakMap<FacetControl, string>();

  private fastValueSig(value: unknown): string {
    if (value === null) return "N";
    if (value === undefined) return "U";
    const t = typeof value;
    if (t === "string") return `s:${value}`;
    if (t === "number" || t === "boolean") return String(value);
    if (Array.isArray(value)) {
      let out = "[";
      for (let i = 0; i < value.length; i += 1) {
        if (i > 0) out += ",";
        out += this.fastValueSig(value[i]);
      }
      return out + "]";
    }
    if (t === "object") {
      const obj = value as Record<string, unknown>;
      let out = "{";
      let first = true;
      for (const k in obj) {
        if (!first) out += "|";
        first = false;
        out += `${k}=${this.fastValueSig(obj[k])}`;
      }
      return out + "}";
    }
    return "";
  }

  private fastFacetStaticSig(facet: FacetControl): string {
    const cached = this.facetStaticSigCache.get(facet);
    if (cached !== undefined) return cached;
    const sig = [
      facet.id,
      facet.kind,
      facet.name,
      facet.title ?? "",
      facet.serviceName,
      facet.unit ?? "",
      facet.scale ?? "",
      this.fastValueSig(facet.options),
      this.fastValueSig(facet.range),
      facet.isWritable ? "1" : "0",
      facet.writesByDefault ? "1" : "0",
      facet.isHighValue ? "1" : "0",
      this.fastValueSig(facet.target),
      this.fastValueSig(facet.arguments),
      facet.portionArgumentIndex ?? "",
      facet.isConfirmedWrite ? "1" : "0",
    ].join("\x1e");
    this.facetStaticSigCache.set(facet, sig);
    return sig;
  }

  private fastFacetsSig(facets: readonly FacetControl[] | undefined): string {
    if (!facets || facets.length === 0) return "";
    let out = "";
    for (let i = 0; i < facets.length; i += 1) {
      const f = facets[i]!;
      if (i > 0) out += "\x1d";
      out += `${this.fastFacetStaticSig(f)}=${this.fastValueSig(f.value)}:${f.fedToday ?? ""}`;
    }
    return out;
  }

  private fastKindSig(kind: SmartDevice["kind"]): string {
    switch (kind.kind) {
      case "light":
        return `L|${kind.entityId}|${kind.isOn ? 1 : 0}|${kind.brightnessPercent ?? ""}|${kind.colorTempKelvin ?? ""}|${kind.hueDegrees ?? ""}|${kind.minKelvin}|${kind.maxKelvin}|${kind.currentEffect ?? ""}|${kind.availableEffects?.join(",") ?? ""}|${kind.powerWritable === false ? 0 : 1}|${kind.brightnessWritable === false ? 0 : 1}|${kind.colorWritable === false ? 0 : 1}`;
      case "sensor":
        return `S|${kind.temperature ?? ""}|${kind.humidity ?? ""}|${kind.battery ?? ""}|${kind.statusText ?? ""}|${kind.alertKind ?? ""}|${kind.safetyObservations ? this.fastValueSig(kind.safetyObservations) : ""}`;
      case "plug":
        return `P|${kind.switchEntityId}|${kind.isOn ? 1 : 0}|${kind.powerWatts ?? ""}|${kind.energyKwh ?? ""}|${kind.childLockEntityId ?? ""}|${kind.isChildLocked ? 1 : 0}|${kind.powerWritable === false ? 0 : 1}|${kind.countsInTotalPower === false ? 0 : 1}`;
      case "climate":
        return `C|${kind.entityId}|${kind.isOn ? 1 : 0}|${kind.hvacMode}|${kind.availableModes?.join(",") ?? ""}|${kind.targetTemperature}|${kind.currentTemperature ?? ""}|${kind.minTemp}|${kind.maxTemp}|${kind.step}|${kind.fanMode ?? ""}|${kind.availableFanModes?.join(",") ?? ""}|${kind.swingMode ?? ""}|${kind.availableSwingModes?.join(",") ?? ""}|${kind.powerWritable === false ? 0 : 1}|${kind.temperatureWritable === false ? 0 : 1}`;
      case "fan":
        return `F|${kind.entityId}|${kind.isOn ? 1 : 0}|${kind.percentage ?? ""}|${kind.presetMode ?? ""}|${kind.availablePresetModes?.join(",") ?? ""}|${kind.isOscillating ?? ""}|${kind.pm25Density ?? ""}|${kind.airQuality ?? ""}|${kind.temperature ?? ""}|${kind.humidity ?? ""}|${kind.filterLifePercent ?? ""}|${kind.powerWritable === false ? 0 : 1}|${kind.speedWritable === false ? 0 : 1}|${kind.swingWritable === false ? 0 : 1}`;
      default:
        return this.fastValueSig(kind);
    }
  }

  private currentSensorWindowAnchor(): string {
    const nowMs = Date.now();
    return `${startOfLocalHourMs(nowMs)}:${startOfLocalDayMs(nowMs)}`;
  }

  private deviceFastStateKey(
    host: MenuMijiaWindowsApp,
    device: SmartDevice,
    span: number,
    sensorWindowAnchor = this.currentSensorWindowAnchor(),
  ): string {
    let sensorSig = "";
    if (device.kind.kind === "sensor") {
      const store = sharedSensorHistoryStore();
      sensorSig = `${store.connectionScope}:${store.deviceRevision(device.id)}:${sensorWindowAnchor}`;
    }
    const unsupported =
      device.kind.kind === "light" ? getUnsupportedLightEffects(host, device.id) : null;
    const unsupportedSig =
      unsupported && unsupported.size > 0 ? [...unsupported].sort().join(",") : "";
    const dimPct = host.dimPreview?.id === device.id ? host.dimPreview.percent : -1;
    let localGroupSig = "";
    if (isLocalLightGroupId(device.id)) {
      const group = host.localLightGroups.find((g) => g.id === device.id);
      const state = group ? host.localLightGroupState(group) : null;
      if (group && state) {
        const memberSig = state.members
          .map((m) => {
            const alias = host.layout.aliases[m.id]?.trim() || m.name;
            const active = m.isOnline && devicePresentsAsActive(m, false) ? "1" : "0";
            return `${m.id}:${m.isOnline ? "1" : "0"}:${active}:${alias}`;
          })
          .join(",");
        localGroupSig = `${group.name}|${group.hideMembers ? "1" : "0"}|${group.memberIds.join(",")}|${state.subtitle}|${state.onCount}/${state.onlineCount}/${state.missingMemberIds.length}/${state.ineligibleMemberIds.length}|${memberSig}`;
      } else {
        localGroupSig = "missing";
      }
    }
    return [
      device.id,
      device.name,
      device.roomId,
      device.roomName,
      device.model,
      device.isOnline ? "1" : "0",
      device.sourceBackend ?? "",
      device.accountId ?? "",
      device.accountLabel ?? "",
      device.pinnedBackend ?? "",
      device.fallbackActive ? "1" : "0",
      device.fallbackLabel ?? "",
      device.telemetryStale ? "1" : "0",
      device.isSharedHome ? "1" : "0",
      this.fastKindSig(device.kind),
      this.fastFacetsSig(host.deviceFacets[device.id]),
      host.waitingDeviceIds.has(device.id) ? "1" : "0",
      String(dimPct),
      String(span),
      host.panelSearch.selectedDeviceId === device.id ? "1" : "0",
      unsupportedSig,
      sensorSig,
      localGroupSig,
    ].join("\x1f");
  }

  private canUseFastPathBase(host: MenuMijiaWindowsApp): boolean {
    return !(
      host.isStandaloneSettingsWindow ||
      host.isEditingLayout ||
      host.activeSheet !== "none" ||
      host.expandedDeviceId !== null ||
      host.cameraLive.activeLiveCameraId !== null ||
      host.isHomeMenuOpen ||
      host.ctxMenu !== null ||
      host.prompt !== null ||
      hasPendingUrlConfirmation(host) ||
      isConnectionsAndDiagModalOpen(host) ||
      host.isRoomBrowseMenuOpen ||
      host.pointerIsDown ||
      host.draggingId !== null ||
      host.panelSearch.query.trim() !== "" ||
      host.pendingDiffPreview !== null ||
      host.pendingSuggestions.length > 0 ||
      host.pendingHighRisk !== null ||
      host.lastUndoAction !== null ||
      host.replyBanner !== null ||
      host.haConnectionError !== null ||
      host.animateEntrance ||
      this.activeGhostCleanups.size > 0 ||
      this.activeExpanderCleanups.size > 0 ||
      renderClassicUnifiedUpperStack(host) !== ""
    );
  }

  private buildFastChromeInfo(host: MenuMijiaWindowsApp): {
    readonly chromeKey: string;
    readonly homeSummaryHtml: string;
    readonly allOffHtml: string;
    readonly allOffHelper: string;
  } {
    const kChips = kindChips(host.devices, host.listCut, host.settings.hideOfflineDevices, {
      layout: host.layout,
      hasVisibleLocalLightGroup: host.hasAnyVisibleLocalLightGroup,
    });
    const status = resolveConnectionStatus(host);
    const allOffHtml = host.renderAllOffControl();
    const allOffHelper = allOffHtml ? host.allOffHelperText() : "";
    const homeSummaryHtml = renderHomeSummaryRow(host);
    const quickActionKeys =
      host.settings.showQuickActionsBar && host.settings.connectionMode !== "demo"
        ? availableQuickActions(quickActionScopeDevices(host)).map((a) => `${a.id}:${a.tint}:${a.command}:${a.title}`)
        : null;
    const chromeKey = JSON.stringify([
      host.settings.connectionMode,
      host.effectiveAppearance,
      host.settings.panelOpacity,
      host.settings.isCompactGridMode,
      host.settings.hideOfflineDevices,
      host.settings.interfaceLanguage,
      host.settings.showQuickActionsBar,
      quickActionKeys,
      host.settings.showHomeSummaryRow,
      getTemperatureUnit(),
      host.isEditingLayout,
      host.classicStatusSummaryParts.isInteractive,
      host.listCut,
      readPanelQuickDrawerExpanded(),
      host.devices.length === 0 ? host.isSyncingCloud : false,
      host.availableUpdate?.version ?? "",
      host.settings.miSession !== null,
      host.isResolvingIntent,
      host.cloudValuesStale,
      host.lastMiCloudSyncFailed,
      host.miSessionExpired,
      host.connectionDetailsOpen,
      effectivePanelHomeTitle(host),
      host.roomOptions.map((r) => `${r.id}:${r.name}`),
      kChips,
      showsKindRow(kChips, host.listCut),
      host.scenes.map((s) => `${s.id}:${s.name}`),
      host.layout.hiddenDeviceIds ?? null,
      host.layout.pinnedDeviceIds ?? null,
      host.layout.aliases,
      status.tone,
      status.text,
      status.action?.kind ?? "",
      status.action?.label ?? "",
      Boolean(allOffHtml),
      Boolean(homeSummaryHtml),
    ]);
    return { chromeKey, homeSummaryHtml, allOffHtml, allOffHelper };
  }

  private captureDeviceStateFastSnapshot(
    host: MenuMijiaWindowsApp,
    requireChromeMatch = false,
  ): {
    readonly chromeKey: string;
    readonly topologyKey: string;
    readonly homeSummaryHtml: string;
    readonly allOffHtml: string;
    readonly allOffHelper: string;
    readonly longTailHtml: string;
    readonly offlineSummary: string;
    readonly sensorWindowAnchor: string;
    readonly renders: Array<{ readonly device: SmartDevice; readonly span: number; readonly index: number; readonly stateKey: string }>;
  } | null {
    if (!this.canUseFastPathBase(host)) return null;
    const chrome = this.buildFastChromeInfo(host);
    if (requireChromeMatch && chrome.chromeKey !== this.lastFastChromeKey) {
      return null;
    }
    const sensorWindowAnchor = this.currentSensorWindowAnchor();
    const gridModel = buildPanelDeviceGridModel(host);
    const longTailHtml = gridModel.showsLongTailBar
      ? renderLongTailBarHtml(gridModel, host.isRoomBrowseMenuOpen, (v) => host.escapeHtml(v))
      : "";
    const renders: Array<{ readonly device: SmartDevice; readonly span: number; readonly index: number; readonly stateKey: string }> = [];
    const topoParts: string[] = [
      longTailHtml,
      String(gridModel.offlineDevices.length),
      String(gridModel.isOfflineDrawerExpanded),
      gridModel.offlineSummary,
    ];
    let idx = 0;
    for (const section of gridModel.onlineSections) {
      const collapsed = host.layout.collapsed.includes(scopedKey(host.pageKey, section.id));
      topoParts.push(`${section.id}:${section.title ?? ""}:${section.devices.length}:${collapsed ? 1 : 0}`);
      if (collapsed) continue;
      const spanMap = spans(section.devices, (d) => host.tileSize(d));
      for (const device of section.devices) {
        const span = spanMap.get(device.id) ?? 6;
        topoParts.push(`${device.id}@${span}`);
        renders.push({ device, span, index: idx++, stateKey: this.deviceFastStateKey(host, device, span, sensorWindowAnchor) });
      }
    }
    if (gridModel.isOfflineDrawerExpanded && gridModel.offlineDevices.length > 0) {
      const offlineSpanMap = spans(gridModel.offlineDevices, (d) => host.tileSize(d));
      for (const device of gridModel.offlineDevices) {
        const span = offlineSpanMap.get(device.id) ?? 6;
        topoParts.push(`off:${device.id}@${span}`);
        renders.push({ device, span, index: idx++, stateKey: this.deviceFastStateKey(host, device, span, sensorWindowAnchor) });
      }
    }
    return {
      chromeKey: chrome.chromeKey,
      topologyKey: topoParts.join("|"),
      homeSummaryHtml: chrome.homeSummaryHtml,
      allOffHtml: chrome.allOffHtml,
      allOffHelper: chrome.allOffHelper,
      longTailHtml,
      offlineSummary: gridModel.offlineSummary,
      sensorWindowAnchor,
      renders,
    };
  }

  public patchCloudPresentation(
    host: MenuMijiaWindowsApp,
    affectedDeviceIds?: ReadonlySet<string>,
  ): boolean {
    if (
      host.isStandaloneSettingsWindow ||
      host.isEditingLayout ||
      host.activeSheet !== "none" ||
      host.pointerIsDown ||
      host.draggingId !== null ||
      host.isRoomBrowseMenuOpen ||
      Boolean(normalizeSearch(host.panelSearch.query))
    ) {
      return false;
    }
    syncSensorHistoryHost(host);

    const gridModel = buildPanelDeviceGridModel(host);
    const desiredHeaders = gridModel.onlineSections.filter((section) => section.title !== null);
    const domHeaders = Array.from(host.root.querySelectorAll<HTMLElement>(".cc-group-header"));
    if (domHeaders.length !== desiredHeaders.length) return false;
    for (const section of desiredHeaders) {
      const header = domHeaders.find((element) => element.dataset.collapse === section.id);
      const count = header?.querySelector(".cc-group-count")?.textContent ?? "";
      if (!header || count !== String(section.devices.length)) return false;
    }

    const domLongTailBar = host.root.querySelector<HTMLElement>("[data-long-tail-bar]");
    if (Boolean(domLongTailBar) !== gridModel.showsLongTailBar) return false;

    const domOfflineDrawer = host.root.querySelector<HTMLElement>("[data-offline-drawer]");
    const wantsOfflineDrawer = gridModel.offlineDevices.length > 0;
    if (Boolean(domOfflineDrawer) !== wantsOfflineDrawer) return false;
    if (wantsOfflineDrawer) {
      const domOfflineToggle = domOfflineDrawer?.querySelector<HTMLElement>("[data-offline-drawer-toggle]");
      if (
        !domOfflineToggle ||
        domOfflineToggle.getAttribute("aria-expanded") !== String(gridModel.isOfflineDrawerExpanded)
      ) {
        return false;
      }
    }

    const domTileElements = Array.from(
      host.root.querySelectorAll<HTMLElement>("[data-tile-id]:not([data-exit-ghost])"),
    );
    const desiredRenders: Array<{ device: SmartDevice; span: number; index: number }> = [];
    let index = 0;
    for (const section of gridModel.onlineSections) {
      const hasActiveSubpage =
        host.expandedDeviceId !== null && section.devices.some((device) => device.id === host.expandedDeviceId);
      if (host.layout.collapsed.includes(scopedKey(host.pageKey, section.id)) && !hasActiveSubpage) continue;
      const spanMap = spans(
        section.devices,
        (device) => (host.expandedDeviceId === device.id ? "full" : host.tileSize(device)),
      );
      for (const device of section.devices) {
        desiredRenders.push({
          device,
          span: spanMap.get(device.id) ?? 6,
          index: index++,
        });
      }
    }
    if (gridModel.isOfflineDrawerExpanded && gridModel.offlineDevices.length > 0) {
      const offlineSpanMap = spans(gridModel.offlineDevices, (device) => host.tileSize(device));
      for (const device of gridModel.offlineDevices) {
        desiredRenders.push({
          device,
          span: offlineSpanMap.get(device.id) ?? 6,
          index: index++,
        });
      }
    }

    if (domTileElements.length !== desiredRenders.length) return false;
    const externalDomMutated = getDomMorphEpoch() !== this.lastOwnedMorphEpoch;
    const sensorWindowAnchor = this.currentSensorWindowAnchor();
    const sensorWindowRolled = this.lastSensorWindowAnchor !== sensorWindowAnchor;
    const tilePatches: Array<{ current: HTMLElement; desired: Element; id: string; stateKey: string }> = [];
    for (let i = 0; i < desiredRenders.length; i += 1) {
      const entry = desiredRenders[i]!;
      const current = domTileElements[i]!;
      if ((current.dataset.tileId ?? "") !== entry.device.id) return false;
      if (
        !externalDomMutated &&
        affectedDeviceIds &&
        !affectedDeviceIds.has(entry.device.id) &&
        !isLocalLightGroupId(entry.device.id) &&
        !(sensorWindowRolled && entry.device.kind.kind === "sensor")
      ) {
        continue;
      }
      const stateKey = this.deviceFastStateKey(host, entry.device, entry.span, sensorWindowAnchor);
      if (!externalDomMutated && this.lastTileStateKeys.get(entry.device.id) === stateKey) {
        continue;
      }
      const desired = parseSingleElement(host.renderDeviceTile(entry.device, entry.span, entry.index));
      if (!desired || !hasMatchingDomShape(current, desired)) return false;
      tilePatches.push({ current, desired, id: entry.device.id, stateKey });
    }
    for (const patch of tilePatches) {
      morphMatchingDom(patch.current, patch.desired);
      this.lastTileStateKeys.set(patch.id, patch.stateKey);
    }

    if (domLongTailBar && gridModel.showsLongTailBar) {
      const desiredLongTail = parseSingleElement(
        renderLongTailBarHtml(gridModel, host.isRoomBrowseMenuOpen, (v) => host.escapeHtml(v)),
      );
      if (desiredLongTail && hasMatchingDomShape(domLongTailBar, desiredLongTail)) {
        morphMatchingDom(domLongTailBar, desiredLongTail);
      }
    }
    if (domOfflineDrawer && wantsOfflineDrawer) {
      const domOfflineBadge = domOfflineDrawer.querySelector<HTMLElement>(".cc-offline-drawer-badge");
      const domOfflineSummary = domOfflineDrawer.querySelector<HTMLElement>(".cc-offline-drawer-summary");
      if (domOfflineSummary && !gridModel.isOfflineDrawerExpanded) {
        domOfflineSummary.textContent = gridModel.offlineSummary;
      }
      if (domOfflineBadge) {
        domOfflineBadge.textContent = tr3(
          `${gridModel.offlineDevices.length} 台`,
          `${gridModel.offlineDevices.length} 台`,
          `${gridModel.offlineDevices.length}`,
        );
      }
    }
    if (host.settings.connectionMode === "homeAssistant") {
      const current = host.root.querySelector<HTMLElement>("#btn-all-off");
      const allOffHtml = host.renderAllOffControl();
      const desired = parseSingleElement(allOffHtml);
      const helperText = host.allOffHelperText();
      if (current && desired) {
        morphMatchingDom(current, desired);
        const stack = current.closest(".cc-all-off-stack");
        const caption = stack?.querySelector<HTMLElement>(".cc-all-off-caption");
        if (helperText) {
          if (caption) {
            caption.textContent = helperText;
          } else if (stack) {
            const span = document.createElement("span");
            span.className = "cc-all-off-caption";
            span.textContent = helperText;
            stack.append(span);
          }
        } else {
          caption?.remove();
        }
      } else if (current) {
        const stack = current.closest(".cc-all-off-stack");
        if (stack) stack.remove();
        else current.remove();
      } else if (desired) {
        const headerControls = host.root.querySelector(".cc-header-controls");
        const stack = document.createElement("div");
        stack.className = "cc-all-off-stack";
        stack.append(desired);
        if (helperText) {
          const span = document.createElement("span");
          span.className = "cc-all-off-caption";
          span.textContent = helperText;
          stack.append(span);
        }
        headerControls?.append(stack);
        host.bindAllOffControl();
      }
      this.lastFastAllOffHtml = allOffHtml;
      this.lastFastAllOffHelper = helperText;
    }

    const subtitle = host.root.querySelector<HTMLElement>(".cc-subtitle");
    if (subtitle && !syncStatusSubtitleDom(host, subtitle)) {
      return false;
    }
    host.root
      .querySelector<HTMLElement>(".cc-home-badge")
      ?.classList.toggle("is-active", host.activeDeviceCount > 0);
    const footerOk = patchConnectionStatusFooter(host);
    this.lastSensorWindowAnchor = sensorWindowAnchor;
    this.lastOwnedMorphEpoch = getDomMorphEpoch();
    return footerOk;
  }

  private tryFastPatchDeviceStates(
    host: MenuMijiaWindowsApp,
    existingPopover: HTMLElement,
    prev: LayerSnapshot,
    next: LayerSnapshot,
  ): boolean {
    if (
      host.isStandaloneSettingsWindow ||
      !this.hasRenderedOnce ||
      prev.activeSheet !== next.activeSheet ||
      prev.expandedDeviceId !== next.expandedDeviceId ||
      prev.isCameraOpen !== next.isCameraOpen ||
      prev.isMenuOpen !== next.isMenuOpen ||
      prev.isPromptOpen !== next.isPromptOpen ||
      existingPopover.querySelector("#btn-all-off.is-holding, .cc-prompt, .cc-sheet, #conn-diag-modal") !== null
    ) {
      return false;
    }
    syncSensorHistoryHost(host);
    const snap = this.captureDeviceStateFastSnapshot(host, true);
    if (!snap || snap.topologyKey !== this.lastFastTopologyKey) {
      return false;
    }
    const domTiles = Array.from(
      existingPopover.querySelectorAll<HTMLElement>("[data-tile-id]:not([data-exit-ghost])"),
    );
    if (domTiles.length !== snap.renders.length) return false;
    const externalDomMutated = getDomMorphEpoch() !== this.lastOwnedMorphEpoch;
    const dirtyPatches: Array<{ readonly current: HTMLElement; readonly desired: Element; readonly id: string; readonly stateKey: string }> = [];
    for (let i = 0; i < snap.renders.length; i += 1) {
      const entry = snap.renders[i]!;
      const domTile = domTiles[i]!;
      if ((domTile.dataset.tileId ?? "") !== entry.device.id) return false;
      if (!externalDomMutated && this.lastTileStateKeys.get(entry.device.id) === entry.stateKey) continue;
      const desired = parseSingleElement(host.renderDeviceTile(entry.device, entry.span, entry.index));
      if (!desired || !hasMatchingDomShape(domTile, desired)) return false;
      dirtyPatches.push({ current: domTile, desired, id: entry.device.id, stateKey: entry.stateKey });
    }

    let summaryPatch: { readonly current: HTMLElement; readonly desired: Element } | null = null;
    if (externalDomMutated || snap.homeSummaryHtml !== this.lastFastHomeSummaryHtml) {
      const currentSummary = existingPopover.querySelector<HTMLElement>("[data-home-summary-row]");
      if (!snap.homeSummaryHtml) {
        if (currentSummary) return false;
      } else {
        const desiredSummary = parseSingleElement(snap.homeSummaryHtml);
        if (!currentSummary || !desiredSummary || !hasMatchingDomShape(currentSummary, desiredSummary)) return false;
        summaryPatch = { current: currentSummary, desired: desiredSummary };
      }
    }

    let allOffPatch: { readonly current: HTMLElement; readonly desired: Element } | null = null;
    if (externalDomMutated || snap.allOffHtml !== this.lastFastAllOffHtml) {
      const currentBtn = existingPopover.querySelector<HTMLElement>("#btn-all-off");
      if (!snap.allOffHtml) {
        if (currentBtn) return false;
      } else {
        const desiredBtn = parseSingleElement(snap.allOffHtml);
        if (!currentBtn || !desiredBtn || !hasMatchingDomShape(currentBtn, desiredBtn)) return false;
        allOffPatch = { current: currentBtn, desired: desiredBtn };
      }
    }

    let longTailPatch: { readonly current: HTMLElement; readonly desired: Element } | null = null;
    if (externalDomMutated) {
      const currentLongTail = existingPopover.querySelector<HTMLElement>("[data-long-tail-bar]");
      if (!snap.longTailHtml) {
        if (currentLongTail) return false;
      } else {
        const desiredLongTail = parseSingleElement(snap.longTailHtml);
        if (!currentLongTail || !desiredLongTail || !hasMatchingDomShape(currentLongTail, desiredLongTail)) return false;
        longTailPatch = { current: currentLongTail, desired: desiredLongTail };
      }
    }

    for (const patch of dirtyPatches) {
      morphMatchingDom(patch.current, patch.desired);
      this.lastTileStateKeys.set(patch.id, patch.stateKey);
    }
    if (summaryPatch) morphMatchingDom(summaryPatch.current, summaryPatch.desired);
    this.lastFastHomeSummaryHtml = snap.homeSummaryHtml;
    if (allOffPatch) morphMatchingDom(allOffPatch.current, allOffPatch.desired);
    this.lastFastAllOffHtml = snap.allOffHtml;
    if (longTailPatch) morphMatchingDom(longTailPatch.current, longTailPatch.desired);
    if (externalDomMutated) {
      const domOfflineSummary = existingPopover.querySelector<HTMLElement>(".cc-offline-drawer-summary");
      if (domOfflineSummary && domOfflineSummary.textContent !== snap.offlineSummary) {
        domOfflineSummary.textContent = snap.offlineSummary;
      }
    }
    if (externalDomMutated || snap.allOffHelper !== this.lastFastAllOffHelper) {
      const stack = existingPopover.querySelector<HTMLElement>(".cc-all-off-stack");
      const caption = stack?.querySelector<HTMLElement>(".cc-all-off-caption");
      if (snap.allOffHelper) {
        if (caption) caption.textContent = snap.allOffHelper;
        else if (stack) {
          const span = stack.ownerDocument.createElement("span");
          span.className = "cc-all-off-caption";
          span.textContent = snap.allOffHelper;
          stack.append(span);
        }
      } else {
        caption?.remove();
      }
      this.lastFastAllOffHelper = snap.allOffHelper;
    }

    const subtitle = existingPopover.querySelector<HTMLElement>(".cc-subtitle");
    if (subtitle && !syncStatusSubtitleDom(host, subtitle)) {
      return false;
    }
    existingPopover
      .querySelector<HTMLElement>(".cc-home-badge")
      ?.classList.toggle("is-active", host.activeDeviceCount > 0);
    existingPopover
      .querySelector<HTMLElement>("#btn-refresh")
      ?.classList.toggle("is-spinning", host.isSyncingCloud);
    syncPanelSelection(host);

    const ownerWin = (host.root.ownerDocument?.defaultView ?? window) as Window & typeof globalThis;
    if (host.poppedDeviceId && !prefersReducedMotion() && hasActiveWebAnimations(ownerWin)) {
      const escapedId = host.poppedDeviceId.replace(/"/g, '\\"');
      existingPopover
        .querySelector<HTMLElement>(`[data-tile-id="${escapedId}"]:not([data-exit-ghost]) .cc-tile-orb`)
        ?.animate?.(buildOrbBounceKeyframes(APPLE_SPRINGS.orbBounce), {
          duration: APPLE_SPRINGS.orbBounce.durationMs,
          easing: SURFACE_MOTION.linearEasing,
        });
    }

    this.lastSensorWindowAnchor = snap.sensorWindowAnchor;
    this.lastOwnedMorphEpoch = getDomMorphEpoch();
    host.pendingCloudRender = false;
    host.poppedDeviceId = null;
    this.prevLayers = next;
    return true;
  }

  private recordFastPathBaseline(host: MenuMijiaWindowsApp): void {
    this.lastOwnedMorphEpoch = getDomMorphEpoch();
    const snap = this.captureDeviceStateFastSnapshot(host);
    if (!snap) {
      this.lastFastChromeKey = null;
      this.lastFastTopologyKey = null;
      this.lastTileStateKeys.clear();
      this.lastFastHomeSummaryHtml = null;
      this.lastFastAllOffHtml = null;
      this.lastFastAllOffHelper = null;
      this.lastSensorWindowAnchor = this.currentSensorWindowAnchor();
      return;
    }
    this.lastFastChromeKey = snap.chromeKey;
    this.lastFastTopologyKey = snap.topologyKey;
    this.lastFastHomeSummaryHtml = snap.homeSummaryHtml;
    this.lastFastAllOffHtml = snap.allOffHtml;
    this.lastFastAllOffHelper = snap.allOffHelper;
    this.lastSensorWindowAnchor = snap.sensorWindowAnchor;
    this.lastTileStateKeys.clear();
    for (const entry of snap.renders) {
      this.lastTileStateKeys.set(entry.device.id, entry.stateKey);
    }
  }

  public commitRender(host: MenuMijiaWindowsApp): void {
    if (host.panelSearch.isComposing) {
      if (
        host.activeSheet !== "none" ||
        document.activeElement?.id !== "command-input" ||
        host.panelSearch.compositionSourceRevision !== host.sourceRevision
      ) {
        host.panelSearch.isComposing = false;
      } else {
        host.pendingCloudRender = true;
        return;
      }
    }

    const prev = this.prevLayers;
    const next = this.snapshotLayers(host);
    this.ensureRootListeners(host.root);
    const existingPopover = host.root.querySelector<HTMLElement>(":scope > .cc-popover");
    if (existingPopover && this.tryFastPatchDeviceStates(host, existingPopover, prev, next)) {
      return;
    }
    const activeEl = host.root.ownerDocument.activeElement;
    const triggerSelector = selectorForTriggerElement(activeEl, host.root);

    if (!isSheetOpen(prev.activeSheet) && isSheetOpen(next.activeSheet)) {
      const origin =
        triggerSelector && triggerSelector !== "#command-input" ? triggerSelector : "#btn-settings";
      this.focusOrigins.set("sheet", origin);
      this.captureLayerOriginRect("sheet", existingPopover ?? host.root, origin);
    }
    if (prev.expandedDeviceId === null && next.expandedDeviceId !== null) {
      const escapedId = next.expandedDeviceId.replace(/"/g, '\\"');
      const defaultExpandSelector = `[data-expand-device="${escapedId}"]`;
      const origin =
        triggerSelector &&
        triggerSelector !== "#command-input" &&
        triggerSelector.includes(escapedId)
          ? triggerSelector
          : defaultExpandSelector;
      this.focusOrigins.set("expanded", origin);
    }
    if (!prev.isCameraOpen && next.isCameraOpen && next.cameraDeviceId) {
      const escapedId = next.cameraDeviceId.replace(/"/g, '\\"');
      const origin =
        triggerSelector && triggerSelector !== "#command-input"
          ? triggerSelector
          : `[data-open-camera="${escapedId}"]`;
      this.focusOrigins.set("camera", origin);
      this.captureLayerOriginRect(
        "camera",
        existingPopover ?? host.root,
        `${origin}, [data-body-device="${escapedId}"], [data-tile-id="${escapedId}"]`,
      );
    }
    if (!prev.isMenuOpen && next.isMenuOpen) {
      const origin =
        triggerSelector && triggerSelector !== "#command-input" ? triggerSelector : "#btn-home-menu";
      this.focusOrigins.set("menu", origin);
    }
    if (!prev.isPromptOpen && next.isPromptOpen && triggerSelector) {
      this.focusOrigins.set("prompt", triggerSelector);
    }

    const focused = document.activeElement as HTMLElement | null;
    const focusedInput =
      focused && (focused.tagName === "INPUT" || focused.tagName === "TEXTAREA")
        ? (focused as HTMLInputElement | HTMLTextAreaElement)
        : null;
    const keepsFocusedDraft = focusedInput ? inputKeepsDraft(focusedInput) : false;
    const focusAttributes = focused
      ? Array.from(focused.attributes)
          .filter((attr) => attr.name === "id" || attr.name.startsWith("data-"))
          .map((attr) => ({ name: attr.name, value: attr.value }))
      : [];
    const focusSnapshot =
      focused && focusAttributes.length > 0
        ? {
            tagName: focused.tagName,
            attributes: focusAttributes,
            value: keepsFocusedDraft ? focusedInput?.value ?? null : null,
            selectionStart: keepsFocusedDraft ? focusedInput?.selectionStart ?? null : null,
            selectionEnd: keepsFocusedDraft ? focusedInput?.selectionEnd ?? null : null,
          }
        : null;

    const ownerWin = (host.root.ownerDocument?.defaultView ?? window) as Window & typeof globalThis;
    const canAnimate = !prefersReducedMotion() && hasActiveWebAnimations(ownerWin);

    const stagedGhosts: StagedDepartureGhost[] = [];
    const collapsingExpanders = new Map<string, HTMLElement>();

    if (!prefersReducedMotion() && this.hasRenderedOnce && existingPopover) {
      existingPopover.querySelectorAll<HTMLElement>("[data-tile-id]:not([data-exit-ghost])").forEach((tileEl) => {
        const tileId = tileEl.dataset.tileId;
        const expEl = tileEl.querySelector<HTMLElement>(":scope > .cc-expander-grid:not([data-exit-ghost])");
        if (tileId && expEl) collapsingExpanders.set(tileId, sanitizeDepartureGhost(expEl));
      });
    }

    if (canAnimate && existingPopover && this.hasRenderedOnce) {
      if (isSheetOpen(prev.activeSheet) && !isSheetOpen(next.activeSheet)) {
        const sheetEl = existingPopover.querySelector<HTMLElement>(".cc-sheet:not(.cc-camera-live-sheet):not([data-exit-ghost])");
        if (sheetEl) {
          const rect = sheetEl.getBoundingClientRect();
          const exitAnim = resolveOriginSurfaceAnim(this.layerOriginRects.get("sheet"), rect, 0, 10, "exit");
          stagedGhosts.push({ ghost: sanitizeDepartureGhost(sheetEl), rect, ...exitAnim, zIndex: "35" });
        }
      }
      if (prev.isPromptOpen && !next.isPromptOpen) {
        const promptEl = existingPopover.querySelector<HTMLElement>(
          ".cc-prompt:not([data-exit-ghost])",
        );
        if (promptEl) {
          stagedGhosts.push({
            ghost: sanitizeDepartureGhost(promptEl),
            rect: promptEl.getBoundingClientRect(),
            keyframes: SURFACE_MOTION.dialogExitKeyframes,
            durationMs: SURFACE_MOTION.dialogExitDurationMs,
            zIndex: "55",
          });
        }
      }
      if (prev.isMenuOpen && !next.isMenuOpen) {
        const menuEl = existingPopover.querySelector<HTMLElement>(
          ".cc-menu:not([data-exit-ghost])",
        );
        if (menuEl) {
          stagedGhosts.push({
            ghost: sanitizeDepartureGhost(menuEl),
            rect: menuEl.getBoundingClientRect(),
            keyframes: SURFACE_MOTION.menuExitKeyframes,
            durationMs: SURFACE_MOTION.menuExitDurationMs,
            zIndex: "45",
          });
        }
      }
    }

    const beforeTiles = new Map<string, DOMRect>();
    const beforeGroups = new Map<string, DOMRect>();
    if (canAnimate) {
      host.root
        .querySelectorAll<HTMLElement>(".cc-group:not([data-exit-ghost])")
        .forEach((el, idx) => {
          const rect = el.getBoundingClientRect();
          if (rect.width > 0 && rect.height > 0) {
            beforeGroups.set(groupFlipKey(el, idx), rect);
          }
        });
      host.root
        .querySelectorAll<HTMLElement>("[data-tile-id]:not([data-exit-ghost])")
        .forEach((el) => {
          const rect = el.getBoundingClientRect();
          if (rect.width > 0 && rect.height > 0 && el.dataset.tileId) {
            beforeTiles.set(el.dataset.tileId, rect);
          }
        });
    }

    const scrollTop = host.root.querySelector(".cc-scroll-area")?.scrollTop ?? 0;
    const roomLeft = host.root.querySelector(".cc-room-scroll")?.scrollLeft ?? 0;
    const sheetScroll =
      host.root.querySelector<HTMLElement>(".cc-sheet-body:not([data-exit-ghost])") ??
      host.root.querySelector<HTMLElement>(".cc-sheet:not([data-exit-ghost])");
    const sheetScrollTop = sheetScroll?.scrollTop ?? 0;
    const settingsDraft = captureSettingsDraft(host.root);

    host.pendingCloudRender = false;
    renderPanel(host);
    syncPanelSelection(host);
    this.prevLayers = next;

    const wasFirstRender = !this.hasRenderedOnce;
    this.hasRenderedOnce = true;

    const area = host.root.querySelector(".cc-scroll-area");
    if (area) {
      area.scrollTop = scrollTop;
    }
    const strip = host.root.querySelector<HTMLElement>(".cc-room-scroll");
    if (strip) strip.scrollLeft = roomLeft;
    const sheet =
      host.root.querySelector<HTMLElement>(".cc-sheet-body:not([data-exit-ghost])") ??
      host.root.querySelector<HTMLElement>(".cc-sheet:not([data-exit-ghost])");
    if (sheet) sheet.scrollTop = sheetScrollTop;
    restoreSettingsDraft(host.root, settingsDraft);
    if (settingsDraft) {
      syncSettingsSaveHint(host);
    }

    host.root.querySelectorAll<HTMLElement>("[data-tile-id]:not([data-exit-ghost])").forEach((tileEl) => {
      const tileId = tileEl.dataset.tileId;
      if (!tileId) return;
      if (tileEl.querySelector(":scope > .cc-expander-grid:not([data-exit-ghost])")) {
        this.activeExpanderCleanups.get(tileId)?.();
        return;
      }
      const clone = collapsingExpanders.get(tileId);
      if (clone && !tileEl.classList.contains("is-size-small")) this.mountCollapsingExpander(tileEl, tileId, clone);
    });
    syncSlidingTabIndicators(host.root);

    const closedSheet = isSheetOpen(prev.activeSheet) && !isSheetOpen(next.activeSheet);
    const closedExpanded = prev.expandedDeviceId !== null && next.expandedDeviceId === null;
    const closedCamera = prev.isCameraOpen && !next.isCameraOpen;
    const closedMenu = prev.isMenuOpen && !next.isMenuOpen;
    const closedPrompt = prev.isPromptOpen && !next.isPromptOpen;
    const keepCommandFocus = focusSnapshot?.attributes.some(
      (a) => a.name === "id" && a.value === "command-input",
    );

    if (closedSheet && !keepCommandFocus) {
      this.restoreFocusOrigin(host.root, "sheet", "#btn-settings");
    } else if (closedExpanded && !keepCommandFocus && prev.expandedDeviceId) {
      const escapedId = prev.expandedDeviceId.replace(/"/g, '\\"');
      this.restoreFocusOrigin(
        host.root,
        "expanded",
        `[data-expand-device="${escapedId}"], [data-body-device="${escapedId}"], [data-tile-id="${escapedId}"]`,
      );
    } else if (closedCamera && !keepCommandFocus && prev.cameraDeviceId) {
      const escapedId = prev.cameraDeviceId.replace(/"/g, '\\"');
      this.restoreFocusOrigin(
        host.root,
        "camera",
        `[data-open-camera="${escapedId}"], [data-body-device="${escapedId}"], [data-tile-id="${escapedId}"]`,
      );
    } else if (closedMenu && !keepCommandFocus) {
      this.restoreFocusOrigin(host.root, "menu", "#btn-home-menu");
    } else if (closedPrompt && !keepCommandFocus) {
      this.restoreFocusOrigin(host.root, "prompt");
    } else if (focusSnapshot) {
      const matches = Array.from(
        host.root.querySelectorAll<HTMLElement>(focusSnapshot.tagName.toLowerCase()),
      ).filter(
        (element) =>
          !element.hasAttribute("data-exit-ghost") &&
          !element.closest("[data-exit-ghost]") &&
          focusSnapshot.attributes.every(
            (attribute) => element.getAttribute(attribute.name) === attribute.value,
          ),
      );
      const replacement = matches.length === 1 ? matches[0] : undefined;
      if (replacement) {
        if (focusSnapshot.value !== null && "value" in replacement) {
          (replacement as HTMLInputElement).value = focusSnapshot.value;
        }
        replacement.focus({ preventScroll: true });
        if (focusSnapshot.selectionStart !== null && "setSelectionRange" in replacement) {
          (replacement as HTMLInputElement).setSelectionRange(
            focusSnapshot.selectionStart,
            focusSnapshot.selectionEnd ?? focusSnapshot.selectionStart,
          );
        }
      }
    }

    if (canAnimate) {
      const popover = host.root.querySelector<HTMLElement>(":scope > .cc-popover");
      if (popover && !wasFirstRender) {
        for (const staged of stagedGhosts) {
          this.mountDepartureGhost(popover, staged);
        }
      }

      if (isSheetOpen(next.activeSheet) && next.activeSheet !== prev.activeSheet) {
        const sheetEl = host.root.querySelector<HTMLElement>(".cc-sheet:not(.cc-camera-live-sheet):not([data-exit-ghost])");
        const backdropEl = sheetEl?.closest<HTMLElement>(".cc-sheet-backdrop") ?? null;
        if (sheetEl) {
          const enterAnim = resolveOriginSurfaceAnim(this.layerOriginRects.get("sheet"), sheetEl.getBoundingClientRect(), 0, 14, "enter");
          sheetEl.animate?.(enterAnim.keyframes, { duration: enterAnim.durationMs, easing: enterAnim.easing });
        }
        backdropEl?.animate?.(SURFACE_MOTION.backdropEnterKeyframes as Keyframe[], {
          duration: SURFACE_MOTION.fastEnterDurationMs,
          easing: SURFACE_MOTION.decelerateEasing,
        });
      }

      if (next.isCameraOpen && !prev.isCameraOpen) {
        const cameraSheetEl = host.root.querySelector<HTMLElement>(".cc-camera-live-sheet:not([data-exit-ghost])");
        const backdropEl = cameraSheetEl?.closest<HTMLElement>(".cc-sheet-backdrop") ?? null;
        if (cameraSheetEl) {
          const enterAnim = resolveOriginSurfaceAnim(this.layerOriginRects.get("camera"), cameraSheetEl.getBoundingClientRect(), 0, 14, "enter");
          cameraSheetEl.animate?.(enterAnim.keyframes, { duration: enterAnim.durationMs, easing: enterAnim.easing });
        }
        backdropEl?.animate?.(SURFACE_MOTION.backdropEnterKeyframes as Keyframe[], {
          duration: SURFACE_MOTION.fastEnterDurationMs,
          easing: SURFACE_MOTION.decelerateEasing,
        });
      }

      if (beforeGroups.size > 0 || beforeTiles.size > 0) {
        const groupEls = Array.from(host.root.querySelectorAll<HTMLElement>(".cc-group:not([data-exit-ghost])"));
        const tileEls = Array.from(host.root.querySelectorAll<HTMLElement>("[data-tile-id]:not([data-exit-ghost])"));
        const nextGroupRects = groupEls.map((el) => el.getBoundingClientRect());
        const nextTileRects = tileEls.map((el) => el.getBoundingClientRect());
        const groupDeltas = new Map<Element, { readonly dx: number; readonly dy: number }>();
        groupEls.forEach((el, idx) => {
          const old = beforeGroups.get(groupFlipKey(el, idx));
          const now = nextGroupRects[idx];
          if (!old || !now || now.width === 0 || now.height === 0) return;
          const dx = old.left - now.left, dy = old.top - now.top;
          if (Math.abs(dx) < 1 && Math.abs(dy) < 1) return;
          groupDeltas.set(el, { dx, dy });
          animateFlipShift(el, dx, dy);
        });
        tileEls.forEach((el, idx) => {
          const id = el.dataset.tileId as string;
          const old = beforeTiles.get(id);
          const now = nextTileRects[idx];
          if (!old || !now || id === host.draggingId || now.width === 0 || now.height === 0) return;
          const groupShift = el.closest(".cc-group") ? groupDeltas.get(el.closest(".cc-group")!) : undefined;
          const dx = old.left - now.left - (groupShift?.dx ?? 0), dy = old.top - now.top - (groupShift?.dy ?? 0);
          if (Math.abs(dx) < 1 && Math.abs(dy) < 1) return;
          animateFlipShift(el, dx, dy);
        });
      }

      if (host.poppedDeviceId) {
        const escapedId = host.poppedDeviceId.replace(/"/g, '\\"');
        host.root
          .querySelector<HTMLElement>(`[data-tile-id="${escapedId}"]:not([data-exit-ghost]) .cc-tile-orb`)
          ?.animate?.(buildOrbBounceKeyframes(APPLE_SPRINGS.orbBounce), {
            duration: APPLE_SPRINGS.orbBounce.durationMs,
            easing: SURFACE_MOTION.linearEasing,
          });
      }

      if (next.isPromptOpen && !prev.isPromptOpen) {
        const promptEl = host.root.querySelector<HTMLElement>(
          ".cc-prompt:not([data-exit-ghost])",
        );
        const backdropEl = host.root.querySelector<HTMLElement>(
          ".cc-prompt-backdrop:not([data-exit-ghost])",
        );
        promptEl?.animate?.(SURFACE_MOTION.dialogEnterKeyframes as Keyframe[], {
          duration: SURFACE_MOTION.fastEnterDurationMs,
          easing: SURFACE_MOTION.decelerateEasing,
        });
        backdropEl?.animate?.(SURFACE_MOTION.backdropEnterKeyframes as Keyframe[], {
          duration: SURFACE_MOTION.fastEnterDurationMs,
          easing: SURFACE_MOTION.decelerateEasing,
        });
      }

      if (next.isMenuOpen && !prev.isMenuOpen) {
        const menuEl = host.root.querySelector<HTMLElement>(
          ".cc-menu:not([data-exit-ghost])",
        );
        menuEl?.animate?.(SURFACE_MOTION.menuEnterKeyframes as Keyframe[], {
          duration: SURFACE_MOTION.fastEnterDurationMs,
          easing: SURFACE_MOTION.decelerateEasing,
        });
      }
    }

    host.applyDragOffset();
    host.animateEntrance = false;
    host.poppedDeviceId = null;
    this.recordFastPathBaseline(host);
  }
}
