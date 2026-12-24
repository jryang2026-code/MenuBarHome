/**
 * UI views and event bindings for Windows Local Light Groups, mirroring macOS
 * `Sources/MenuBarMijiaApp/Classic/ClassicLocalLightGroupViews.swift`.
 */

import { t } from "../core/i18n.js";
import {
  LOCAL_LIGHT_GROUP_MAX_MEMBERS,
  LOCAL_LIGHT_GROUP_MIN_MEMBERS,
  isEligibleLocalLightGroupMember,
  localLightGroupMembershipNote,
  localLightGroupValidationMessage,
  resolveLocalLightGroupState,
  type LocalLightGroup,
  type LocalLightGroupState,
  type LocalLightGroupValidationError,
} from "../core/localLightGroup.js";
import { devicePresentsAsActive, type SmartDevice } from "../core/models.js";
import { switchLightMarkIds } from "../core/switchLightMarks.js";
import type { MenuMijiaWindowsApp } from "./app.js";
import { SF_ICONS } from "./appConstants.js";
import { toggleDeviceForHost } from "./bindEvents.js";
import { renderLiquidGlassSlider } from "./liquidGlassSlider.js";
import {
  setLocalLightGroupBrightness,
  setLocalLightGroupColorTemp,
} from "./localLightGroupControl.js";
import { roomDisplayName, withAliases } from "./panelPrefs.js";

export type LocalLightGroupEditorTarget =
  | { readonly kind: "create"; readonly preselectedDeviceId?: string }
  | { readonly kind: "edit"; readonly groupId: string };

export interface LocalLightGroupEditorDraft {
  readonly kind: "localLightGroupEditor";
  readonly target: LocalLightGroupEditorTarget;
  name: string;
  selectedIds: string[];
  readonly preservedMissingIds: readonly string[];
  readonly initialIneligibleCount: number;
  hideMembers: boolean;
  validationError: LocalLightGroupValidationError | null;
  confirmingDelete: boolean;
}

export interface EligibleRoomSection {
  readonly id: string;
  readonly title: string;
  readonly devices: readonly SmartDevice[];
}

export function eligibleLocalLightGroupMembersForHost(host: MenuMijiaWindowsApp): SmartDevice[] {
  const marks = switchLightMarkIds();
  const eligible = withAliases(host.layout, host.devices).filter((dev) =>
    isEligibleLocalLightGroupMember(dev, marks),
  );
  const roomOrder = host.roomOptions;
  const roomRank = new Map<string, number>();
  roomOrder.forEach((opt, idx) => {
    if (!roomRank.has(opt.id)) roomRank.set(opt.id, idx);
  });
  return eligible
    .map((device, index) => ({ device, index }))
    .sort((a, b) => {
      const ra = roomRank.get(a.device.roomId) ?? Number.MAX_SAFE_INTEGER;
      const rb = roomRank.get(b.device.roomId) ?? Number.MAX_SAFE_INTEGER;
      if (ra !== rb) return ra - rb;
      return a.index - b.index;
    })
    .map((entry) => entry.device);
}

export function groupedEligibleLocalLightGroupMembers(
  members: readonly SmartDevice[],
  roomAliases: Readonly<Record<string, string>> = {},
): EligibleRoomSection[] {
  const order: string[] = [];
  const titles = new Map<string, string>();
  const buckets = new Map<string, SmartDevice[]>();
  for (const device of members) {
    const key = device.roomId.trim() === "" ? "__unassigned__" : device.roomId;
    if (!buckets.has(key)) {
      order.push(key);
      buckets.set(key, []);
      const fallback = device.roomName.trim();
      const alias = device.roomId ? roomAliases[device.roomId]?.trim() : undefined;
      titles.set(key, alias || fallback || t("未分配房间"));
    }
    buckets.get(key)!.push(device);
  }
  return order.map((key) => ({
    id: key,
    title: titles.get(key) ?? "",
    devices: buckets.get(key) ?? [],
  }));
}

export function createLocalLightGroupEditorDraft(
  host: MenuMijiaWindowsApp,
  target: LocalLightGroupEditorTarget,
): LocalLightGroupEditorDraft {
  if (target.kind === "edit") {
    const group = host.localLightGroups.find((item) => item.id === target.groupId);
    if (group) {
      const state = host.localLightGroupState(group);
      return {
        kind: "localLightGroupEditor",
        target,
        name: group.name,
        selectedIds: state.members.map((m) => m.id),
        preservedMissingIds: [...state.missingMemberIds],
        initialIneligibleCount: state.ineligibleMemberIds.length,
        hideMembers: group.hideMembers,
        validationError: null,
        confirmingDelete: false,
      };
    }
  }
  const preselected =
    target.kind === "create" && target.preselectedDeviceId
      ? [target.preselectedDeviceId]
      : [];
  return {
    kind: "localLightGroupEditor",
    target,
    name: "",
    selectedIds: preselected,
    preservedMissingIds: [],
    initialIneligibleCount: 0,
    hideMembers: true,
    validationError: null,
    confirmingDelete: false,
  };
}

export function renderLocalLightGroupDrawer(options: {
  readonly group: LocalLightGroup;
  readonly state: LocalLightGroupState;
  readonly aliases: Readonly<Record<string, string>>;
  readonly escapeHtml: (value: string) => string;
}): string {
  const { group, state, aliases, escapeHtml } = options;
  const id = escapeHtml(group.id);
  const rows: string[] = [];

  if (state.supportsBrightness) {
    const bri = Math.max(0, Math.min(100, Math.round(state.brightnessPercent ?? (state.isOn ? 80 : 0))));
    const briLabel = t("{name}亮度", { name: group.name });
    const disabledAttr = state.isAvailable ? "" : ' disabled aria-disabled="true"';
    rows.push(
      `<div class="cc-slider-group">
        <div class="cc-slider-label"><span>${escapeHtml(t("亮度"))}</span><strong>${bri}%</strong></div>
        ${renderLiquidGlassSlider({
          variant: "drawer",
          min: 0,
          max: 100,
          step: 1,
          value: bri,
          formattedValue: `${bri}%`,
          leadingIconSvg: SF_ICONS.sunMaxFill,
          toneClass: "is-amber",
          showDecileTicks: true,
          inputDataAttrs: `data-group-brightness="${id}"`,
          ariaAttrs: `aria-label="${escapeHtml(briLabel)}" aria-valuemin="0" aria-valuemax="100" aria-valuenow="${bri}" aria-valuetext="${bri}%"`,
          disabledAttr,
        })}
      </div>`,
    );
  }

  if (state.colorTempRange) {
    const { min, max } = state.colorTempRange;
    const fallbackKelvin = min + Math.floor(max / 2) - Math.floor(min / 2);
    const ct = Math.max(min, Math.min(max, Math.round(state.colorTempKelvin ?? fallbackKelvin)));
    const ctLabel = t("{name}色温", { name: group.name });
    const ctDisabled = !state.isAvailable || !state.isOn;
    const disabledAttr = ctDisabled ? ' disabled aria-disabled="true"' : "";
    const ctTooltip = state.isOn
      ? t("调节组内已开启灯光的色温")
      : t("需先开启至少一盏灯才能调节色温");
    rows.push(
      `<div class="cc-slider-group" title="${escapeHtml(ctTooltip)}">
        <div class="cc-slider-label"><span>${escapeHtml(t("色温"))}</span><strong>${ct}K</strong></div>
        ${renderLiquidGlassSlider({
          variant: "drawer",
          min,
          max,
          step: 100,
          allowOffGridMax: true,
          value: ct,
          formattedValue: `${ct}K`,
          leadingIconSvg: SF_ICONS.sunMaxFill,
          toneClass: "is-kelvin",
          isSpectrumTrack: true,
          showDecileTicks: true,
          inputDataAttrs: `data-group-colortemp="${id}"`,
          ariaAttrs: `aria-label="${escapeHtml(ctLabel)}" aria-valuemin="${min}" aria-valuemax="${max}" aria-valuenow="${ct}" aria-valuetext="${ct}K"`,
          disabledAttr,
        })}
      </div>`,
    );
  }

  if (state.members.length > 0) {
    const chips = state.members
      .map((member) => {
        const displayName = aliases[member.id]?.trim() || member.name;
        const memberOn = member.isOnline && devicePresentsAsActive(member, false);
        const icon = member.isOnline ? SF_ICONS.lightbulbFill : SF_ICONS.wifiSlash;
        const ariaLabel = !member.isOnline
          ? t("{name}，离线", { name: displayName })
          : memberOn
            ? t("{name}，已开启", { name: displayName })
            : t("{name}，已关闭", { name: displayName });
        const title = member.isOnline
          ? t("点击单独开关「{name}」", { name: displayName })
          : t("「{name}」当前离线", { name: displayName });
        return `<button
          type="button"
          class="cc-group-member-chip ${memberOn ? "is-active" : ""} ${member.isOnline ? "" : "is-offline"}"
          data-group-member-toggle="${escapeHtml(member.id)}"
          aria-pressed="${memberOn}"
          aria-label="${escapeHtml(ariaLabel)}"
          title="${escapeHtml(title)}"
          ${member.isOnline ? "" : 'disabled aria-disabled="true"'}
        >
          <span class="cc-group-member-icon" aria-hidden="true">${icon}</span>
          <span class="cc-group-member-name">${escapeHtml(displayName)}</span>
        </button>`;
      })
      .join("");
    rows.push(`<div class="cc-group-member-grid" data-group-member-grid="${id}">${chips}</div>`);
  }

  const note = localLightGroupMembershipNote(
    state.missingMemberCount,
    state.ineligibleMemberIds.length,
  );
  if (note) {
    rows.push(`<p class="cc-group-note" role="status">${escapeHtml(note)}</p>`);
  }

  const hideTooltip = t("开启后，列表里只显示这张灯组卡；搜索、场景与全关仍覆盖全部成员");
  rows.push(
    `<div class="cc-group-drawer-footer">
      <label class="cc-group-hide-toggle" title="${escapeHtml(hideTooltip)}">
        <input
          type="checkbox"
          data-group-hide-members="${id}"
          aria-label="${escapeHtml(t("隐藏「{name}」的成员灯", { name: group.name }))}"
          ${group.hideMembers ? "checked" : ""}
        />
        <span>${escapeHtml(t("隐藏成员"))}</span>
      </label>
      <button
        type="button"
        class="cc-inline-pill"
        data-edit-local-group="${id}"
        aria-label="${escapeHtml(t("编辑灯组「{name}」", { name: group.name }))}"
        title="${escapeHtml(t("编辑灯组名称与成员"))}"
      >
        ${escapeHtml(t("编辑"))}
      </button>
    </div>`,
  );

  return `<div class="cc-tile-drawer cc-group-drawer" data-local-group-drawer="${id}">${rows.join("")}</div>`;
}

export function renderLocalLightGroupEditorModal(
  host: MenuMijiaWindowsApp,
  draft: LocalLightGroupEditorDraft,
): string {
  const esc = (v: string) => host.escapeHtml(v);
  const isEditing = draft.target.kind === "edit";
  const effectiveCount = draft.selectedIds.length + draft.preservedMissingIds.length;
  const eligible = eligibleLocalLightGroupMembersForHost(host);
  const sections = groupedEligibleLocalLightGroupMembers(eligible, host.layout.roomAliases);
  const selectedSet = new Set(draft.selectedIds);
  const note = localLightGroupMembershipNote(
    draft.preservedMissingIds.length,
    draft.initialIneligibleCount,
  );
  const errorText = draft.validationError
    ? localLightGroupValidationMessage(draft.validationError)
    : null;

  const listHtml =
    sections.length === 0
      ? `<p class="cc-group-editor-empty">${esc(t("暂无可加入灯组的灯光设备"))}</p>`
      : `<div class="cc-group-editor-list" role="group" aria-label="${esc(t("选择成员灯（{min}–{max} 盏）", { min: LOCAL_LIGHT_GROUP_MIN_MEMBERS, max: LOCAL_LIGHT_GROUP_MAX_MEMBERS }))}">
          ${sections
            .map(
              (section) => `
              <div class="cc-group-editor-section">
                <div class="cc-group-editor-section-title">${esc(section.title)}</div>
                ${section.devices
                  .map((device) => {
                    const checked = selectedSet.has(device.id);
                    const displayName = host.layout.aliases[device.id]?.trim() || device.name;
                    const roomLabel = device.roomId
                      ? roomDisplayName(host.layout, device.roomId, device.roomName)
                      : device.roomName;
                    return `<button
                      type="button"
                      class="cc-group-editor-row ${checked ? "is-selected" : ""}"
                      data-group-editor-member="${esc(device.id)}"
                      aria-pressed="${checked}"
                      title="${esc(roomLabel ? `${roomLabel} · ${displayName}` : displayName)}"
                    >
                      <span class="cc-group-editor-check" aria-hidden="true">${checked ? "✓" : ""}</span>
                      <span class="cc-group-editor-row-name">${esc(displayName)}</span>
                      ${!device.isOnline ? `<span class="cc-group-editor-offline">${esc(t("离线"))}</span>` : ""}
                    </button>`;
                  })
                  .join("")}
              </div>`,
            )
            .join("")}
        </div>`;

  const footerHtml =
    draft.confirmingDelete && draft.target.kind === "edit"
      ? `<div class="cc-prompt-actions cc-group-editor-delete-confirm">
          <span class="cc-group-editor-danger-text">${esc(t("确定删除此灯组？"))}</span>
          <button type="button" class="cc-btn-secondary" data-group-editor-cancel-delete>${esc(t("取消"))}</button>
          <button type="button" class="cc-btn-primary is-danger" data-group-editor-confirm-delete="${esc(draft.target.groupId)}">${esc(t("确认删除"))}</button>
        </div>`
      : `<div class="cc-prompt-actions">
          ${
            isEditing
              ? `<button type="button" class="cc-btn-secondary is-danger cc-group-editor-delete-btn" data-group-editor-ask-delete>${esc(t("删除灯组"))}</button>`
              : ""
          }
          <button type="button" class="cc-btn-secondary" data-prompt-cancel>${esc(t("取消"))}</button>
          <button type="button" class="cc-btn-primary" id="btn-group-editor-save" data-group-editor-save>${esc(t("保存"))}</button>
        </div>`;

  return `
    <div class="cc-prompt-backdrop" data-prompt-cancel></div>
    <div class="cc-prompt cc-group-editor" role="dialog" aria-modal="true" aria-label="${esc(isEditing ? t("编辑灯组") : t("新建灯组"))}" data-local-group-editor>
      <div class="cc-group-editor-header">
        <strong>${esc(isEditing ? t("编辑灯组") : t("新建灯组"))}</strong>
        <span class="cc-group-editor-count">${esc(t("已选 {selected}/{max}", { selected: effectiveCount, max: LOCAL_LIGHT_GROUP_MAX_MEMBERS }))}</span>
      </div>
      <label class="cc-group-editor-label" for="group-editor-name">${esc(t("灯组名称"))}</label>
      <input
        id="group-editor-name"
        class="cc-prompt-input"
        type="text"
        value="${esc(draft.name)}"
        placeholder="${esc(t("例如：客厅射灯"))}"
        aria-label="${esc(t("灯组名称"))}"
      />
      <div class="cc-group-editor-label">${esc(t("选择成员灯（{min}–{max} 盏）", { min: LOCAL_LIGHT_GROUP_MIN_MEMBERS, max: LOCAL_LIGHT_GROUP_MAX_MEMBERS }))}</div>
      ${listHtml}
      ${note ? `<p class="cc-group-note">${esc(note)}</p>` : ""}
      <label class="cc-group-editor-hide-row">
        <span>${esc(t("在列表中隐藏成员灯"))}</span>
        <input id="group-editor-hide-members" type="checkbox" ${draft.hideMembers ? "checked" : ""} />
      </label>
      ${errorText ? `<p class="cc-group-editor-error" role="alert">${esc(errorText)}</p>` : ""}
      ${footerHtml}
    </div>`;
}

export function renderLocalLightGroupsSettingsSection(options: {
  readonly groups: readonly LocalLightGroup[];
  readonly devices: readonly SmartDevice[];
  readonly escapeHtml: (value: string) => string;
}): string {
  const { groups, devices, escapeHtml } = options;
  const marks = switchLightMarkIds();
  const rows =
    groups.length === 0
      ? `<p class="cc-field-hint" style="margin:4px 0 0;">${escapeHtml(
          t("把 2–12 盏灯（含已标为灯的墙壁开关）合并为一张仅保存在本机的虚拟灯组卡。"),
        )}</p>`
      : `<div class="cc-settings-group-list" data-settings-local-groups>
          ${groups
            .map((group) => {
              const state = resolveLocalLightGroupState(group, devices, marks);
              const meta = state.isAvailable
                ? `${state.subtitle} · ${t("{count} 盏成员", { count: group.memberIds.length })}`
                : `${t("全部离线 · 不可用")} · ${t("{count} 盏成员", { count: group.memberIds.length })}`;
              return `<div class="cc-settings-group-row" data-settings-group-id="${escapeHtml(group.id)}">
                <div class="cc-settings-group-info">
                  <span class="cc-settings-group-name">${escapeHtml(group.name)}</span>
                  <span class="cc-settings-group-meta">${escapeHtml(meta)}</span>
                </div>
                <div class="cc-settings-group-actions">
                  <button type="button" class="cc-inline-pill" data-edit-local-group="${escapeHtml(group.id)}">${escapeHtml(t("编辑"))}</button>
                  <button type="button" class="cc-inline-pill is-danger" data-delete-local-group="${escapeHtml(group.id)}">${escapeHtml(t("删除"))}</button>
                </div>
              </div>`;
            })
            .join("")}
        </div>`;

  return `<div class="cc-field" data-settings-anchor="localLightGroups">
    <div class="cc-field-row">
      <label>${escapeHtml(t("本地灯组"))}</label>
      <button type="button" class="cc-inline-pill" id="btn-new-local-group" data-create-local-group>${escapeHtml(t("新建灯组"))}</button>
    </div>
    ${rows}
  </div>`;
}

export function bindLocalLightGroupEvents(host: MenuMijiaWindowsApp): void {
  // Drawer brightness slider
  host.root.querySelectorAll<HTMLInputElement>("[data-group-brightness]").forEach((slider) => {
    const groupId = slider.dataset.groupBrightness;
    if (!groupId) return;
    slider.addEventListener("change", () => {
      void setLocalLightGroupBrightness(host, groupId, Number(slider.value));
    });
  });

  // Drawer color temperature slider
  host.root.querySelectorAll<HTMLInputElement>("[data-group-colortemp]").forEach((slider) => {
    const groupId = slider.dataset.groupColortemp;
    if (!groupId) return;
    slider.addEventListener("change", () => {
      void setLocalLightGroupColorTemp(host, groupId, Number(slider.value));
    });
  });

  // Drawer individual member toggle chip
  host.root.querySelectorAll<HTMLButtonElement>("[data-group-member-toggle]").forEach((btn) => {
    btn.addEventListener("click", (event) => {
      event.stopPropagation();
      const memberId = btn.dataset.groupMemberToggle;
      if (memberId) toggleDeviceForHost(host, memberId);
    });
  });

  // Drawer hide-members toggle
  host.root.querySelectorAll<HTMLInputElement>("[data-group-hide-members]").forEach((checkbox) => {
    checkbox.addEventListener("change", () => {
      const groupId = checkbox.dataset.groupHideMembers;
      if (!groupId) return;
      host.setLocalLightGroupHideMembers(groupId, checkbox.checked);
    });
  });

  // Open editor (create)
  host.root.querySelectorAll<HTMLElement>("[data-create-local-group]").forEach((btn) => {
    btn.addEventListener("click", (event) => {
      event.stopPropagation();
      const preselected = btn.dataset.createLocalGroup?.trim() || undefined;
      host.ctxMenu = null;
      host.openLocalLightGroupEditor({
        kind: "create",
        ...(preselected ? { preselectedDeviceId: preselected } : {}),
      });
    });
  });

  // Open editor (edit)
  host.root.querySelectorAll<HTMLElement>("[data-edit-local-group]").forEach((btn) => {
    btn.addEventListener("click", (event) => {
      event.stopPropagation();
      const groupId = btn.dataset.editLocalGroup;
      if (!groupId) return;
      host.ctxMenu = null;
      host.openLocalLightGroupEditor({ kind: "edit", groupId });
    });
  });

  // Context menu / Settings delete: groups have no undo, so ask in the editor first (as on macOS)
  host.root.querySelectorAll<HTMLElement>("[data-delete-local-group]").forEach((btn) => {
    btn.addEventListener("click", (event) => {
      event.stopPropagation();
      const groupId = btn.dataset.deleteLocalGroup;
      if (!groupId) return;
      host.ctxMenu = null;
      host.openLocalLightGroupEditor({ kind: "edit", groupId }, { confirmingDelete: true });
    });
  });

  // Context menu toggle hideMembers
  host.root.querySelectorAll<HTMLElement>("[data-toggle-group-hide-members]").forEach((btn) => {
    btn.addEventListener("click", (event) => {
      event.stopPropagation();
      const groupId = btn.dataset.toggleGroupHideMembers;
      if (!groupId) return;
      const existing = host.localLightGroups.find((g) => g.id === groupId);
      host.ctxMenu = null;
      if (existing) host.setLocalLightGroupHideMembers(groupId, !existing.hideMembers);
    });
  });

  // Editor modal bindings
  if (host.prompt?.kind !== "localLightGroupEditor") return;
  const draft = host.prompt;

  const nameInput = host.root.querySelector<HTMLInputElement>("#group-editor-name");
  nameInput?.addEventListener("input", () => {
    draft.name = nameInput.value;
    if (draft.validationError?.kind === "emptyName" && nameInput.value.trim().length > 0) {
      draft.validationError = null;
      host.root.querySelector(".cc-group-editor-error")?.remove();
    }
  });
  nameInput?.addEventListener("keydown", (event) => {
    if (event.key === "Enter" && !event.isComposing) {
      event.preventDefault();
      saveDraft(host, draft);
    }
  });

  host.root.querySelectorAll<HTMLButtonElement>("[data-group-editor-member]").forEach((btn) => {
    btn.addEventListener("click", () => {
      const memberId = btn.dataset.groupEditorMember;
      if (!memberId) return;
      const idx = draft.selectedIds.indexOf(memberId);
      if (idx >= 0) {
        draft.selectedIds.splice(idx, 1);
        draft.validationError = null;
      } else {
        const effectiveCount = draft.selectedIds.length + draft.preservedMissingIds.length;
        if (effectiveCount >= LOCAL_LIGHT_GROUP_MAX_MEMBERS) {
          draft.validationError = { kind: "tooManyMembers", max: LOCAL_LIGHT_GROUP_MAX_MEMBERS };
        } else {
          draft.selectedIds.push(memberId);
          draft.validationError = null;
        }
      }
      host.render();
    });
  });

  const hideCheckbox = host.root.querySelector<HTMLInputElement>("#group-editor-hide-members");
  hideCheckbox?.addEventListener("change", () => {
    draft.hideMembers = hideCheckbox.checked;
  });

  host.root.querySelector("[data-group-editor-save]")?.addEventListener("click", () => {
    saveDraft(host, draft);
  });

  host.root.querySelector("[data-group-editor-ask-delete]")?.addEventListener("click", () => {
    draft.confirmingDelete = true;
    host.render();
  });

  host.root.querySelector("[data-group-editor-cancel-delete]")?.addEventListener("click", () => {
    draft.confirmingDelete = false;
    host.render();
  });

  host.root.querySelector<HTMLElement>("[data-group-editor-confirm-delete]")?.addEventListener("click", (event) => {
    const groupId = (event.currentTarget as HTMLElement).dataset.groupEditorConfirmDelete;
    if (!groupId) return;
    host.deleteLocalLightGroup(groupId);
    host.closePrompt();
  });
}

function saveDraft(host: MenuMijiaWindowsApp, draft: LocalLightGroupEditorDraft): void {
  const memberIds = [...draft.selectedIds, ...draft.preservedMissingIds];
  const result =
    draft.target.kind === "create"
      ? host.createLocalLightGroup({
          name: draft.name,
          memberIds,
          hideMembers: draft.hideMembers,
        })
      : host.updateLocalLightGroup({
          id: draft.target.groupId,
          name: draft.name,
          memberIds,
          hideMembers: draft.hideMembers,
        });
  if (result.ok) {
    host.closePrompt();
  } else {
    draft.validationError = result.error;
    host.render();
  }
}
