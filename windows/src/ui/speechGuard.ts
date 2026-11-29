import {
  onOpenURL,
  type AppURLCommandHost,
  type BuiltInURLSceneId,
  type UrlDeviceFocusResult,
} from "../core/appUrlCommand.js";
import { allOffResultText, speechLocale, t } from "../core/i18n.js";
import { correctSpeechTranscript } from "../core/assistant.js";
import { miSessionExpiryState } from "../core/miCloud/session.js";
import { cameraSupportsLiveView, hasDetailDrawer, isActiveDevice, type EnvironmentReading, type SmartDevice } from "../core/models.js";
import { planQuickAction, quickActionTitle, type QuickActionId } from "../core/quickActions.js";
import { formatTemperature } from "../core/temperature.js";
import type { MenuMijiaWindowsApp } from "./app.js";
import { tr3, undoBannerMs, undoDeviceCount } from "./undoTracker.js";
import type {
  PersistedSettings,
  SpeechRecognitionInstance,
  UndoAction,
  UndoStep,
} from "./appTypes.js";
import { isConnectionsAndDiagModalOpen } from "./connectionsAndDiagView.js";
import { buildHostCapabilityContext, foldGrouped, isDualSourceEnabled, resolveHostMiSelectionState } from "./cloudRefresh.js";
import { QUICK_ACTION_TARGET_CATEGORIES } from "../core/capabilityReferenceVerdict.js";
import { evaluateDeviceEntityWriteGate, evaluateQuickActionSourceWriteGate, planWritableAllOff } from "../core/miAccountControl.js";
import { recordHabits } from "./intentExecution.js";
import { filterByListCut } from "./listCut.js";
import { bindMoodPromptEventsAfterRender } from "./moods.js";
import { invokeTauriVoid, isWorkstationLockBlockingControl } from "./transport.js";
import { executeNotificationActionToken } from "./activityStackView.js";

export interface UpdateDownloadProgress {
  readonly downloadedBytes: number;
  readonly totalBytes: number;
  readonly bytesPerSec: number;
}

interface PendingUrlConfirmationEntry {
  readonly description: string;
  readonly commandLabel: string;
  readonly sourceRevision: number;
  readonly resolve: (approved: boolean) => void;
}

/** One external link waiting its turn, stamped with the home it was opened against. */
interface QueuedOpenUrl {
  readonly url: string;
  /**
   * `host.sourceRevision` when the link entered the queue. A link captured against one data source
   * must never run against another: its device ids belong to the old home.
   */
  readonly sourceRevision: number;
  readonly done: () => void;
}

interface UndoHoverPauseSnapshot {
  readonly action: UndoAction;
  readonly remainingActionMs: number;
  readonly remainingBannerMs: number;
}

interface HostRuntimeGuardState {
  speechRecognition: SpeechRecognitionInstance | null;
  trackedUndoAction: UndoAction | null;
  undoBannerTimer: number | null;
  pointerInsideBanner: boolean;
  hoverPause: UndoHoverPauseSnapshot | null;
  lastMiExpiryKind: "valid" | "expiringSoon" | "expired";
  lastTraySummary: string | null | undefined;
  pendingUrlConfirmation: PendingUrlConfirmationEntry | null;
  urlQueue: QueuedOpenUrl[];
  isDrainingUrlQueue: boolean;
  lockBlockCount: number;
}

export interface LockGuardHost {
  readonly settings: { readonly blockControlWhileLocked?: boolean };
  replyBanner: { text: string; source: string; isError?: boolean } | null;
  render(): void;
}

const runtimeStateByHost = new WeakMap<object, HostRuntimeGuardState>();
const undoKindSnapshots = new WeakMap<UndoAction, ReadonlyMap<string, SmartDevice["kind"]>>();
const updateProgressBySettings = new WeakMap<PersistedSettings, UpdateDownloadProgress>();

let scheduledTimerTickDepth = 0;

export function runWithScheduledTimerTickExemption<T>(fn: () => T): T {
  scheduledTimerTickDepth += 1;
  try {
    return fn();
  } finally {
    scheduledTimerTickDepth = Math.max(0, scheduledTimerTickDepth - 1);
  }
}

export function isInsideScheduledTimerTick(): boolean {
  return scheduledTimerTickDepth > 0;
}

export function getUpdateProgressForSettings(
  settings: PersistedSettings,
): UpdateDownloadProgress | null {
  return updateProgressBySettings.get(settings) ?? null;
}

export function clearUpdateProgress(host: MenuMijiaWindowsApp): void {
  updateProgressBySettings.delete(host.settings);
}

function hostState(host: object): HostRuntimeGuardState {
  let state = runtimeStateByHost.get(host);
  if (!state) {
    state = {
      speechRecognition: null,
      trackedUndoAction: null,
      undoBannerTimer: null,
      pointerInsideBanner: false,
      hoverPause: null,
      lastMiExpiryKind: "valid",
      lastTraySummary: undefined,
      pendingUrlConfirmation: null,
      urlQueue: [],
      isDrainingUrlQueue: false,
      lockBlockCount: 0,
    };
    runtimeStateByHost.set(host, state);
  }
  return state;
}

export function hasPendingUrlConfirmation(host: MenuMijiaWindowsApp): boolean {
  return hostState(host).pendingUrlConfirmation !== null;
}

export function shouldKeepPopoverPinned(host: MenuMijiaWindowsApp): boolean {
  return (
    host.isPollingQR ||
    host.activeSheet !== "none" ||
    isConnectionsAndDiagModalOpen(host) ||
    host.isEditingLayout ||
    host.prompt !== null ||
    host.pendingMoodCapture !== null ||
    host.pendingMoodConfirm !== null ||
    hasPendingUrlConfirmation(host) ||
    host.isListeningVoice ||
    host.isHomeMenuOpen ||
    host.ctxMenu !== null ||
    host.pendingHighRisk !== null ||
    (host.cameraLive.activeLiveCameraId !== null &&
      !host.cameraLive.liveCameraHidden)
  );
}

export function abortVoiceInput(host: MenuMijiaWindowsApp): void {
  const state = hostState(host);
  const current = state.speechRecognition;
  const wasListening = host.isListeningVoice || current !== null;
  state.speechRecognition = null;
  host.isListeningVoice = false;
  if (wasListening) {
    const inputEl = host.root.querySelector<HTMLInputElement>("#command-input");
    if (inputEl && !host.panelSearch.query) {
      inputEl.value = "";
    }
    invokeTauriVoid("set_pin_popover", { pin: shouldKeepPopoverPinned(host) });
  }
  if (current) {
    try {
      if (typeof current.abort === "function") {
        current.abort();
      } else {
        current.stop();
      }
    } catch {
      // Already stopped or aborted.
    }
  }
}

/** 语音输入 is on unless the user explicitly turned it off; legacy settings have no key. */
export function isVoiceInputEnabled(
  settings: Pick<PersistedSettings, "voiceInputEnabled">,
): boolean {
  return settings.voiceInputEnabled !== false;
}

/** Whether this WebView exposes Web Speech at all; the switch stays honest either way. */
export function isSpeechRecognitionSupported(): boolean {
  return Boolean(window.SpeechRecognition ?? window.webkitSpeechRecognition);
}

/**
 * Turns 语音输入 on or off. Turning it off aborts the live recognizer before the setting is
 * written, so a result that lands afterwards sees a closed session and is dropped instead of
 * submitting a command the user can no longer cancel.
 */
export function setVoiceInputEnabled(
  host: MenuMijiaWindowsApp,
  enabled: boolean,
  options?: { readonly persistSettings?: boolean; readonly render?: boolean },
): void {
  const persistSettings = options?.persistSettings ?? true;
  const shouldRender = options?.render ?? true;
  host.settings.voiceInputEnabled = enabled;
  if (!enabled) {
    abortVoiceInput(host);
  }
  if (persistSettings) {
    host.saveSettings();
  }
  if (shouldRender) {
    host.render();
  }
}

export function toggleVoiceInput(host: MenuMijiaWindowsApp): void {
  const state = hostState(host);
  if (!isVoiceInputEnabled(host.settings)) {
    // The mic entry is hidden while off; this also covers a stale click from a panel rendered
    // before the switch flipped, and makes sure nothing keeps running.
    abortVoiceInput(host);
    return;
  }
  if (host.isListeningVoice) {
    abortVoiceInput(host);
    host.render();
    return;
  }

  const SpeechCtor = window.SpeechRecognition ?? window.webkitSpeechRecognition;
  if (!SpeechCtor) {
    host.isShowingAssistantBar = true;
    host.replyBanner = {
      text: tr3(
        "当前环境不支持在线语音识别（Web Speech API 不可用），请直接输入文字指令。",
        "目前環境不支援線上語音辨識（Web Speech API 不可用），請直接輸入文字指令。",
        "Online speech recognition (Web Speech API) is unavailable in this environment; please type your command.",
      ),
      source: t("语音提示"),
    };
    host.render();
    host.root.querySelector<HTMLInputElement>("#command-input")?.focus();
    return;
  }

  host.isShowingAssistantBar = true;
  const startedRevision = host.sourceRevision;
  const recognition = new SpeechCtor();
  recognition.lang = speechLocale();
  recognition.interimResults = true;
  recognition.continuous = false;

  let latestInterim = "";
  let submittedFinal = false;
  let hadError = false;

  const normalizeSpokenCommand = (raw: string): string =>
    correctSpeechTranscript(raw, { devices: host.devices, scenes: host.scenes, aliases: host.layout.aliases });

  recognition.onresult = (event) => {
    if (!isVoiceInputEnabled(host.settings)) return;
    if (state.speechRecognition !== recognition || host.sourceRevision !== startedRevision) return;
    let finalTranscript = "";
    let interimTranscript = "";
    const length = event.results?.length ?? 0;
    for (let i = 0; i < length; i += 1) {
      const item = event.results[i];
      const piece = item?.[0]?.transcript ?? "";
      if (!piece) continue;
      if (item?.isFinal === true) {
        finalTranscript += piece;
      } else {
        interimTranscript += piece;
      }
    }
    const inputEl = host.root.querySelector<HTMLInputElement>("#command-input");
    if (finalTranscript.trim()) {
      submittedFinal = true;
      latestInterim = "";
      if (inputEl) inputEl.value = "";
      const corrected = normalizeSpokenCommand(finalTranscript);
      if (corrected) void host.handleNaturalCommand(corrected, false, true);
      return;
    }
    if (interimTranscript) {
      latestInterim = interimTranscript;
      if (inputEl) {
        inputEl.value = interimTranscript;
      }
    }
  };
  const finishRecognition = () => {
    // A recognizer that was stopped and replaced must not end the session that replaced it.
    if (state.speechRecognition !== recognition) return;
    state.speechRecognition = null;
    host.isListeningVoice = false;
    invokeTauriVoid("set_pin_popover", { pin: shouldKeepPopoverPinned(host) });
    host.render();
  };
  recognition.onerror = () => {
    if (state.speechRecognition !== recognition) return;
    hadError = true;
    latestInterim = "";
    const inputEl = host.root.querySelector<HTMLInputElement>("#command-input");
    if (inputEl && !host.panelSearch.query) inputEl.value = "";
    finishRecognition();
  };
  recognition.onend = () => {
    if (state.speechRecognition !== recognition) return;
    const pending =
      !submittedFinal && !hadError && isVoiceInputEnabled(host.settings) && host.sourceRevision === startedRevision
        ? normalizeSpokenCommand(latestInterim)
        : "";
    latestInterim = "";
    const inputEl = host.root.querySelector<HTMLInputElement>("#command-input");
    if (inputEl && !host.panelSearch.query) inputEl.value = "";
    finishRecognition();
    if (pending) {
      submittedFinal = true;
      void host.handleNaturalCommand(pending, false, true);
    }
  };

  state.speechRecognition = recognition;
  host.isListeningVoice = true;
  // Pin before start() so OS mic permission dialogs or focus loss never collapse the popover.
  invokeTauriVoid("set_pin_popover", { pin: true });
  host.render();
  try {
    recognition.start();
  } catch {
    abortVoiceInput(host);
    host.render();
  }
}

export function isUndoHoverPaused(host: MenuMijiaWindowsApp): boolean {
  const state = hostState(host);
  return state.hoverPause !== null && state.hoverPause.action === host.lastUndoAction;
}

export function clearUndoHoverPause(host: MenuMijiaWindowsApp): void {
  const state = hostState(host);
  state.pointerInsideBanner = false;
  state.hoverPause = null;
  state.trackedUndoAction = null;
  if (state.undoBannerTimer !== null) {
    window.clearTimeout(state.undoBannerTimer);
    state.undoBannerTimer = null;
  }
  cancelPendingExternalUrlWork(host);
}

/**
 * Drops every external link that has not run yet: the one on screen and everything queued behind
 * it. Each rejected entry still resolves its `done()` Promise, so `enqueueIncomingOpenUrl` waiters
 * cannot hang when the panel hides or the data source is replaced.
 *
 * The queue entries are cancelled in place (not via `done()` alone) because the drain loop owns the
 * shift; a cancelled entry is skipped when the loop reaches it, and the loop exits once the queue
 * is empty.
 */
export function cancelPendingExternalUrlWork(host: MenuMijiaWindowsApp): void {
  const state = hostState(host);
  if (state.pendingUrlConfirmation !== null) {
    const pending = state.pendingUrlConfirmation;
    state.pendingUrlConfirmation = null;
    pending.resolve(false);
    // The prompt pinned the popover and is still in the DOM; without this its buttons are dead.
    invokeTauriVoid("set_pin_popover", { pin: shouldKeepPopoverPinned(host) });
    host.queueBackgroundRender();
  }
}

/** How long the 撤销 control stays up. Matches macOS `undoBannerSeconds`: 10s, or 15s from three devices. */
export function syncUndoBannerClock(host: MenuMijiaWindowsApp, now = Date.now()): void {
  const state = hostState(host);
  const action = host.lastUndoAction;
  if (!action) {
    state.hoverPause = null;
    state.trackedUndoAction = null;
    host.undoBannerUntilMs = 0;
    if (state.undoBannerTimer !== null) {
      window.clearTimeout(state.undoBannerTimer);
      state.undoBannerTimer = null;
    }
    return;
  }
  if (state.hoverPause && state.hoverPause.action === action) {
    return;
  }
  if (state.hoverPause && state.hoverPause.action !== action) {
    state.hoverPause = null;
  }
  if (action.expiresAtMs <= now) {
    state.trackedUndoAction = null;
    host.undoBannerUntilMs = 0;
    if (state.undoBannerTimer !== null) {
      window.clearTimeout(state.undoBannerTimer);
      state.undoBannerTimer = null;
    }
    return;
  }
  if (state.trackedUndoAction === action) return;
  state.trackedUndoAction = action;
  const ms = undoBannerMs(undoDeviceCount(action.steps));
  host.undoBannerUntilMs = now + ms;
  if (state.undoBannerTimer !== null) {
    window.clearTimeout(state.undoBannerTimer);
    state.undoBannerTimer = null;
  }
  if (state.pointerInsideBanner) {
    state.hoverPause = {
      action,
      remainingActionMs: Math.max(0, action.expiresAtMs - now),
      remainingBannerMs: ms,
    };
    return;
  }
  state.undoBannerTimer = window.setTimeout(() => {
    state.undoBannerTimer = null;
    // The button leaving must not rebuild the panel under a slider drag or an All Off hold.
    if (state.trackedUndoAction === action) host.queueBackgroundRender();
  }, ms);
}

export function undoButtonVisible(host: MenuMijiaWindowsApp, now = Date.now()): boolean {
  const state = hostState(host);
  syncUndoBannerClock(host, now);
  if (state.hoverPause && state.hoverPause.action === host.lastUndoAction) {
    return state.hoverPause.remainingActionMs > 0 && state.hoverPause.remainingBannerMs > 0;
  }
  return host.lastUndoAction !== null && host.lastUndoAction.expiresAtMs > now && now < host.undoBannerUntilMs;
}

export function pauseUndoOnBannerHover(host: MenuMijiaWindowsApp, now = Date.now()): void {
  const state = hostState(host);
  syncUndoBannerClock(host, now);
  state.pointerInsideBanner = true;
  if (state.hoverPause && state.hoverPause.action === host.lastUndoAction) return;
  const action = host.lastUndoAction;
  if (!action || action.expiresAtMs <= now) return;
  if (state.undoBannerTimer !== null) {
    window.clearTimeout(state.undoBannerTimer);
    state.undoBannerTimer = null;
  }
  state.hoverPause = {
    action,
    remainingActionMs: Math.max(0, action.expiresAtMs - now),
    remainingBannerMs: Math.max(0, host.undoBannerUntilMs - now),
  };
}

export function resumeUndoHoverPause(host: MenuMijiaWindowsApp, now = Date.now()): void {
  const state = hostState(host);
  state.pointerInsideBanner = false;
  const paused = state.hoverPause;
  state.hoverPause = null;
  if (!paused || host.lastUndoAction !== paused.action) return;
  if (paused.remainingActionMs <= 0) {
    host.lastUndoAction = null;
    state.trackedUndoAction = null;
    host.undoBannerUntilMs = 0;
    host.queueBackgroundRender();
    return;
  }
  const updatedAction: UndoAction = {
    ...paused.action,
    expiresAtMs: now + paused.remainingActionMs,
  };
  copyUndoKindSnapshots(paused.action, updatedAction);
  host.lastUndoAction = updatedAction;
  state.trackedUndoAction = updatedAction;
  if (state.undoBannerTimer !== null) {
    window.clearTimeout(state.undoBannerTimer);
    state.undoBannerTimer = null;
  }
  if (paused.remainingBannerMs > 0) {
    host.undoBannerUntilMs = now + paused.remainingBannerMs;
    state.undoBannerTimer = window.setTimeout(() => {
      state.undoBannerTimer = null;
      if (state.trackedUndoAction === updatedAction) host.queueBackgroundRender();
    }, paused.remainingBannerMs);
  } else {
    host.undoBannerUntilMs = 0;
  }
}

export function reconcileUndoBannerHoverAfterRender(host: MenuMijiaWindowsApp): void {
  const state = hostState(host);
  if ((state.pointerInsideBanner || state.hoverPause !== null) && !host.root.querySelector(".cc-live-banner")) {
    resumeUndoHoverPause(host);
  }
  bindUrlConfirmationEventsAfterRender(host);
  bindMoodPromptEventsAfterRender(host);
  if (!host.isStandaloneSettingsWindow) {
    syncDynamicTrayTooltip(host);
  }
}

function asElement(node: EventTarget | null | undefined): Element | null {
  return node !== null &&
    node !== undefined &&
    typeof node === "object" &&
    "closest" in node &&
    typeof (node as Element).closest === "function"
    ? (node as Element)
    : null;
}

export function bindUndoBannerHoverGuard(host: MenuMijiaWindowsApp): void {
  host.root.addEventListener(
    "pointerenter",
    (event) => {
      const target = asElement(event.target);
      if (target?.closest(".cc-live-banner")) {
        pauseUndoOnBannerHover(host);
      }
    },
    true,
  );
  host.root.addEventListener("pointerover", (event) => {
    const target = asElement(event.target);
    if (target?.closest(".cc-live-banner")) {
      pauseUndoOnBannerHover(host);
    }
  });
  host.root.addEventListener(
    "pointerleave",
    (event) => {
      const target = asElement(event.target);
      if (!target || !target.classList.contains("cc-live-banner")) return;
      const related = asElement((event as MouseEvent).relatedTarget);
      if (related?.closest(".cc-live-banner")) return;
      resumeUndoHoverPause(host);
    },
    true,
  );
  host.root.addEventListener("pointerout", (event) => {
    const target = asElement(event.target);
    if (!target || !target.isConnected || !target.closest(".cc-live-banner")) return;
    const related = asElement((event as MouseEvent).relatedTarget);
    if (related?.closest(".cc-live-banner")) return;
    resumeUndoHoverPause(host);
  });
  host.root.addEventListener(
    "click",
    (event) => {
      const target = asElement(event.target);
      if (target?.closest("#btn-hide-panel")) {
        dismissPendingUrlConfirmation(host, false);
        resumeUndoHoverPause(host);
      }
    },
    true,
  );
  window.addEventListener("blur", () => resumeUndoHoverPause(host));
  document.addEventListener("visibilitychange", () => {
    if (isPanelHidden()) {
      // A hidden panel cannot show a prompt, so neither the one on screen nor any queued link
      // that would need one may stay pending.
      cancelPendingExternalUrlWork(host);
      resumeUndoHoverPause(host);
    }
  });
  bindUpdaterAndUrlEvents(host);
}

/** The panel is not on screen, so a modal confirmation would be invisible and unanswerable. */
function isPanelHidden(): boolean {
  return typeof document !== "undefined" && document.visibilityState === "hidden";
}

export const MI_SIGNOUT_PENDING_KEY = "menumijia.windows.miSignOutPending.v1";

export function hasPendingMiVaultDeletion(): boolean {
  try {
    return typeof localStorage !== "undefined" && localStorage.getItem(MI_SIGNOUT_PENDING_KEY) === "1";
  } catch {
    return false;
  }
}

export function setPendingMiVaultDeletion(pending: boolean): void {
  try {
    if (typeof localStorage === "undefined") return;
    if (pending) {
      localStorage.setItem(MI_SIGNOUT_PENDING_KEY, "1");
    } else {
      localStorage.removeItem(MI_SIGNOUT_PENDING_KEY);
    }
  } catch {
    // Ignore storage quota errors.
  }
}

export function didMiExpiryKindChange(host: MenuMijiaWindowsApp, now = Date.now()): boolean {
  const state = hostState(host);
  const current =
    host.settings.connectionMode === "xiaomiCloud" && host.settings.miSession
      ? miSessionExpiryState(host.settings.miSession, now).kind
      : "valid";
  if (state.lastMiExpiryKind === current) return false;
  state.lastMiExpiryKind = current;
  return true;
}

export function recordUndoKindSnapshots(
  action: UndoAction,
  snapshots: ReadonlyMap<string, SmartDevice["kind"]>,
): void {
  if (snapshots.size > 0) {
    undoKindSnapshots.set(action, snapshots);
  }
}

export function copyUndoKindSnapshots(fromAction: UndoAction, toAction: UndoAction): void {
  const existing = undoKindSnapshots.get(fromAction);
  if (existing) {
    undoKindSnapshots.set(toAction, existing);
  }
}

export function restoreUndoKindSnapshot(action: UndoAction, device: SmartDevice): void {
  const prevKind = undoKindSnapshots.get(action)?.get(device.id);
  if (prevKind) {
    device.kind = structuredClone(prevKind);
  }
}

export function quickActionScopeDevices(host: MenuMijiaWindowsApp): SmartDevice[] {
  return foldGrouped(host, filterByListCut(host.devices, host.listCut, false, { layout: host.layout }));
}

export async function executeBuiltInQuickAction(
  host: MenuMijiaWindowsApp,
  actionId: QuickActionId,
): Promise<void> {
  const state = resolveHostMiSelectionState(host);
  if (state.pausedQuickActionIds.has(actionId)) {
    const categoryDisabled = QUICK_ACTION_TARGET_CATEGORIES[actionId].some(
      (id) => !state.selection.enabledCategories.includes(id),
    );
    const title = quickActionTitle(actionId);
    host.replyBanner = {
      text: categoryDisabled
        ? tr3(
            `「${title}」已暂停，请重新开启关联的设备类型。`,
            `「${title}」已暫停，請重新開啟關聯的裝置類型。`,
            `"${title}" is paused. Re-enable the linked device types.`,
          )
        : tr3(
            `「${title}」功能已随关联连接停用而暂停，重新开启对应连接后即可恢复`,
            `「${title}」功能已隨關聯連線停用而暫停，重新開啟對應連線後即可恢復`,
            `"${title}" is paused because its linked connection is turned off; turn the connection back on to resume`,
          ),
      source: tr3("快捷功能", "捷徑功能", "Quick Actions"),
      isError: true,
    };
    host.render();
    return;
  }
  const scopeDevices = quickActionScopeDevices(host);
  if (host.settings.connectionMode !== "demo" || isDualSourceEnabled(host)) {
    const gateMsg = evaluateQuickActionSourceWriteGate({
      actionId,
      scopeDevices,
      lastManuallyUsedLightId: host.lastManuallyUsedLightId,
      context: buildHostCapabilityContext(host),
      languagePreference: host.settings.interfaceLanguage,
    });
    if (gateMsg !== null) {
      host.replyBanner = { text: gateMsg, source: t("控制失败"), isError: true };
      host.render();
      return;
    }
  }
  if (await rejectIfControlBlockedWhileLocked(host)) return;
  const sourceRevision = host.sourceRevision;
  const planned = planQuickAction(actionId, scopeDevices, host.lastManuallyUsedLightId);

  if (planned.targets.length === 0) {
    host.replyBanner = {
      text: tr3(`当前无需执行「${planned.title}」`, `目前無需執行「${planned.title}」`, `No devices need "${planned.title}"`),
      source: t("本地直达"),
    };
    host.render();
    return;
  }

  const outcomes = await Promise.allSettled(
    planned.targets.map(async (target) => {
      let accepted = 0;
      let failed = false;
      let failureMessage = "";
      for (const command of target.commands) {
        if (sourceRevision !== host.sourceRevision) {
          return { target, accepted, failed: true, failureMessage: "" };
        }
        if (await host.applyCommand(command)) {
          accepted += 1;
        } else {
          failed = true;
          failureMessage = host.replyBanner?.text ?? t("设备未响应");
          break;
        }
      }
      return { target, accepted, failed, failureMessage };
    }),
  );

  if (sourceRevision !== host.sourceRevision) return;

  const steps: UndoStep[] = [];
  const kindMap = new Map<string, SmartDevice["kind"]>();
  const succeededHabitIntents = [];
  let succeededCount = 0;
  let failedCount = 0;
  let lastFailureMessage = "";

  for (const outcome of outcomes) {
    if (outcome.status === "rejected") {
      failedCount += 1;
      lastFailureMessage =
        outcome.reason instanceof Error ? outcome.reason.message : String(outcome.reason);
      continue;
    }
    const { target, accepted, failed, failureMessage } = outcome.value;
    if (accepted > 0) {
      steps.push({ deviceId: target.deviceId, commands: target.restoreCommands });
      kindMap.set(target.deviceId, target.previousKind);
    }
    if (!failed && accepted === target.commands.length) {
      succeededCount += 1;
      succeededHabitIntents.push(...target.habitIntents);
    } else {
      failedCount += 1;
      if (failureMessage) lastFailureMessage = failureMessage;
    }
  }

  const habitReceipt = succeededHabitIntents.length > 0 ? recordHabits(host, succeededHabitIntents) : null;
  if (steps.length > 0) {
    host.lastManuallyUsedLightId = planned.nextLastManuallyUsedLightId;
    const undoAction: UndoAction = {
      summary: tr3(`已执行「${planned.title}」`, `已執行「${planned.title}」`, `Executed "${planned.title}"`),
      steps,
      expiresAtMs: Date.now() + 10 * 60 * 1000,
      habitReceipt: habitReceipt ?? undefined,
    };
    recordUndoKindSnapshots(undoAction, kindMap);
    host.lastUndoAction = undoAction;
  }

  host.replyBanner =
    failedCount > 0
      ? {
          text: t("已执行 {ok} 项，{failed} 项失败。{message}", {
            ok: succeededCount,
            failed: failedCount,
            message: lastFailureMessage,
          }),
          source: t("控制失败"),
          isError: true,
        }
      : {
          text: tr3(`已执行「${planned.title}」`, `已執行「${planned.title}」`, `Executed "${planned.title}"`),
          source: t("本地直达"),
        };
  host.render();
}

export function isControlBlockedWhileLocked(
  host: Pick<LockGuardHost, "settings">,
): Promise<boolean> {
  return isWorkstationLockBlockingControl(host);
}

export function getLockBlockCount(host: object): number {
  return hostState(host).lockBlockCount;
}

/**
 * Records a write refused because Windows is locked and shows why. Every lock refusal (the entry
 * check and the late re-checks right before a send) goes through here, so a manual run of a missed
 * timer that the lock stops is put back in the missed list.
 */
export function recordWorkstationLockBlock(
  host: LockGuardHost,
  options?: { readonly beforeRender?: () => void },
): void {
  hostState(host).lockBlockCount += 1;
  host.replyBanner = {
    text: t("屏幕已锁定，已拦截设备控制指令"),
    source: t("锁屏保护"),
    isError: true,
  };
  options?.beforeRender?.();
  host.render();
}

export async function rejectIfControlBlockedWhileLocked(
  host: LockGuardHost,
  options?: { readonly beforeRender?: () => void },
): Promise<boolean> {
  if (!(await isControlBlockedWhileLocked(host))) return false;
  recordWorkstationLockBlock(host, options);
  return true;
}

export async function runScheduledCommandWithLockGuard(
  host: MenuMijiaWindowsApp,
  item: import("../core/models.js").ScheduledCommand,
  runner: (allowWhileLocked: boolean) => Promise<void>,
): Promise<void> {
  const state = hostState(host);
  // Read once, synchronously, while the timer tick is still on the stack: the runner carries it
  // as an explicit flag, because the tick depth is gone after the runner's first await.
  const allowWhileLocked = isInsideScheduledTimerTick();
  const beforeBlockedCount = state.lockBlockCount;
  await runner(allowWhileLocked);
  if (!allowWhileLocked && state.lockBlockCount > beforeBlockedCount) {
    if (!host.missedScheduledCommands.some((entry) => entry.id === item.id)) {
      host.missedScheduledCommands = [...host.missedScheduledCommands, item];
      host.scheduledCommandStore.persist();
      host.render();
    }
  }
}

export function dismissPendingUrlConfirmation(
  host: MenuMijiaWindowsApp,
  approved: boolean,
): void {
  const state = hostState(host);
  const pending = state.pendingUrlConfirmation;
  if (!pending) return;
  state.pendingUrlConfirmation = null;
  invokeTauriVoid("set_pin_popover", { pin: shouldKeepPopoverPinned(host) });
  pending.resolve(approved);
  host.render();
}

export function renderUrlConfirmationPrompt(host: MenuMijiaWindowsApp): string {
  const pending = hostState(host).pendingUrlConfirmation;
  if (!pending) return "";
  return `
    <div class="cc-prompt-backdrop" data-url-confirm-cancel></div>
    <div class="cc-prompt" role="alertdialog" aria-modal="true" aria-label="${t("允许外部链接控制设备？")}">
      <strong>${t("允许外部链接控制设备？")}</strong>
      <p style="margin: 6px 0; font-size: 13px; line-height: 1.45;">${host.escapeHtml(pending.description)}</p>
      <small>${t("网页和其它应用都可以打开这个链接。确认后只执行这一次。")}</small>
      <div class="cc-prompt-actions">
        <button type="button" class="cc-btn-secondary" id="btn-url-confirm-cancel">${t("取消")}</button>
        <button type="button" class="cc-btn-primary" id="btn-url-confirm-run">${t("执行一次")}</button>
      </div>
    </div>`;
}

function bindUrlConfirmationEventsAfterRender(host: MenuMijiaWindowsApp): void {
  if (!hasPendingUrlConfirmation(host)) return;
  const cancelBtn = host.root.querySelector<HTMLButtonElement>("#btn-url-confirm-cancel");
  const runBtn = host.root.querySelector<HTMLButtonElement>("#btn-url-confirm-run");
  cancelBtn?.addEventListener("click", () => dismissPendingUrlConfirmation(host, false));
  runBtn?.addEventListener("click", () => dismissPendingUrlConfirmation(host, true));
  host.root
    .querySelectorAll<HTMLElement>("[data-url-confirm-cancel]")
    .forEach((el) =>
      el.addEventListener("click", () => dismissPendingUrlConfirmation(host, false)),
    );
  const promptEl = host.root.querySelector<HTMLElement>(".cc-prompt");
  if (cancelBtn && promptEl && !promptEl.contains(document.activeElement)) {
    cancelBtn.focus();
  }
}

/**
 * Formats a concise live summary for the Windows system tray tooltip:
 * primary environment reading (temperature / humidity) + active-on device count.
 */
export function formatDynamicTraySummary(
  readings: readonly EnvironmentReading[],
  devices: readonly SmartDevice[],
): string | null {
  const parts: string[] = [];
  const primary = readings.find((r) => r.temperature !== null || r.humidity !== null);
  if (primary) {
    const envTokens: string[] = [];
    if (primary.temperature !== null) envTokens.push(formatTemperature(primary.temperature, undefined, 1));
    if (primary.humidity !== null) envTokens.push(`${Math.round(primary.humidity)}%`);
    if (envTokens.length > 0) parts.push(envTokens.join(" "));
  }
  if (devices.length > 0) {
    const activeCount = devices.filter((d) => d.isOnline && isActiveDevice(d)).length;
    parts.push(
      activeCount > 0
        ? tr3("{count} 台开启", "{count} 台開啟", "{count} on", { count: activeCount })
        : tr3("全部关闭", "全部關閉", "All off"),
    );
  }
  return parts.length > 0 ? parts.join(" · ") : null;
}

function syncDynamicTrayTooltip(host: MenuMijiaWindowsApp): void {
  const state = hostState(host);
  const summary = formatDynamicTraySummary(
    host.computedEnvironmentReadings,
    foldGrouped(host, host.devices),
  );
  if (state.lastTraySummary === summary) return;
  state.lastTraySummary = summary;
  invokeTauriVoid("set_tray_tooltip", { summary });
}

/**
 * Wraps the app for one external link, pinned to the data source it was opened against.
 *
 * `onOpenURL` awaits a prompt, a reveal and a device write; the user can switch Mi Home, sign out,
 * or switch HA in any of those gaps. Once `host.sourceRevision` moves, the device ids in the link
 * describe a home that is no longer on screen, so every mutating step refuses instead of
 * controlling a same-id device in the new account.
 */
function createUrlCommandHostAdapter(
  host: MenuMijiaWindowsApp,
  expectedRevision: number,
): AppURLCommandHost {
  const state = hostState(host);
  const revisionStillMatches = () => host.sourceRevision === expectedRevision;
  let createdUndoAction: UndoAction | null = null;
  // Check before opening a prompt so a type closed ahead of the refresh is refused up front.
  const deviceWriteGate = (deviceId: string): string | null => {
    if (host.settings.connectionMode === "demo" && !isDualSourceEnabled(host)) return null;
    return evaluateDeviceEntityWriteGate({
      targetKind: "device",
      targetIdOrEntityId: deviceId,
      resolvedActiveDeviceId: host.devices.some((d) => d.id === deviceId) ? deviceId : null,
      context: buildHostCapabilityContext(host),
      rejectUnknown: true,
      languagePreference: host.settings.interfaceLanguage,
    });
  };
  return {
    lockHost: host,
    get devices() {
      return host.devices;
    },
    get scenes() {
      return host.scenes;
    },
    get sourceRevision() {
      return host.sourceRevision;
    },
    // The queued-link path is a production write entry, so it needs the same hidden index the panel
    // and voice gates get; without it a closed type answers "missing device" (P3a-W, P3b-W).
    get hiddenDevices() {
      return host.hiddenDevices;
    },
    get settings() {
      return host.settings;
    },
    get layout() {
      return host.layout;
    },
    get pendingHighRisk() {
      return host.pendingHighRisk;
    },
    get replyBanner() {
      return host.replyBanner;
    },
    get expandedDeviceId() {
      return host.expandedDeviceId;
    },
    set expandedDeviceId(id: string | null) {
      host.expandedDeviceId = id;
    },

    async waitForInitialSnapshotIfNeeded(): Promise<void> {
      if (host.devices.length > 0 || !host.isSyncingCloud) return;
      const deadline = Date.now() + 2000;
      while (host.devices.length === 0 && host.isSyncingCloud && Date.now() < deadline) {
        await new Promise<void>((resolve) => window.setTimeout(resolve, 40));
      }
    },

    isControlBlockedByScreenLock(): Promise<boolean> {
      return isControlBlockedWhileLocked(host);
    },

    requestExternalUrlConfirmation(args): Promise<boolean> {
      // A hidden panel cannot show this modal, so the request is refused outright rather than
      // parked: an unseen prompt would hold the queue open forever.
      if (!revisionStillMatches() || isPanelHidden()) return Promise.resolve(false);
      if (state.pendingUrlConfirmation !== null) {
        const previous = state.pendingUrlConfirmation;
        state.pendingUrlConfirmation = null;
        previous.resolve(false);
      }
      return new Promise<boolean>((resolve) => {
        state.pendingUrlConfirmation = {
          description: args.description,
          commandLabel: args.commandLabel,
          sourceRevision: args.sourceRevision,
          resolve,
        };
        invokeTauriVoid("set_pin_popover", { pin: true });
        host.render();
      });
    },

    async revealPanelForExternalUrl(): Promise<void> {
      const invoke = window.__TAURI_INTERNALS__?.invoke;
      if (!invoke) return;
      try {
        await invoke("show_panel_for_url");
      } catch {
        // Ignore in headless test harnesses.
      }
    },

    setPendingHighRisk(next): void {
      if (revisionStillMatches()) host.setPendingHighRisk(next);
    },

    clearPendingHighRisk(): void {
      if (revisionStillMatches()) host.clearPendingHighRisk();
    },

    showExternalToast(message: string, isError: boolean): void {
      host.replyBanner = {
        text: message,
        source: t("外部链接"),
        ...(isError ? { isError: true } : {}),
      };
      host.render();
    },

    async executeSingleCommand(device, command, summary, intent, readBackPower): Promise<void> {
      if (!revisionStillMatches()) return;
      const beforeUndo = host.lastUndoAction;
      await host.executeSingleCommand(device, command, summary, intent, readBackPower);
      createdUndoAction = host.lastUndoAction !== beforeUndo ? host.lastUndoAction : null;
    },

    async applyCommand(command, readBackPower): Promise<boolean> {
      if (!revisionStillMatches()) return false;
      return host.applyCommand(command, readBackPower);
    },

    updateUndoCommandsForDevice(deviceId, commands, previousKind): void {
      if (!revisionStillMatches() || !createdUndoAction) {
        return;
      }
      const mutableSteps = createdUndoAction.steps as UndoStep[];
      for (let i = 0; i < mutableSteps.length; i += 1) {
        if (mutableSteps[i]!.deviceId === deviceId) {
          mutableSteps[i] = { deviceId, commands: [...commands] };
        }
      }
      recordUndoKindSnapshots(createdUndoAction, new Map([[deviceId, structuredClone(previousKind)]]));
    },

    async executeBuiltInSceneFromUrl(
      scene: BuiltInURLSceneId,
    ): Promise<{ readonly message: string; readonly isError: boolean }> {
      if (!revisionStillMatches()) {
        return {
          message: tr3("数据源已切换，已取消外部链接执行", "資料源已切換，已取消外部連結執行", "Data source changed; external link cancelled"),
          isError: true,
        };
      }
      if (scene === "lightsOff" || scene === "softNightLight" || scene === "climateSleepOff") {
        await executeBuiltInQuickAction(host, scene);
        const banner = host.replyBanner;
        return {
          message: banner?.text ?? "",
          isError: Boolean(banner?.isError),
        };
      }
      if (scene === "allOff") {
        const context = host.settings.connectionMode === "demo" && !isDualSourceEnabled(host)
          ? null
          : buildHostCapabilityContext(host);
        if (context) {
          const gateMsg = evaluateQuickActionSourceWriteGate({
            actionId: "lightsOff",
            scopeDevices: [],
            context,
            languagePreference: host.settings.interfaceLanguage,
          });
          if (gateMsg !== null) {
            host.replyBanner = { text: gateMsg, source: t("控制失败"), isError: true };
            host.render();
            return { message: gateMsg, isError: true };
          }
        }
        const { targets, skipped } = planWritableAllOff(
          foldGrouped(host, host.devices),
          host.settings.allOffOverrides,
          context,
        );
        const result = allOffResultText(targets.length, skipped);
        if (targets.length === 0) {
          return {
            message: skipped > 0
              ? result
              : tr3("当前没有开启的设备", "目前沒有開啟的裝置", "No active devices are currently on"),
            isError: false,
          };
        }
        const ok = await host.executeIntents(
          targets.map((d) => ({ targetId: d.id, operation: { kind: "power", isOn: false } })),
          result,
          t("一键全关"),
          { recordHabits: true },
        );
        return {
          message: host.replyBanner?.text ?? result,
          isError: !ok || Boolean(host.replyBanner?.isError),
        };
      }
      await host.performUndo();
      const banner = host.replyBanner;
      const noUndo =
        banner?.source === t("撤销提示") || Boolean(banner?.isError);
      return {
        message: banner?.text ?? tr3("没有可以撤销的操作", "沒有可以復原的操作", "Nothing to undo"),
        isError: noUndo,
      };
    },

    evaluateDeviceWriteGate: deviceWriteGate,

    isDeviceVisibleInPanel(deviceId: string): boolean {
      const dev = host.devices.find((d) => d.id === deviceId);
      if (!dev) return false;
      if (host.settings.hideOfflineDevices && !dev.isOnline) return false;
      return true;
    },

    focusDeviceFromUrl(deviceId: string): UrlDeviceFocusResult {
      if (!revisionStillMatches()) return "source-changed";
      if (host.activeSheet === "settings") {
        if (!host.requestCloseSettingsSheet()) return "unsaved-settings";
      } else {
        host.activeSheet = "none";
      }
      if (host.cameraLive.activeLiveCameraId !== null) {
        host.cameraLive.closeCameraLiveView();
      }
      host.panelSearch.query = "";
      const searchInput = host.root.querySelector<HTMLInputElement>("#command-input");
      if (searchInput) searchInput.value = "";
      host.selectRoom(null);
      const dev = host.devices.find((d) => d.id === deviceId);
      host.expandedDeviceId =
        dev && hasDetailDrawer(dev, host.deviceFacets?.[deviceId] ?? []) ? deviceId : null;
      host.panelSearch.selectedDeviceId = deviceId;
      host.panelSearch.explicitSelection = true;
      host.render();
      const escapedId =
        typeof CSS !== "undefined" && typeof CSS.escape === "function"
          ? CSS.escape(deviceId)
          : deviceId.replace(/["\\]/g, "\\$&");
      const card = host.root.querySelector<HTMLElement>(
        `[data-tile-id="${escapedId}"]`,
      );
      card?.scrollIntoView?.({ block: "nearest" });
      return "focused";
    },
  };
}

export function enqueueIncomingOpenUrl(
  host: MenuMijiaWindowsApp,
  rawUrl: string,
): Promise<void> {
  const state = hostState(host);
  // The stamp is taken here, at the moment the link arrives, not when it is finally dequeued.
  const sourceRevision = host.sourceRevision;
  return new Promise<void>((done) => {
    state.urlQueue.push({ url: rawUrl, sourceRevision, done });
    if (!state.isDrainingUrlQueue) {
      state.isDrainingUrlQueue = true;
      void (async () => {
        try {
          while (state.urlQueue.length > 0) {
            const item = state.urlQueue.shift()!;
            try {
              if (item.url.startsWith("menumijia://notification/")) {
                if (item.sourceRevision !== host.sourceRevision) continue;
                const actionMatch = /^menumijia:\/\/notification\/action\/([a-zA-Z0-9_-]{16,128})$/.exec(item.url);
                if (actionMatch?.[0] === item.url && actionMatch[1]) {
                  if (!host.timerCredentialsReady) {
                    await host.initialCredentialsReady;
                    if (item.sourceRevision !== host.sourceRevision || !host.root.isConnected) continue;
                  }
                  const outcome = await executeNotificationActionToken(host, actionMatch[1]);
                  if (outcome === "stale") {
                    await createUrlCommandHostAdapter(host, item.sourceRevision).revealPanelForExternalUrl();
                  }
                  continue;
                }
                // Toast view links can only navigate to an existing card (and doorbell live view) while unlocked.
                const match = /^menumijia:\/\/notification\/(safety|doorbell|leak|smoke|gas)\/([a-zA-Z0-9_.:@-]{1,128})$/.exec(item.url);
                const kind = match?.[1];
                const deviceId = match?.[2];
                if (match?.[0] !== item.url || !kind || !deviceId || deviceId === "." || deviceId === "..") continue;
                const adapter = createUrlCommandHostAdapter(host, item.sourceRevision);
                if (!host.timerCredentialsReady && !adapter.isDeviceVisibleInPanel?.(deviceId)) {
                  await host.initialCredentialsReady;
                  if (item.sourceRevision !== host.sourceRevision || !host.root.isConnected) continue;
                }
                if (await rejectIfControlBlockedWhileLocked(host)) continue;
                if (adapter.isDeviceVisibleInPanel?.(deviceId)) {
                  adapter.focusDeviceFromUrl(deviceId);
                  if (kind === "doorbell") {
                    const cam = host.devices.find((d) => d.id === deviceId);
                    if (cam && cam.kind.kind === "camera" && cam.isOnline && cameraSupportsLiveView(cam.kind)) {
                      host.cameraLive.openCameraLiveView(deviceId);
                    }
                  }
                }
                await adapter.revealPanelForExternalUrl();
                continue;
              }
              if (host.sourceRevision !== item.sourceRevision) {
                reportStaleExternalUrl(host);
                continue;
              }
              await onOpenURL(
                item.url,
                createUrlCommandHostAdapter(host, item.sourceRevision),
              );
            } finally {
              item.done();
            }
          }
        } finally {
          state.isDrainingUrlQueue = false;
        }
      })();
    }
  });
}

/**
 * Answers a link that outlived its data source. Without this the user would see nothing at all:
 * the device ids in the link refer to the home that is no longer loaded.
 */
function reportStaleExternalUrl(
  host: MenuMijiaWindowsApp,
  staleMessage = tr3("数据源已切换，已取消外部链接执行", "資料源已切換，已取消外部連結執行", "Data source changed; external link cancelled"),
): void {
  host.replyBanner = {
    text: staleMessage,
    source: t("外部链接"),
    isError: true,
  };
  host.render();
}

function bindUpdaterAndUrlEvents(host: MenuMijiaWindowsApp): void {
  const ownerWin = host.root.ownerDocument?.defaultView ?? window;
  ownerWin.addEventListener("menumijia:update-progress", (event: Event) => {
    if (!host.root.isConnected) return;
    const detail = (event as CustomEvent<unknown>).detail;
    if (!detail || typeof detail !== "object") return;
    const rec = detail as Record<string, unknown>;
    const downloadedBytes = Number(rec.downloadedBytes ?? 0);
    const totalBytes = Number(rec.totalBytes ?? 0);
    const bytesPerSec = Number(rec.bytesPerSec ?? 0);
    if (!Number.isFinite(downloadedBytes) || downloadedBytes < 0) return;
    updateProgressBySettings.set(host.settings, {
      downloadedBytes,
      totalBytes: Number.isFinite(totalBytes) && totalBytes >= 0 ? totalBytes : 0,
      bytesPerSec: Number.isFinite(bytesPerSec) && bytesPerSec >= 0 ? bytesPerSec : 0,
    });
    if (host.isInstallingUpdate) {
      host.queueBackgroundRender();
    }
  });

  if (host.isStandaloneSettingsWindow) return;

  ownerWin.addEventListener("menumijia:open-url", (event: Event) => {
    if (!host.root.isConnected) return;
    const detail = (event as CustomEvent<unknown>).detail;
    if (typeof detail === "string" && detail.trim() !== "") {
      void enqueueIncomingOpenUrl(host, detail);
    }
  });

  const invoke = window.__TAURI_INTERNALS__?.invoke;
  if (!invoke) return;

  if (host.settings.launchAtLogin) {
    void invoke("set_launch_at_login", { enabled: true }).catch(() => undefined);
  }

  void invoke<string[]>("drain_pending_open_urls")
    .then((urls) => {
      if (!Array.isArray(urls)) return;
      for (const url of urls) {
        if (typeof url === "string" && url.trim() !== "") {
          void enqueueIncomingOpenUrl(host, url);
        }
      }
    })
    .catch(() => undefined);
}
