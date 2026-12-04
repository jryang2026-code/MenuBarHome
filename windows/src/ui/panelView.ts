import type { MenuMijiaWindowsApp } from "./app.js";
import { t, tr3 } from "../core/i18n.js";
import { normalizeSearch } from "../core/panelSearch.js";
import { availableQuickActions, trText, type QuickActionId } from "../core/quickActions.js";
import {
  bindActivityStackAfterRender,
  renderClassicUnifiedUpperStack,
} from "./activityStackView.js";
import { SF_ICONS } from "./appConstants.js";
import { renderConnectionStatus, resolveConnectionStatus, type ConnectionStatusPresentation } from "./connectionStatus.js";
import { applyPanelOpacity, hiddenDeviceIds } from "./panelPrefs.js";
import {
  readPanelQuickDrawerExpanded,
  renderPanelQuickDrawerToggle,
} from "./panelQuickDrawer.js";
import { computeHomeSummary, formatHomeSummaryCapsuleTitle, type HomeSummaryCapsule } from "../core/homeSummary.js";
import { isSwitchMarkedAsLight } from "../core/switchLightMarks.js";
import { getTemperatureUnit } from "../core/temperature.js";
import { quickActions } from "./demo.js";
import { quickActionScopeDevices, reconcileUndoBannerHoverAfterRender } from "./speechGuard.js";
import { renderEditLayoutToolbar, renderHiddenDevicesTray } from "./roomOrderEditor.js";
import { effectivePanelHomeTitle } from "./connectionsAndDiagView.js";
import { syncSensorHistoryHost } from "./sensorHistoryView.js";
import { renderDiffPreviewCard } from "./diffPreviewView.js";

/** A full-width status row costs two footer lines; footer actions need more headroom than a bare label. */
const FULL_WIDTH_STATUS_COLUMNS = 20;
const ACTION_STATUS_COLUMNS = 16;

/** CJK and emoji glyphs take roughly two Latin columns, so `String.length` is the wrong wrap threshold. */
function visualColumns(text: string): number {
  let columns = 0;
  for (const char of text) {
    const code = char.codePointAt(0) ?? 0;
    const wide = (code >= 0x1100 && code <= 0x115f)
      || code === 0x2329 || code === 0x232a
      || (code >= 0x2e80 && code <= 0xa4cf)
      || (code >= 0xac00 && code <= 0xd7a3)
      || (code >= 0xf900 && code <= 0xfaff)
      || (code >= 0xfe30 && code <= 0xfe6f)
      || (code >= 0xff00 && code <= 0xff60)
      || (code >= 0xffe0 && code <= 0xffe6)
      || (code >= 0x1f300 && code <= 0x1f64f)
      || (code >= 0x1f900 && code <= 0x1f9ff);
    columns += wide ? 2 : 1;
  }
  return columns;
}

/**
 * Healthy copy must stay on the same row as the footer actions in every language: `Devices synced` is 14 ASCII
 * characters while 设备同步正常 measures 12 visual columns, so a character count cannot drive the threshold.
 */
export function isVerboseConnectionFooter(status: ConnectionStatusPresentation): boolean {
  if (status.tone === "online" && !status.action) return false;
  return visualColumns(status.text) > (status.action ? ACTION_STATUS_COLUMNS : FULL_WIDTH_STATUS_COLUMNS);
}

export function renderStatusSubtitleHtml(host: MenuMijiaWindowsApp): string {
  if (host.isEditingLayout) {
    return host.escapeHtml(
      tr3(
        "拖动卡片调整顺序，右键卡片可改大小",
        "拖曳卡片調整順序，右鍵卡片可改大小",
        "Drag to reorder, right-click a card to resize",
      ),
    );
  }
  const parts = host.classicStatusSummaryParts;
  if (!parts.isInteractive) {
    return host.escapeHtml(parts.summary);
  }
  const isSelected = host.listCut.kind === "active";
  const ariaLabel = t("筛选开启中的设备（{summary}）", { summary: parts.summary });
  const tooltip = isSelected
    ? t("再次点击恢复显示全部设备")
    : t("点击只看当前开启中的设备");
  const trailing = parts.trailing
    ? `<span class="cc-subtitle-trailing">${host.escapeHtml(parts.trailing)}</span>`
    : "";
  return `<button type="button" id="btn-filter-active" class="cc-subtitle-filter${isSelected ? " is-active" : ""}" aria-pressed="${isSelected}" aria-label="${host.escapeHtml(ariaLabel)}" title="${host.escapeHtml(tooltip)}">${host.escapeHtml(parts.summary)}</button>${trailing}`;
}

export function syncStatusSubtitleDom(host: MenuMijiaWindowsApp, subtitle: HTMLElement): boolean {
  if (host.isEditingLayout) {
    if (subtitle.querySelector("#btn-filter-active")) return false;
    const text = tr3(
      "拖动卡片调整顺序，右键卡片可改大小",
      "拖曳卡片調整順序，右鍵卡片可改大小",
      "Drag to reorder, right-click a card to resize",
    );
    if (subtitle.textContent !== text) subtitle.textContent = text;
    return true;
  }
  const parts = host.classicStatusSummaryParts;
  if (!parts.isInteractive) {
    if (subtitle.querySelector("#btn-filter-active")) return false;
    if (subtitle.textContent !== parts.summary) subtitle.textContent = parts.summary;
    return true;
  }
  const btn = subtitle.querySelector<HTMLButtonElement>("#btn-filter-active");
  if (!btn) return false;
  const isSelected = host.listCut.kind === "active";
  const ariaLabel = t("筛选开启中的设备（{summary}）", { summary: parts.summary });
  const tooltip = isSelected
    ? t("再次点击恢复显示全部设备")
    : t("点击只看当前开启中的设备");
  if (btn.textContent !== parts.summary) btn.textContent = parts.summary;
  btn.classList.toggle("is-active", isSelected);
  btn.setAttribute("aria-pressed", String(isSelected));
  btn.setAttribute("aria-label", ariaLabel);
  btn.setAttribute("title", tooltip);
  let trailingEl = subtitle.querySelector<HTMLElement>(".cc-subtitle-trailing");
  if (parts.trailing) {
    if (!trailingEl) {
      trailingEl = subtitle.ownerDocument.createElement("span");
      trailingEl.className = "cc-subtitle-trailing";
      subtitle.append(trailingEl);
    }
    if (trailingEl.textContent !== parts.trailing) trailingEl.textContent = parts.trailing;
  } else {
    trailingEl?.remove();
  }
  return true;
}

export function renderPanel(host: MenuMijiaWindowsApp): void {
  const isDemo = host.settings.connectionMode === "demo";
  const scheme = host.effectiveAppearance;
  const quickDrawerExpanded = readPanelQuickDrawerExpanded();
  host.root.dataset.quickDrawer = quickDrawerExpanded ? "expanded" : "collapsed";
  host.root.dataset.scheme = scheme;
  applyPanelOpacity(host.root, host.settings.panelOpacity);
  host.root.classList.toggle("is-native-host", Boolean(window.__TAURI_INTERNALS__));
  const popoverClass = [
    "cc-popover",
    "cc-rim is-unified-popover",
    `scheme-${scheme}`,
    host.isEditingLayout ? "is-editing" : "",
  ]
    .filter(Boolean)
    .join(" ");
  if (host.isStandaloneSettingsWindow) {
    // The standalone Settings window uses a translucent Win11 Mica backdrop; never mount the
    // main control-center panel behind `.cc-sheet-backdrop` or it bleeds through as ghosting (#676).
    const standaloneContent = `
      ${host.activeSheet === "onboarding" ? host.renderOnboardingModal() : host.renderSettingsModal()}
      ${host.renderPrompt()}`;
    host.pipeline.patchPopover(host, popoverClass, standaloneContent);
    host.pipeline.eventScope.rebind(host.root, () => {
      host.bindEvents();
    });
    return;
  }
  syncSensorHistoryHost(host);
  const notifStack = renderClassicUnifiedUpperStack(host);
  const allOffButton = host.renderAllOffControl();
  const allOffHelper = allOffButton ? host.allOffHelperText() : "";
  const allOffStack = allOffButton
    ? `<div class="cc-all-off-stack">${allOffButton}${allOffHelper ? `<span class="cc-all-off-caption">${host.escapeHtml(allOffHelper)}</span>` : ""}</div>`
    : "";
  const headerHtml = `
        <header class="cc-header">
          <div class="cc-header-top">
            <div class="cc-title-group">
              <div class="cc-home-emblem cc-home-badge ${host.activeDeviceCount > 0 ? "is-active" : ""}" aria-hidden="true">${SF_ICONS.houseFill}</div>
              <div class="cc-title-stack">
                <div class="cc-title-row">
                  <button class="cc-home-switch" id="btn-home-menu" type="button" aria-expanded="${host.isHomeMenuOpen}" aria-label="${t("切换家庭")}">
                    <span class="cc-home-caret ${host.isHomeMenuOpen ? "is-open" : ""}">${SF_ICONS.chevronDown}</span>
                    <span class="cc-home-title">${host.escapeHtml(effectivePanelHomeTitle(host))}</span>
                  </button>
                  ${isDemo ? `<span class="cc-mode-pill is-demo">${t("演示预览")}</span>` : ""}
                </div>
                <div class="cc-subtitle">${renderStatusSubtitleHtml(host)}</div>
              </div>
            </div>

            <div class="cc-header-controls">
              ${
                host.isEditingLayout
                  ? `<button type="button" class="cc-edit-done-chip" data-done-editing="true">${host.escapeHtml(trText("完成", "Done"))}</button>`
                  : `<button type="button" class="cc-circle-btn is-small" id="btn-edit-layout" data-start-editing title="${t("编辑布局")}" aria-label="${t("编辑布局")}">${SF_ICONS.pencil}</button>`
              }
              ${allOffStack}
            </div>
          </div>
        </header>`;
  const kindBarHtml = host.renderKindBar();
  const roomOrderBtnHtml = `<button
                class="cc-circle-btn is-small"
                id="btn-room-order-editor"
                title="${tr3("房间与类别顺序", "房間與類別順序", "Room & Category Order")}"
                aria-label="${tr3("房间与类别顺序", "房間與類別順序", "Room & Category Order")}"
              >
                ${SF_ICONS.arrowUpArrowDown}
              </button>`;
  const gridToggleBtnHtml = `<button
                class="cc-circle-btn is-small ${host.settings.isCompactGridMode ? "is-active" : ""}"
                id="btn-toggle-grid"
                title="${host.settings.isCompactGridMode ? t("切换为单列详情视图") : t("切换为胶囊控制网格")}"
                aria-label="${host.settings.isCompactGridMode ? t("切换为单列详情视图") : t("切换为胶囊控制网格")}"
                aria-pressed="${host.settings.isCompactGridMode}"
              >
                ${host.settings.isCompactGridMode ? SF_ICONS.grid2x2 : SF_ICONS.grid1x2}
              </button>`;
  const offlineToggleLabel = t("隐藏离线设备");
  const offlineToggleBtnHtml = `<button
                class="cc-circle-btn is-small ${host.settings.hideOfflineDevices ? "is-selected" : ""}"
                id="btn-toggle-hide-offline"
                title="${offlineToggleLabel}"
                aria-label="${offlineToggleLabel}"
                aria-pressed="${host.settings.hideOfflineDevices}"
              >
                ${SF_ICONS.filter}
              </button>`;
  const controlsHtml = `
          <div class="cc-assistant-section">
            <div class="cc-spotlight-bar">
              <span class="cc-spotlight-icon">${SF_ICONS.search}</span>
              <input
                id="command-input"
                class="cc-spotlight-input"
                type="text"
                placeholder="${t("搜索设备，或直接说一句话")}"
                value="${host.escapeHtml(host.panelSearch.query)}"
                autocomplete="off"
                aria-description="${t("Ctrl+F 聚焦，↑↓ 选择，回车开关或执行口令，→ 展开，Esc 清空")}"
                aria-label="${t("搜索设备或输入指令")}"
                ${host.isResolvingIntent ? "disabled" : ""}
              />
              ${host.panelSearch.query ? `<span class="cc-search-count" role="status">${host.presentationDevices.length}</span><button class="cc-circle-btn is-small" id="btn-clear-search" aria-label="${t("清空输入")}">×</button>` : ""}
              <button
                id="btn-send"
                class="cc-spotlight-send"
                title="${t("执行指令 (Enter)")}"
                aria-label="${t("执行指令")}"
                ${host.isResolvingIntent ? "disabled" : ""}
              >
                ${SF_ICONS.arrowUpCircle}
              </button>
            </div>
            ${renderDiffPreviewCard(host)}
          </div>

          ${quickStrip(host)}

          <div class="cc-room-bar">
            <div class="cc-room-track">
              <div class="cc-room-scroll">
                <span class="cc-tab-indicator" aria-hidden="true"></span>
                ${[{ id: null, name: t("全部") }, ...host.roomOptions]
                  .map((room) => {
                    const pressed = room.id === null
                      ? host.listCut.kind === "all"
                      : host.listCut.kind === "room" && host.listCut.roomId === room.id;
                    return `
                  <button
                    class="cc-room-pill ${pressed ? "is-active" : ""}"
                    data-room="${host.escapeHtml(room.id === null ? "全部" : room.name)}"
                    ${room.id === null ? "" : `data-room-id="${host.escapeHtml(room.id)}"`}
                    aria-pressed="${pressed}"
                  >
                    ${host.escapeHtml(room.id === null ? t("全部") : room.name)}
                  </button>
                `;
                  })
                  .join("")}
              </div>
            </div>
            <div class="cc-room-tools">
              ${renderPanelQuickDrawerToggle(host, quickDrawerExpanded)}
              ${roomOrderBtnHtml}${gridToggleBtnHtml}${offlineToggleBtnHtml}
            </div>
          </div>
          ${kindBarHtml ? `<div class="cc-kind-bar" role="toolbar" aria-label="${host.escapeHtml(tr3("设备类型筛选", "設備類型篩選", "Filter by device type"))}"><div class="cc-room-scroll cc-kind-scroll"><span class="cc-tab-indicator" aria-hidden="true"></span>${kindBarHtml}</div></div>` : ""}
          ${renderHomeSummaryRow(host)}`;
  const layoutEditToast = host.showsLayoutEditHint
    ? `<div class="cc-layout-edit-toast" role="status" data-layout-edit-toast>${host.escapeHtml(t("已进入布局编辑，按 Esc 或点完成退出。"))}</div>`
    : "";
  const scrollAreaHtml = `
        <main class="cc-scroll-area" aria-label="${t("设备列表")}">
          ${renderEditLayoutToolbar(host)}
          ${layoutEditToast}
          ${host.renderDeviceGrid()}
          ${renderHiddenDevicesTray(host)}
        </main>`;
  const verboseFooter = isVerboseConnectionFooter(resolveConnectionStatus(host));
  const footerHtml = `
        <footer class="cc-footer${verboseFooter ? " is-verbose-status" : ""}">
          <div class="cc-footer-status">
            ${footerStatus(host)}
          </div>

          <div class="cc-footer-actions">
            ${
              host.availableUpdate
                ? `<button class="cc-footer-pill is-accent" id="btn-footer-update" title="${t("发现新版本 v{version}", { version: host.availableUpdate.version })}">
                    <span>${t("更新 v{version}", { version: host.availableUpdate.version })}</span>
                  </button>`
                : ""
            }
            ${
              host.settings.connectionMode !== "homeAssistant" && (!host.settings.miSession || isDemo)
                ? `<button class="cc-footer-pill is-accent" id="btn-footer-qr" title="${t("用手机米家 App 扫码直连真实设备")}">
                    ${SF_ICONS.qrcode}
                    <span>${t("扫码直连")}</span>
                  </button>`
                : ""
            }
            <button
              class="cc-footer-icon-btn ${host.isSyncingCloud ? "is-spinning" : ""}"
              id="btn-refresh"
              title="${t("立即同步最新设备状态")}"
              aria-label="${t("立即同步最新设备状态")}"
            >
              ${SF_ICONS.arrowClockwise}
            </button>
            <button
              class="cc-footer-icon-btn"
              id="btn-settings"
              title="${t("打开设置")}"
              aria-label="${t("打开设置")}"
            >
              ${SF_ICONS.sliderHorizontal}
            </button>
          </div>
        </footer>`;
  const overlaysHtml = `
      ${host.activeSheet === "onboarding" ? host.renderOnboardingModal() : ""}
      ${host.activeSheet === "settings" ? host.renderSettingsModal() : ""}
      ${host.cameraLive.activeLiveCameraId !== null ? host.cameraLive.renderCameraLiveModal() : ""}
      ${host.renderRoomBrowseMenu()}
      ${host.renderHomeMenu()}
      ${host.renderContextMenu()}
      ${host.renderPrompt()}`;
  const innerContent = `${headerHtml}<div class="cc-classic-upper-stack" data-slot="classic-upper">${notifStack}</div>${controlsHtml}${scrollAreaHtml}${footerHtml}${overlaysHtml}`;
  host.pipeline.patchPopover(host, popoverClass, innerContent);
  host.pipeline.eventScope.rebind(host.root, () => {
    host.bindEvents();
    reconcileUndoBannerHoverAfterRender(host);
    bindActivityStackAfterRender(host);
    host.root.querySelectorAll<HTMLElement>("[data-done-editing]").forEach((btn) => {
      btn.addEventListener("click", () => host.stopEditing());
    });
  });
}

function footerStatus(host: MenuMijiaWindowsApp): string {
  return renderConnectionStatus(host);
}

function quickActionIcon(id: QuickActionId): string {
  switch (id) {
    case "lightsOff":
      return SF_ICONS.lightbulbFill;
    case "softNightLight":
      return SF_ICONS.moonStarsFill;
    case "climateSleepOff":
      return SF_ICONS.snowflake;
  }
}

function quickStrip(host: MenuMijiaWindowsApp): string {
  if (!host.settings.showQuickActionsBar) return "";
  if (host.settings.connectionMode === "demo") {
    const pills = quickActions().map(
      (act) => `<button class="cc-quick-pill tint-${act.tint}" data-scene-cmd="${host.escapeHtml(act.command)}"><span class="cc-quick-icon">${act.icon}</span><span>${host.escapeHtml(act.title)}</span></button>`,
    ).join("");
    return `<section class="cc-quick-strip" data-quick-drawer-item>${pills}</section>`;
  }
  const builtIns = availableQuickActions(quickActionScopeDevices(host)).map(
    (act) =>
      `<button class="cc-quick-pill tint-${act.tint}" data-scene-cmd="${host.escapeHtml(act.command)}"><span class="cc-quick-icon">${quickActionIcon(act.id)}</span><span>${host.escapeHtml(act.title)}</span></button>`,
  );
  const scenePills = host.scenes.map(
          (scene) =>
            `<button class="cc-quick-pill tint-blue" data-ha-scene="${host.escapeHtml(scene.id)}"><span class="cc-quick-icon">${SF_ICONS.sparkles}</span><span>${host.escapeHtml(scene.name)}</span></button>`,
  );
  const allPills = [...builtIns, ...scenePills];
  if (allPills.length === 0) return "";
  return `<section class="cc-quick-strip" data-quick-drawer-item>${allPills.join("")}</section>`;
}

function homeSummaryCapsuleIcon(capsule: HomeSummaryCapsule): string {
  switch (capsule.kind) {
    case "alerts":
      return SF_ICONS.activityPulse;
    case "lightsOn":
      return SF_ICONS.lightbulbFill;
    case "doorsOpen":
      return SF_ICONS.houseFill;
    case "indoorTemp":
      return SF_ICONS.sensorFill;
  }
}

export function renderHomeSummaryRow(host: MenuMijiaWindowsApp): string {
  if (!host.settings.showHomeSummaryRow || host.isEditingLayout || normalizeSearch(host.panelSearch.query)) {
    return "";
  }
  const hiddenSet = new Set(hiddenDeviceIds(host.layout));
  const candidates = host.devices.filter((dev) => !hiddenSet.has(dev.id));
  const lightMarkedSwitchIds = new Set(
    candidates.filter((dev) => isSwitchMarkedAsLight(dev.id)).map((dev) => dev.id),
  );
  const alerts = host.activityCenter?.recentSafetyAlerts.map((entry) => entry.alert) ?? [];
  const summary = computeHomeSummary({ devices: candidates, alerts, lightMarkedSwitchIds });
  if (summary.isEmpty) return "";

  const unit = getTemperatureUnit();
  const pillsHtml = summary.capsules
    .map((capsule) => {
      const title = formatHomeSummaryCapsuleTitle(capsule, unit);
      const selected =
        capsule.filterTag !== null &&
        host.listCut.kind === "deviceKind" &&
        host.listCut.tag === capsule.filterTag;
      const severityClass =
        capsule.kind === "alerts"
          ? capsule.alertSeverity === "alert"
            ? "is-alert"
            : "is-warning"
          : `is-${capsule.kind}`;
      const targetDevice = capsule.targetDeviceIds[0] ?? "";
      return `<button
        type="button"
        class="cc-home-summary-pill ${severityClass} ${selected ? "is-active" : ""}"
        data-home-summary-capsule="${capsule.kind}"
        ${capsule.filterTag ? `data-home-summary-tag="${capsule.filterTag}"` : ""}
        ${targetDevice ? `data-home-summary-device="${host.escapeHtml(targetDevice)}"` : ""}
        aria-pressed="${selected}"
        aria-label="${host.escapeHtml(title)}"
        title="${host.escapeHtml(title)}"
      >
        <span class="cc-home-summary-icon" aria-hidden="true">${homeSummaryCapsuleIcon(capsule)}</span>
        <span class="cc-home-summary-label">${host.escapeHtml(title)}</span>
      </button>`;
    })
    .join("");

  return `<div class="cc-home-summary-row" data-home-summary-row role="toolbar" aria-label="${host.escapeHtml(t("我家现在摘要"))}">${pillsHtml}</div>`;
}
