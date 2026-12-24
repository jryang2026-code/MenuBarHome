import type { MenuMijiaWindowsApp } from "./app.js";
import { t } from "../core/i18n.js";
import {
  TILE_SIZES,
  chosenSize,
  isDevicePinned,
  pinnedDeviceIds,
  roomDisplayName,
  tr3,
  withAliases,
} from "./panelPrefs.js";
import { KIND_CHIP } from "./listCut.js";
import { SF_ICONS } from "./appConstants.js";
import { renderSettingsModal as renderSettingsModalView } from "./settingsViews.js";
import {
  isRoomOrderEditorOpen,
  renderRoomOrderEditorModal,
  snapshotRoomsForHost,
} from "./roomOrderEditor.js";
import type { HomeBackend } from "../core/models.js";
import { MiAccountScope } from "../core/miAccountsStore.js";
import {
  currentSourceMenuTitle,
  offlineFallbackBadgeText,
} from "../core/dualSourceProvider.js";
import { getHostActivityCenter } from "./activityStackView.js";
import {
  getHostDualSourceCoordinator,
  getHostDualSourceState,
  isDualSourceEnabled,
} from "./cloudRefresh.js";
import {
  isConnectionsAndDiagModalOpen,
  renderConnectionsAndDiagModal,
  resolveHostMiAccounts,
} from "./connectionsAndDiagView.js";
import { ManualControlPolicy } from "../core/assistant.js";
import { isSwitchMarkedAsLight, switchLightMarkIds } from "../core/switchLightMarks.js";
import { isEligibleLocalLightGroupMember, isLocalLightGroupId } from "../core/localLightGroup.js";
import { renderLocalLightGroupEditorModal } from "./localLightGroupViews.js";

export function renderHomeMenu(host: MenuMijiaWindowsApp): string {
    if (!host.isHomeMenuOpen) return "";
    const item = (id: string | null, label: string, count?: number) => `
      <button class="cc-menu-item ${host.settings.selectedHomeId === id ? "is-checked" : ""}" data-home="${host.escapeHtml(id ?? "")}">
        <span>${host.escapeHtml(label)}</span>${count !== undefined ? `<small>${count}</small>` : ""}
      </button>`;
    const accounts = resolveHostMiAccounts(host);
    const hasScopedHomes =
      accounts.length > 1 &&
      host.homes.some((h) => accounts.some((acc) => MiAccountScope.isOwned(h.id, acc.id)));
    const homesBlock =
      host.homes.length >= 2
        ? `${item(null, t("全部家庭"))}
           <div class="cc-menu-sep"></div>
           ${
             hasScopedHomes
               ? accounts
                   .map((acc) => {
                     const owned = host.homes.filter((h) => MiAccountScope.isOwned(h.id, acc.id));
                     if (owned.length === 0) return "";
                     return `<div class="cc-menu-label">${host.escapeHtml(acc.displayName)}</div>${owned
                       .map((h) => item(h.id, h.name, h.deviceCount))
                       .join("")}`;
                   })
                   .join("")
               : host.homes.map((h) => item(h.id, h.name, h.deviceCount)).join("")
           }
           <div class="cc-menu-sep"></div>`
        : "";
    return `
      <div class="cc-menu-scrim" data-close-menus></div>
      <div class="cc-menu cc-home-menu">
        ${homesBlock}
        <button class="cc-menu-item" data-open-conn-diag="accounts">
          <span>${host.escapeHtml(tr3("多账号与双源连接…", "多帳號與雙源連線…", "Multi-Account & Dual-Source…"))}</span>
        </button>
        <button class="cc-menu-item" data-open-conn-diag="title">
          <span>${host.escapeHtml(tr3("自定义面板标题…", "自訂面板標題…", "Custom Panel Title…"))}</span>
        </button>
      </div>`;
  }

export function renderContextMenu(host: MenuMijiaWindowsApp): string {
    const m = host.ctxMenu;
    if (!m) return "";
    const pos = `left:${Math.max(8, Math.min(m.x, window.innerWidth - 246))}px; top:${Math.max(8, Math.min(m.y, window.innerHeight - 350))}px`;
    if (!m.deviceId) {
      if (m.roomTarget) {
        const rid = host.escapeHtml(m.roomTarget.roomId);
        const shown = roomDisplayName(host.layout, m.roomTarget.roomId, m.roomTarget.originalName);
        const canMove = snapshotRoomsForHost(host.devices).length >= 2;
        return `
          <div class="cc-menu-scrim" data-close-menus></div>
          <div class="cc-menu" style="${pos}">
            <div class="cc-menu-title">${host.escapeHtml(shown)}</div>
            <button class="cc-menu-item" data-open-room-rename="${rid}">${host.escapeHtml(tr3("重命名房间…", "重新命名房間…", "Rename Room…"))}</button>
            ${
              canMove
                ? `<button class="cc-menu-item" data-quick-room-move="${rid}:-1">${host.escapeHtml(tr3("向前移动房间", "向前移動房間", "Move Room Earlier"))}</button>
                   <button class="cc-menu-item" data-quick-room-move="${rid}:1">${host.escapeHtml(tr3("向后移动房间", "向後移動房間", "Move Room Later"))}</button>`
                : ""
            }
            <div class="cc-menu-sep"></div>
            <button class="cc-menu-item" data-open-room-editor="rooms">${host.escapeHtml(tr3("调整房间与分类顺序…", "調整房間與分類順序…", "Reorder Rooms & Categories…"))}</button>
          </div>`;
      }
      if (m.kindTarget) {
        const chipTitle = t(KIND_CHIP[m.kindTarget].title);
        return `
          <div class="cc-menu-scrim" data-close-menus></div>
          <div class="cc-menu" style="${pos}">
            <div class="cc-menu-title">${host.escapeHtml(chipTitle)}</div>
            <button class="cc-menu-item" data-open-room-editor="kinds">${host.escapeHtml(tr3("调整设备分类顺序…", "調整設備分類順序…", "Reorder Category Pills…"))}</button>
            <button class="cc-menu-item" data-open-room-editor="rooms">${host.escapeHtml(tr3("调整房间与重命名…", "調整房間與重新命名…", "Reorder & Rename Rooms…"))}</button>
          </div>`;
      }
      if (!m.roomBar) return "";
      return `
        <div class="cc-menu-scrim" data-close-menus></div>
        <div class="cc-menu" style="${pos}">
          <div class="cc-menu-title">${host.escapeHtml(tr3("房间与分类栏", "房間與分類欄", "Rooms & Categories"))}</div>
          <button class="cc-menu-item" data-open-room-editor="rooms">${host.escapeHtml(tr3("调整房间与重命名…", "調整房間與重新命名…", "Reorder & Rename Rooms…"))}</button>
          <button class="cc-menu-item" data-open-room-editor="kinds">${host.escapeHtml(tr3("调整设备分类顺序…", "調整設備分類順序…", "Reorder Category Pills…"))}</button>
        </div>`;
    }
    if (isLocalLightGroupId(m.deviceId)) {
      const group = host.localLightGroups.find((g) => g.id === m.deviceId);
      if (!group) return "";
      const id = host.escapeHtml(group.id);
      const size = chosenSize(host.layout, host.pageKey, group.id);
      const pinned = isDevicePinned(group.id, host.layout);
      const pinnedList = pinnedDeviceIds(host.layout);
      const pinIdx = pinnedList.indexOf(group.id);
      return `
        <div class="cc-menu-scrim" data-close-menus></div>
        <div class="cc-menu" style="${pos}">
          <div class="cc-menu-title">${host.escapeHtml(group.name)}</div>
          <div class="cc-menu-label">${t("卡片大小（本页）")}</div>
          <div class="cc-menu-chips">
            ${TILE_SIZES.map((sz) => `<button class="cc-menu-chip ${size === sz.id ? "is-active" : ""}" data-set-size="${id}:${sz.id}">${sz.title}</button>`).join("")}
          </div>
          <div class="cc-menu-sep"></div>
          <button class="cc-menu-item ${pinned ? "is-checked" : ""}" data-toggle-pin="${id}">
            <span>${host.escapeHtml(pinned ? tr3("取消常用（置顶）", "取消常用（置頂）", "Remove from Favorites") : tr3("设为常用（置顶）", "設為常用（置頂）", "Pin to Favorites"))}</span>
          </button>
          ${
            pinned && pinnedList.length > 1
              ? `<div class="cc-menu-chips">
                  <button class="cc-menu-chip" data-move-pin="${id}:-1" ${pinIdx <= 0 ? "disabled" : ""}>${host.escapeHtml(tr3("↑ 常用前移", "↑ 常用前移", "↑ Move Earlier"))}</button>
                  <button class="cc-menu-chip" data-move-pin="${id}:1" ${pinIdx >= pinnedList.length - 1 ? "disabled" : ""}>${host.escapeHtml(tr3("↓ 常用后移", "↓ 常用後移", "↓ Move Later"))}</button>
                </div>`
              : ""
          }
          <button class="cc-menu-item" data-edit-local-group="${id}">${t("编辑灯组…")}</button>
          <button class="cc-menu-item ${group.hideMembers ? "is-checked" : ""}" data-toggle-group-hide-members="${id}">${t("隐藏成员单灯")}</button>
          <button class="cc-menu-item" data-start-editing>${t("编辑布局")}</button>
          <div class="cc-menu-sep"></div>
          <button class="cc-menu-item is-danger" data-delete-local-group="${id}">${t("删除灯组")}</button>
        </div>`;
    }
    const dev = host.devices.find((d) => d.id === m.deviceId);
    if (!dev) return "";
    const id = host.escapeHtml(dev.id);
    const size = chosenSize(host.layout, host.pageKey, dev.id);
    const pinned = isDevicePinned(dev.id, host.layout);
    const pinnedList = pinnedDeviceIds(host.layout);
    const pinIdx = pinnedList.indexOf(dev.id);
    const dualEnabled = isDualSourceEnabled(host);
    const dualState = dualEnabled ? getHostDualSourceState(host) : null;
    const route = dualState?.routes[dev.id] ?? null;
    const activeBackend: HomeBackend | null =
      route?.backend ??
      (dev.sourceBackend === "homeAssistant" || dev.sourceBackend === "xiaomiCloud"
        ? dev.sourceBackend
        : null);
    const storedPin = dualEnabled
      ? getHostDualSourceCoordinator(host).pinStorage.get(dev.id)
      : null;
    const pinnedBackend: HomeBackend | null =
      storedPin ?? route?.pinnedBackend ?? dev.pinnedBackend ?? null;
    const fallbackActive = Boolean(route?.fallbackActive ?? dev.fallbackActive);
    const showDualSourcePin =
      dualEnabled &&
      activeBackend !== null &&
      (Boolean(dualState?.pairedDeviceIds.has(dev.id)) ||
        (route !== null && route.alternateBackend !== null) ||
        pinnedBackend !== null ||
        fallbackActive);
    const dualSourceSection =
      showDualSourcePin && activeBackend
        ? `
          <div class="cc-menu-label" data-dual-source-header="${id}">
            <span>${host.escapeHtml(tr3("数据源锁定", "資料來源鎖定", "Data Source Pin"))}</span>
            ${
              fallbackActive
                ? `<span class="cc-inline-pill" data-dual-source-fallback="true" style="margin-left:6px;font-size:12px;padding:1px 6px;color:var(--win-caution);border-color:var(--win-caution-stroke);">${host.escapeHtml(
                    offlineFallbackBadgeText(host.settings.interfaceLanguage),
                  )}</span>`
                : ""
            }
          </div>
          <div class="cc-field-hint" data-dual-source-status="${id}" style="${
            fallbackActive
              ? "padding:0 10px 4px;margin:0;font-size:12px;color:var(--win-caution);"
              : "padding:0 10px 4px;margin:0;font-size:11px;"
          }">
            ${host.escapeHtml(
              currentSourceMenuTitle(
                activeBackend,
                pinnedBackend,
                fallbackActive,
                host.settings.interfaceLanguage,
              ),
            )}
          </div>
          <button class="cc-menu-item ${pinnedBackend === null ? "is-checked" : ""}" data-pin-device-id="${id}" data-pin-device-source="auto">
            <span>${host.escapeHtml(tr3("自动优先（HA）", "自動優先（HA）", "Automatic (Prefer HA)"))}</span>
          </button>
          <button class="cc-menu-item ${pinnedBackend === "homeAssistant" ? "is-checked" : ""}" data-pin-device-id="${id}" data-pin-device-source="homeAssistant">
            <span>${host.escapeHtml(tr3("固定走 Home Assistant", "固定走 Home Assistant", "Pin to Home Assistant"))}</span>
          </button>
          <button class="cc-menu-item ${pinnedBackend === "xiaomiCloud" ? "is-checked" : ""}" data-pin-device-id="${id}" data-pin-device-source="xiaomiCloud">
            <span>${host.escapeHtml(tr3("固定走米家云端", "固定走米家雲端", "Pin to Xiaomi Cloud"))}</span>
          </button>
          <div class="cc-menu-sep"></div>`
        : "";
    return `
      <div class="cc-menu-scrim" data-close-menus></div>
      <div class="cc-menu" style="${pos}">
        <div class="cc-menu-title">${host.escapeHtml(host.layout.aliases[dev.id] ?? dev.name)}</div>
        ${dualSourceSection}
        <div class="cc-menu-label">${t("卡片大小（本页）")}</div>
        <div class="cc-menu-chips">
          ${TILE_SIZES.map((sz) => `<button class="cc-menu-chip ${size === sz.id ? "is-active" : ""}" data-set-size="${id}:${sz.id}">${sz.title}</button>`).join("")}
        </div>
        <div class="cc-menu-sep"></div>
        <button class="cc-menu-item ${pinned ? "is-checked" : ""}" data-toggle-pin="${id}">
          <span>${host.escapeHtml(pinned ? tr3("取消常用（置顶）", "取消常用（置頂）", "Remove from Favorites") : tr3("设为常用（置顶）", "設為常用（置頂）", "Pin to Favorites"))}</span>
        </button>
        ${
          pinned && pinnedList.length > 1
            ? `<div class="cc-menu-chips">
                <button class="cc-menu-chip" data-move-pin="${id}:-1" ${pinIdx <= 0 ? "disabled" : ""}>${host.escapeHtml(tr3("↑ 常用前移", "↑ 常用前移", "↑ Move Earlier"))}</button>
                <button class="cc-menu-chip" data-move-pin="${id}:1" ${pinIdx >= pinnedList.length - 1 ? "disabled" : ""}>${host.escapeHtml(tr3("↓ 常用后移", "↓ 常用後移", "↓ Move Later"))}</button>
              </div>`
            : ""
        }
        <button class="cc-menu-item" data-rename-device="${id}">${t("重命名…")}</button>
        ${
          isEligibleLocalLightGroupMember(
            withAliases(host.layout, [dev])[0] ?? dev,
            switchLightMarkIds(),
          )
            ? `<button class="cc-menu-item" data-create-local-group="${id}">${t("创建灯组…")}</button>`
            : ""
        }
        ${
          ManualControlPolicy.wallSwitchMayControlLight(withAliases(host.layout, [dev])[0] ?? dev) &&
          isSwitchMarkedAsLight(dev.id)
            ? `<button class="cc-menu-item" data-unmark-switch-light="${id}">${t("撤销『这是灯』标记")}</button>`
            : ""
        }
        <button class="cc-menu-item" data-open-room-editor="rooms">${host.escapeHtml(tr3("调整房间与分类顺序…", "調整房間與分類順序…", "Reorder Rooms & Categories…"))}</button>
        <button class="cc-menu-item" data-start-editing>${t("编辑布局")}</button>
        <div class="cc-menu-sep"></div>
        <button class="cc-menu-item is-danger" data-hide-device="${id}">${host.escapeHtml(tr3("隐藏此设备", "隱藏此設備", "Hide This Device"))}</button>
      </div>`;
  }

export function renderPrompt(host: MenuMijiaWindowsApp): string {
    if (isRoomOrderEditorOpen(host)) {
      return renderRoomOrderEditorModal(host);
    }
    if (isConnectionsAndDiagModalOpen(host)) {
      return renderConnectionsAndDiagModal(host);
    }
    const p = host.prompt;
    if (p?.kind === "localLightGroupEditor") {
      return renderLocalLightGroupEditorModal(host, p);
    }
    if (!p || p.kind !== "renameDevice") return "";
    const dev = host.devices.find((d) => d.id === p.deviceId);
    const title = t("重命名设备");
    const placeholder = dev?.name ?? "";
    const value = host.layout.aliases[p.deviceId] ?? dev?.name ?? "";
    const hasAlias = Boolean(host.layout.aliases[p.deviceId]);
    return `
      <div class="cc-prompt-backdrop" data-prompt-cancel></div>
      <div class="cc-prompt">
        <strong>${title}</strong>
        <input id="prompt-input" class="cc-prompt-input" type="text" value="${host.escapeHtml(value)}" placeholder="${host.escapeHtml(placeholder)}" />
        <small>${t("只在本 App 显示，不会修改米家里的名字")}</small>
        <div class="cc-prompt-actions">
          ${hasAlias ? `<button class="cc-btn-secondary" id="btn-prompt-reset">${t("恢复原名")}</button>` : ""}
          <button class="cc-btn-secondary" data-prompt-cancel>${t("取消")}</button>
          <button class="cc-btn-primary" id="btn-prompt-save">${t("保存")}</button>
        </div>
      </div>`;
  }

export function renderOnboardingModal(_host: MenuMijiaWindowsApp): string {
    return `
      <div class="cc-sheet-backdrop">
        <div class="cc-sheet cc-onboarding-sheet" role="dialog" aria-modal="true" aria-label="${t("首次设置")}">
          <div class="cc-sheet-header">
            <h2 class="cc-sheet-title">${t("你家用哪个平台管理智能设备？")}</h2>
            <button class="cc-circle-btn is-small" id="btn-close-onboarding" title="${t("关闭引导")}" aria-label="${t("关闭引导")}">
              ${SF_ICONS.xmark}
            </button>
          </div>
          <div class="cc-sheet-footer">
            <button class="cc-btn-secondary" id="btn-skip-onboarding">${t("稍后设置")}</button>
            <button class="cc-btn-primary" id="btn-finish-onboarding">${t("进入控制中心")}</button>
          </div>
        </div>
      </div>
    `;
  }

export function renderSettingsModal(host: MenuMijiaWindowsApp): string {
    return renderSettingsModalView({
      settings: host.settings,
      devices: host.devices,
      scenes: host.scenes,
      availableUpdate: host.availableUpdate,
      activeTab: host.settingsTab,
      hotkeyNeedsHint: host.hotkeyNeedsHint,
      hotkeyRegistrationError: host.hotkeyRegistrationError,
      isPollingQR: host.isPollingQR,
      isRecordingHotkey: host.isRecordingHotkey,
      panelAnchor: host.panelAnchor,
      qrStatusText: host.qrStatusText,
      qrTicket: host.qrTicket,
      isCheckingUpdate: host.isCheckingUpdate,
      isInstallingUpdate: host.isInstallingUpdate,
      updateStatusMessage: host.updateStatusMessage,
      activityCenter: getHostActivityCenter(host),
      sourceRevision: host.sourceRevision,
      connDiagHost: host,
      layout: host.layout,
      localLightGroups: host.localLightGroups,
      escapeHtml: (value) => host.escapeHtml(value),
    });
  }
