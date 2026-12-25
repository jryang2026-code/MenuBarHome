/**
 * Local Light Groups for Windows 11, mirroring macOS `Sources/MijiaCore/LocalLightGroup.swift`.
 *
 * A user-made local virtual light group stored only on this machine under `localStorage`.
 * Keyed by stable canonical device IDs so membership survives Mi Cloud / Home Assistant
 * source switches. Never synced back to Xiaomi Cloud or Home Assistant, and never injected
 * into `host.devices`, `allOffTargets`, quick actions, scenes, or natural-language intent targets.
 */

import { ManualControlPolicy } from "./assistant/actionPolicy.js";
import { isSwitchedLightDevice } from "./assistant/deviceCategory.js";
import { t } from "./i18n.js";
import { isDeviceActiveOn, type SmartDevice } from "./models.js";

export const LOCAL_LIGHT_GROUP_ID_PREFIX = "localgroup:";
export const LOCAL_LIGHT_GROUP_MIN_MEMBERS = 2;
export const LOCAL_LIGHT_GROUP_MAX_MEMBERS = 12;
export const LOCAL_LIGHT_GROUP_CARD_MODEL = "menubarhome.local.lightgroup";
export const LOCAL_LIGHT_GROUPS_STORAGE_KEY = "menumijia.windows.localLightGroups.v1";

export interface LocalLightGroup {
  readonly id: string;
  readonly name: string;
  readonly memberIds: readonly string[];
  /** Per-group toggle (default true): hides resolved members from the grid while this group card is visible. */
  readonly hideMembers: boolean;
}

export type LocalLightGroupValidationError =
  | { readonly kind: "emptyName" }
  | { readonly kind: "tooFewMembers"; readonly min: number }
  | { readonly kind: "tooManyMembers"; readonly max: number }
  | { readonly kind: "ineligibleMember"; readonly deviceId: string }
  | { readonly kind: "unknownMember"; readonly deviceId: string }
  | { readonly kind: "groupNotFound"; readonly id: string };

export type LocalLightGroupResult<T> =
  | { readonly ok: true; readonly value: T }
  | { readonly ok: false; readonly error: LocalLightGroupValidationError };

export interface ColorTempRange {
  readonly min: number;
  readonly max: number;
}

export interface LocalLightGroupState {
  readonly group: LocalLightGroup;
  /** Present, eligible member devices in `group.memberIds` order. */
  readonly members: readonly SmartDevice[];
  /** Member IDs absent from the current snapshot (ignored for aggregation, never auto-deleted). */
  readonly missingMemberIds: readonly string[];
  /** Present members whose device is no longer eligible (e.g. switch light mark was revoked). */
  readonly ineligibleMemberIds: readonly string[];
  readonly onlineMembers: readonly SmartDevice[];
  readonly onMembers: readonly SmartDevice[];
  readonly onCount: number;
  readonly onlineCount: number;
  readonly totalPresentCount: number;
  readonly missingMemberCount: number;
  /** Unavailable when all present members are offline (or all members are missing). */
  readonly isAvailable: boolean;
  /** On if any online member is on. */
  readonly isOn: boolean;
  /** True if at least one online member supports brightness control. */
  readonly supportsBrightness: boolean;
  /** Average brightness of currently-on brightness-supporting members (or fallback across online dimmable members). */
  readonly brightnessPercent: number | null;
  /** Intersection of Kelvin ranges across all online CT-supporting members; null if none or intersection is empty. */
  readonly colorTempRange: ColorTempRange | null;
  /** Average Kelvin of currently-on CT-supporting members clamped to `colorTempRange`. */
  readonly colorTempKelvin: number | null;
  readonly supportsColorTemp: boolean;
  /** Non-nil when every present member belongs to the same non-empty room. */
  readonly sharedRoomId: string | null;
  readonly sharedRoomName: string | null;
  /** Standard card subtitle: `x/y 开启` when available, unavailable text when all members are offline. */
  readonly subtitle: string;
}

export function makeLocalLightGroupId(): string {
  const randomUuid =
    typeof globalThis.crypto !== "undefined" && typeof globalThis.crypto.randomUUID === "function"
      ? globalThis.crypto.randomUUID().toLowerCase()
      : `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
  return `${LOCAL_LIGHT_GROUP_ID_PREFIX}${randomUuid}`;
}

export function isLocalLightGroupId(id: string | null | undefined): boolean {
  return typeof id === "string" && id.startsWith(LOCAL_LIGHT_GROUP_ID_PREFIX) && id.length > LOCAL_LIGHT_GROUP_ID_PREFIX.length;
}

export function isLocalLightGroupDevice(device: Pick<SmartDevice, "id"> | null | undefined): boolean {
  return Boolean(device && isLocalLightGroupId(device.id));
}

export function normalizeLocalLightGroupId(raw: string): string {
  const trimmed = raw.trim();
  if (isLocalLightGroupId(trimmed)) return trimmed;
  return makeLocalLightGroupId();
}

export function deduplicateLocalLightGroupMemberIds(raw: readonly string[]): string[] {
  const seen = new Set<string>();
  const out: string[] = [];
  for (const item of raw) {
    if (typeof item !== "string") continue;
    const trimmed = item.trim();
    if (!trimmed || seen.has(trimmed)) continue;
    seen.add(trimmed);
    out.push(trimmed);
  }
  return out;
}

export function normalizeLocalLightGroup(input: {
  readonly id?: string;
  readonly name: string;
  readonly memberIds: readonly string[];
  readonly hideMembers?: boolean;
}): LocalLightGroup {
  return {
    id: input.id ? normalizeLocalLightGroupId(input.id) : makeLocalLightGroupId(),
    name: input.name.trim(),
    memberIds: deduplicateLocalLightGroupMemberIds(input.memberIds),
    hideMembers: input.hideMembers ?? true,
  };
}

/**
 * Eligible members are `.light` devices and wall switches marked as lights (`SwitchLightMarks`)
 * or wall switches whose name already identifies them as a light (`isSwitchedLightDevice`).
 * Fans, unmarked plugs/switches, covers, locks, sensors, and other local groups are rejected.
 */
export function isEligibleLocalLightGroupMember(
  device: SmartDevice,
  markedLightIds: ReadonlySet<string>,
): boolean {
  if (isLocalLightGroupId(device.id)) return false;
  if (device.kind.kind === "light") {
    return (
      device.kind.powerWritable !== false ||
      device.kind.brightnessWritable !== false ||
      device.kind.colorWritable !== false
    );
  }
  if (device.kind.kind === "plug") {
    if (device.kind.powerWritable === false || device.kind.switchEntityId.startsWith("button.")) {
      return false;
    }
    if (markedLightIds.has(device.id) && ManualControlPolicy.wallSwitchMayControlLight(device)) {
      return true;
    }
    const lowerModel = device.model.toLowerCase();
    return lowerModel.includes(".switch.") && !lowerModel.includes(".plug.") && isSwitchedLightDevice(device);
  }
  return false;
}

function boundedAverage(values: readonly number[], min: number, max: number): number {
  if (values.length === 0) return min;
  let total = 0;
  for (const value of values) {
    if (!Number.isFinite(value)) continue;
    total += Math.min(Math.max(value, min), max);
  }
  const avg = Math.round(total / values.length);
  if (!Number.isFinite(avg)) return min;
  return Math.min(Math.max(avg, min), max);
}

export function resolveLocalLightGroupState(
  group: LocalLightGroup,
  devices: readonly SmartDevice[],
  markedLightIds: ReadonlySet<string>,
): LocalLightGroupState {
  const byId = new Map<string, SmartDevice>();
  for (let i = devices.length - 1; i >= 0; i -= 1) {
    const dev = devices[i];
    if (dev) byId.set(dev.id, dev);
  }

  const members: SmartDevice[] = [];
  const missingMemberIds: string[] = [];
  const ineligibleMemberIds: string[] = [];

  for (const memberId of group.memberIds) {
    const dev = byId.get(memberId);
    if (!dev) {
      missingMemberIds.push(memberId);
      continue;
    }
    if (!isEligibleLocalLightGroupMember(dev, markedLightIds)) {
      ineligibleMemberIds.push(memberId);
      continue;
    }
    members.push(dev);
  }

  const onlineMembers = members.filter((dev) => dev.isOnline);
  const onMembers = onlineMembers.filter((dev) => isDeviceActiveOn(dev));

  type LightKind = Extract<SmartDevice["kind"], { readonly kind: "light" }>;
  const dimmableOnline: LightKind[] = [];
  const dimmableOn: LightKind[] = [];
  const ctOnline: LightKind[] = [];
  const ctOn: LightKind[] = [];

  for (const member of onlineMembers) {
    if (member.kind.kind !== "light") continue;
    const spec = member.kind;
    if (spec.brightnessWritable !== false) {
      dimmableOnline.push(spec);
      if (spec.isOn) dimmableOn.push(spec);
    }
    if (spec.colorWritable !== false && spec.minKelvin < spec.maxKelvin) {
      ctOnline.push(spec);
      if (spec.isOn) ctOn.push(spec);
    }
  }

  const supportsBrightness = dimmableOnline.length > 0;
  let brightnessPercent: number | null = null;
  if (supportsBrightness) {
    const onValues = dimmableOn
      .map((spec) => spec.brightnessPercent)
      .filter((v): v is number => v !== null && Number.isFinite(v));
    if (onValues.length > 0) {
      brightnessPercent = boundedAverage(onValues, 0, 100);
    } else if (dimmableOn.length > 0) {
      brightnessPercent = 80;
    } else {
      const onlineValues = dimmableOnline
        .map((spec) => spec.brightnessPercent)
        .filter((v): v is number => v !== null && Number.isFinite(v));
      brightnessPercent = onlineValues.length > 0 ? boundedAverage(onlineValues, 0, 100) : 0;
    }
  }

  let colorTempRange: ColorTempRange | null = null;
  if (ctOnline.length > 0) {
    let lower = -Infinity;
    let upper = Infinity;
    for (const spec of ctOnline) {
      if (spec.minKelvin > lower) lower = spec.minKelvin;
      if (spec.maxKelvin < upper) upper = spec.maxKelvin;
    }
    if (Number.isFinite(lower) && Number.isFinite(upper) && lower < upper) {
      colorTempRange = { min: lower, max: upper };
    }
  }

  let colorTempKelvin: number | null = null;
  if (colorTempRange !== null) {
    const onValues = ctOn
      .map((spec) => spec.colorTempKelvin)
      .filter((v): v is number => v !== null && Number.isFinite(v));
    if (onValues.length > 0) {
      colorTempKelvin = boundedAverage(onValues, colorTempRange.min, colorTempRange.max);
    } else {
      const onlineValues = ctOnline
        .map((spec) => spec.colorTempKelvin)
        .filter((v): v is number => v !== null && Number.isFinite(v));
      if (onlineValues.length > 0) {
        colorTempKelvin = boundedAverage(onlineValues, colorTempRange.min, colorTempRange.max);
      } else {
        colorTempKelvin =
          colorTempRange.min +
          Math.floor(colorTempRange.max / 2) -
          Math.floor(colorTempRange.min / 2);
      }
    }
  }

  const roomIds = new Set(members.map((m) => m.roomId).filter((rid) => rid.trim() !== ""));
  const sharedRoomId =
    roomIds.size === 1 && members.length > 0 && members.every((m) => m.roomId.trim() !== "")
      ? [...roomIds][0]!
      : null;
  const sharedRoomName =
    sharedRoomId !== null
      ? members.find((m) => m.roomId === sharedRoomId)?.roomName ?? null
      : null;

  const isAvailable = onlineMembers.length > 0;
  const isOn = onMembers.length > 0;
  const onCount = onMembers.length;
  const totalPresentCount = members.length;
  const subtitle = isAvailable
    ? t("{on}/{total} 开启", { on: onCount, total: totalPresentCount })
    : t("全部离线 · 不可用");

  return {
    group,
    members,
    missingMemberIds,
    ineligibleMemberIds,
    onlineMembers,
    onMembers,
    onCount,
    onlineCount: onlineMembers.length,
    totalPresentCount,
    missingMemberCount: missingMemberIds.length,
    isAvailable,
    isOn,
    supportsBrightness,
    brightnessPercent,
    colorTempRange,
    colorTempKelvin,
    supportsColorTemp: colorTempRange !== null,
    sharedRoomId,
    sharedRoomName,
    subtitle,
  };
}

/**
 * Display-only `SmartDevice` card projection for panel grid layout, sizing, and rendering.
 * Never stored in `host.devices` or fed into `allOffTargets` / quick actions / intent parsing.
 */
export function makeLocalLightGroupCardDevice(state: LocalLightGroupState): SmartDevice {
  return {
    id: state.group.id,
    name: state.group.name,
    roomId: state.sharedRoomId ?? "",
    roomName: state.sharedRoomName ?? "",
    model: LOCAL_LIGHT_GROUP_CARD_MODEL,
    isOnline: state.isAvailable,
    kind: {
      kind: "light",
      entityId: state.group.id,
      isOn: state.isOn,
      brightnessPercent: state.brightnessPercent,
      colorTempKelvin: state.colorTempKelvin,
      minKelvin: state.colorTempRange?.min ?? 2700,
      maxKelvin: state.colorTempRange?.max ?? 6500,
      currentEffect: null,
      availableEffects: [],
      powerWritable: state.isAvailable,
      brightnessWritable: state.supportsBrightness,
      colorWritable: state.supportsColorTemp,
    },
  };
}

export function validateLocalLightGroupInput(params: {
  readonly name: string;
  readonly memberIds: readonly string[];
  readonly devices: readonly SmartDevice[];
  readonly markedLightIds: ReadonlySet<string>;
  readonly preservedMissingIds?: ReadonlySet<string>;
}): LocalLightGroupResult<string[]> {
  if (params.name.trim() === "") {
    return { ok: false, error: { kind: "emptyName" } };
  }
  const deduped = deduplicateLocalLightGroupMemberIds(params.memberIds);
  if (deduped.length < LOCAL_LIGHT_GROUP_MIN_MEMBERS) {
    return { ok: false, error: { kind: "tooFewMembers", min: LOCAL_LIGHT_GROUP_MIN_MEMBERS } };
  }
  if (deduped.length > LOCAL_LIGHT_GROUP_MAX_MEMBERS) {
    return { ok: false, error: { kind: "tooManyMembers", max: LOCAL_LIGHT_GROUP_MAX_MEMBERS } };
  }
  const byId = new Map<string, SmartDevice>();
  for (const dev of params.devices) {
    if (!byId.has(dev.id)) byId.set(dev.id, dev);
  }
  for (const memberId of deduped) {
    if (isLocalLightGroupId(memberId)) {
      return { ok: false, error: { kind: "ineligibleMember", deviceId: memberId } };
    }
    const dev = byId.get(memberId);
    if (dev) {
      if (!isEligibleLocalLightGroupMember(dev, params.markedLightIds)) {
        return { ok: false, error: { kind: "ineligibleMember", deviceId: memberId } };
      }
    } else if (!params.preservedMissingIds?.has(memberId)) {
      return { ok: false, error: { kind: "unknownMember", deviceId: memberId } };
    }
  }
  return { ok: true, value: deduped };
}

export function localLightGroupValidationMessage(error: LocalLightGroupValidationError): string {
  switch (error.kind) {
    case "emptyName":
      return t("请输入灯组名称");
    case "tooFewMembers":
      return t("请至少选择 {min} 盏灯", { min: error.min });
    case "tooManyMembers":
      return t("最多选择 {max} 盏灯", { max: error.max });
    case "ineligibleMember":
      return t("包含不支持加入灯组的设备");
    case "unknownMember":
      return t("所选设备已不存在，请重新选择");
    case "groupNotFound":
      return t("该灯组已被删除");
  }
}

export function localLightGroupMembershipNote(missingCount: number, ineligibleCount: number): string | null {
  const parts: string[] = [];
  if (missingCount === 1) {
    parts.push(t("1 盏成员暂未同步"));
  } else if (missingCount > 1) {
    parts.push(t("{count} 盏成员暂未同步", { count: missingCount }));
  }
  if (ineligibleCount === 1) {
    parts.push(t("1 个成员当前不可控（可能已撤销标灯）"));
  } else if (ineligibleCount > 1) {
    parts.push(t("{count} 个成员当前不可控（可能已撤销标灯）", { count: ineligibleCount }));
  }
  return parts.length > 0 ? parts.join(t("；")) : null;
}

// MARK: - Visibility & Folding Helpers

export interface LocalLightGroupVisibilityContext {
  readonly hideOfflineDevices: boolean;
  readonly isDemoMode: boolean;
  readonly homeCount: number;
  readonly hasReceivedSnapshot: boolean;
}

export function passesLocalLightGroupVisibility(
  state: LocalLightGroupState,
  ctx: LocalLightGroupVisibilityContext,
): boolean {
  if (ctx.hideOfflineDevices && !state.isAvailable) return false;
  if (state.totalPresentCount === 0) {
    return !ctx.isDemoMode && ctx.homeCount <= 1 && ctx.hasReceivedSnapshot;
  }
  return true;
}

export function filterVisibleLocalLightGroupStates(params: {
  readonly groups: readonly LocalLightGroup[];
  readonly devices: readonly SmartDevice[];
  readonly markedLightIds: ReadonlySet<string>;
  readonly listCut:
    | { readonly kind: "all" }
    | { readonly kind: "room"; readonly roomId: string; readonly roomName: string }
    | { readonly kind: "deviceKind"; readonly tag: string }
    | { readonly kind: "active" };
  readonly visibility: LocalLightGroupVisibilityContext;
}): LocalLightGroupState[] {
  if (params.groups.length === 0) return [];
  const out: LocalLightGroupState[] = [];
  for (const group of params.groups) {
    const state = resolveLocalLightGroupState(group, params.devices, params.markedLightIds);
    if (!passesLocalLightGroupVisibility(state, params.visibility)) continue;
    switch (params.listCut.kind) {
      case "all":
        out.push(state);
        break;
      case "deviceKind":
        if (params.listCut.tag === "light") out.push(state);
        break;
      case "room":
        if (state.sharedRoomId === params.listCut.roomId) out.push(state);
        break;
      case "active":
        if (state.isAvailable && state.isOn) out.push(state);
        break;
    }
  }
  return out;
}

/**
 * Merges visible local light group cards ahead of real devices, folding member devices behind
 * any visible local light group whose `hideMembers` is true.
 */
export function mergeAndFoldLocalLightGroups(
  visibleGroupStates: readonly LocalLightGroupState[],
  devices: readonly SmartDevice[],
  options?: { readonly foldMembers?: boolean; readonly roomAliases?: Readonly<Record<string, string>> },
): SmartDevice[] {
  if (visibleGroupStates.length === 0) return [...devices];
  const foldMembers = options?.foldMembers ?? true;
  const roomAliases = options?.roomAliases;
  const hiddenMemberIds = new Set<string>();
  const groupCards: SmartDevice[] = [];
  for (const state of visibleGroupStates) {
    let card = makeLocalLightGroupCardDevice(state);
    if (roomAliases && card.roomId) {
      const alias = roomAliases[card.roomId]?.trim();
      if (alias && alias !== card.roomName) {
        card = { ...card, roomName: alias };
      }
    }
    groupCards.push(card);
    if (foldMembers && state.group.hideMembers) {
      for (const member of state.members) {
        hiddenMemberIds.add(member.id);
      }
    }
  }
  const keptDevices =
    hiddenMemberIds.size > 0
      ? devices.filter((dev) => !hiddenMemberIds.has(dev.id))
      : devices;
  const seen = new Set<string>();
  const merged: SmartDevice[] = [];
  for (const item of [...groupCards, ...keptDevices]) {
    if (seen.has(item.id)) continue;
    seen.add(item.id);
    merged.push(item);
  }
  return merged;
}

// MARK: - Persistence (`localStorage`)

let storageOverride: Storage | null | undefined;

function groupStorage(): Storage | null {
  if (storageOverride !== undefined) return storageOverride;
  try {
    return typeof localStorage !== "undefined" && localStorage !== null ? localStorage : null;
  } catch {
    return null;
  }
}

/** Tests inject an isolated store; `undefined` restores the auto-detected WebView storage. */
export function setLocalLightGroupStorage(next: Storage | null | undefined): void {
  storageOverride = next;
}

export function loadLocalLightGroups(): LocalLightGroup[] {
  const store = groupStorage();
  if (!store) return [];
  try {
    const raw = store.getItem(LOCAL_LIGHT_GROUPS_STORAGE_KEY);
    if (!raw) return [];
    const parsed: unknown = JSON.parse(raw);
    if (!Array.isArray(parsed)) return [];
    const seenIds = new Set<string>();
    const result: LocalLightGroup[] = [];
    for (const item of parsed) {
      if (!item || typeof item !== "object") continue;
      const rec = item as Record<string, unknown>;
      const rawId = typeof rec.id === "string" ? rec.id.trim() : "";
      const rawName = typeof rec.name === "string" ? rec.name.trim() : "";
      const rawMembers = Array.isArray(rec.memberIds)
        ? rec.memberIds.filter((entry): entry is string => typeof entry === "string")
        : null;
      if (!rawName || !isLocalLightGroupId(rawId) || !rawMembers || seenIds.has(rawId)) continue;
      const hideMembers = typeof rec.hideMembers === "boolean" ? rec.hideMembers : true;
      seenIds.add(rawId);
      result.push({
        id: rawId,
        name: rawName,
        memberIds: deduplicateLocalLightGroupMemberIds(rawMembers),
        hideMembers,
      });
    }
    return result;
  } catch {
    return [];
  }
}

export function saveLocalLightGroups(groups: readonly LocalLightGroup[]): void {
  const store = groupStorage();
  if (!store) return;
  try {
    if (groups.length === 0) {
      store.removeItem(LOCAL_LIGHT_GROUPS_STORAGE_KEY);
      return;
    }
    store.setItem(LOCAL_LIGHT_GROUPS_STORAGE_KEY, JSON.stringify(groups));
  } catch {
    // Ignore storage quota errors gracefully.
  }
}

/**
 * Rewrites orphaned member device IDs to their adopted canonical IDs after a dual-source merge.
 * `adoptions` maps canonical ID to orphaned ID, as `DeviceMergeResult.preferenceAdoptions` reports it.
 * Returns updated groups and `changed: true` only when at least one member ID was remapped.
 */
export function adoptLocalLightGroupMemberIds(
  groups: readonly LocalLightGroup[],
  adoptions: Readonly<Record<string, string>>,
): { readonly groups: LocalLightGroup[]; readonly changed: boolean } {
  if (groups.length === 0 || Object.keys(adoptions).length === 0) {
    return { groups: [...groups], changed: false };
  }
  const canonicalByOrphan = new Map<string, string>();
  for (const [canonicalId, orphanedId] of Object.entries(adoptions)) {
    if (!Object.hasOwn(adoptions, orphanedId)) canonicalByOrphan.set(orphanedId, canonicalId);
  }
  let changed = false;
  const next = groups.map((group) => {
    const mapped = deduplicateLocalLightGroupMemberIds(
      group.memberIds.map((id) => canonicalByOrphan.get(id) ?? id),
    );
    const same =
      mapped.length === group.memberIds.length &&
      mapped.every((id, idx) => id === group.memberIds[idx]);
    if (same) return group;
    changed = true;
    return { ...group, memberIds: mapped };
  });
  return { groups: next, changed };
}
