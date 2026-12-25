/**
 * Control fan-out for Windows Local Light Groups, mirroring macOS
 * `Sources/MijiaCore/HomeStore+LocalLightGroups.swift`.
 *
 * Delegates execution to `host.executeIntents` so every group power, brightness,
 * or color-temperature action shares the app's capability write gate, workstation
 * lock guard, optimistic locks, and single-action Undo banner.
 */

import { ManualControlPolicy } from "../core/assistant.js";
import { t } from "../core/i18n.js";
import {
  type LocalLightGroup,
  type LocalLightGroupState,
} from "../core/localLightGroup.js";
import { type DeviceIntent, type SmartDevice } from "../core/models.js";
import { switchLightMarkIds } from "../core/switchLightMarks.js";
import type { MenuMijiaWindowsApp } from "./app.js";
import { RunningBatch } from "./intentExecution.js";
import { withAliases } from "./panelPrefs.js";

type GroupSliderKind = "brightness" | "colorTemperature";

interface GroupWriteQueue {
  readonly active: Set<RunningBatch>;
  /** Latest unsent value per slider, sent once every active fan-out has settled. */
  readonly waiting: Map<
    GroupSliderKind,
    { readonly send: () => Promise<boolean>; readonly resolve: (sent: boolean | Promise<boolean>) => void }
  >;
}

const groupWriteQueues = new WeakMap<MenuMijiaWindowsApp, Map<string, GroupWriteQueue>>();

function groupWriteQueue(host: MenuMijiaWindowsApp, groupId: string): GroupWriteQueue {
  let queues = groupWriteQueues.get(host);
  if (!queues) {
    queues = new Map();
    groupWriteQueues.set(host, queues);
  }
  let queue = queues.get(groupId);
  if (!queue) {
    queue = { active: new Set(), waiting: new Map() };
    queues.set(groupId, queue);
  }
  return queue;
}

/**
 * A slider targets the members that are lit, so its targets are only right once the previous
 * fan-out has settled: sending early would preempt a wake and leave the remaining lights off.
 */
function sendGroupSlider(
  host: MenuMijiaWindowsApp,
  groupId: string,
  kind: GroupSliderKind,
  send: () => Promise<boolean>,
): Promise<boolean> {
  const { active, waiting } = groupWriteQueue(host, groupId);
  if (active.size === 0) return send();
  waiting.get(kind)?.resolve(false);
  waiting.delete(kind);
  return new Promise<boolean>((resolve) => waiting.set(kind, { send, resolve }));
}

function cancelQueuedSliders({ waiting }: GroupWriteQueue): void {
  for (const { resolve } of waiting.values()) resolve(false);
  waiting.clear();
}

async function executeGroupIntents(
  host: MenuMijiaWindowsApp,
  group: LocalLightGroup,
  intents: readonly DeviceIntent[],
  summary: string,
  recordHabits: boolean,
): Promise<boolean> {
  const queue = groupWriteQueue(host, group.id);
  const { active, waiting } = queue;
  const batch = new RunningBatch({ summary, sourceRevision: host.sourceRevision });
  // Undo or a newer action elsewhere also cancels the slider values queued behind this batch. When a
  // later batch of this group is pending, the queued values came after it and stay.
  batch.onStop(() => {
    if ([...active].at(-1) === batch) cancelQueuedSliders(queue);
  });
  active.add(batch);
  try {
    return await host.executeIntents(intents, summary, group.name, { recordHabits, batch });
  } finally {
    active.delete(batch);
    while (active.size === 0 && waiting.size > 0) {
      const [kind, { send, resolve }] = [...waiting][0]!;
      waiting.delete(kind);
      resolve(send());
    }
  }
}

function prepareGroup(
  host: MenuMijiaWindowsApp,
  groupId: string,
): { readonly group: LocalLightGroup; readonly state: LocalLightGroupState } | null {
  const group = host.localLightGroups.find((item) => item.id === groupId);
  if (!group) return null;
  const state = host.localLightGroupState(group);
  if (!state.isAvailable) {
    host.replyBanner = {
      text: t("「{name}」当前不可用（全部成员离线）", { name: group.name }),
      source: t("控制失败"),
      isError: true,
    };
    host.render();
    return null;
  }
  return { group, state };
}

function isPowerWritableLightOrSwitch(device: SmartDevice): boolean {
  if (device.kind.kind === "light") {
    return device.kind.powerWritable !== false;
  }
  if (device.kind.kind === "plug") {
    return device.kind.powerWritable !== false && !device.kind.switchEntityId.startsWith("button.");
  }
  return false;
}

function filterAllowedGroupIntents(
  host: MenuMijiaWindowsApp,
  intents: readonly DeviceIntent[],
): { readonly allowed: DeviceIntent[]; readonly blockedCount: number } {
  if (intents.length === 0) return { allowed: [], blockedCount: 0 };
  const aliased = withAliases(host.layout, host.devices);
  const marks = switchLightMarkIds();
  const allowed: DeviceIntent[] = [];
  let blockedCount = 0;
  for (const intent of intents) {
    if (ManualControlPolicy.requiresConfirmation(intent, aliased, marks)) {
      blockedCount += 1;
    } else {
      allowed.push(intent);
    }
  }
  return { allowed, blockedCount };
}

function notifyAllMembersRequireConfirmation(
  host: MenuMijiaWindowsApp,
  group: LocalLightGroup,
  blockedCount: number,
): void {
  host.replyBanner = {
    text: t("「{name}」中有 {count} 盏成员需要二次确认，未执行", {
      name: group.name,
      count: blockedCount,
    }),
    source: t("需二次确认"),
    isError: true,
  };
  host.render();
}

function appendSkippedConfirmationNotice(summary: string, blockedCount: number): string {
  if (blockedCount <= 0) return summary;
  return `${summary}${t("（已跳过 {count} 盏需二次确认的成员）", { count: blockedCount })}`;
}

/**
 * Power tap: if any online member is on, turn off ONLY currently lit members;
 * otherwise turn on ALL online members. Produces a single-action Undo banner.
 */
export async function toggleLocalLightGroupPower(
  host: MenuMijiaWindowsApp,
  groupId: string,
  recordsHabits = true,
): Promise<boolean> {
  const prepared = prepareGroup(host, groupId);
  if (!prepared) return false;
  const { group, state } = prepared;
  const turningOn = !state.isOn;
  const targets = (turningOn ? state.onlineMembers : state.onMembers).filter(isPowerWritableLightOrSwitch);
  const rawIntents: DeviceIntent[] = targets.map((member) => ({
    targetId: member.id,
    operation: { kind: "power", isOn: turningOn },
  }));
  const { allowed: intents, blockedCount } = filterAllowedGroupIntents(host, rawIntents);
  if (intents.length === 0) {
    if (blockedCount > 0) notifyAllMembersRequireConfirmation(host, group, blockedCount);
    return false;
  }
  // Cancel here, not on preemption: the lock-screen check runs first, and the previous fan-out may
  // finish during it and never be preempted.
  cancelQueuedSliders(groupWriteQueue(host, group.id));
  host.poppedDeviceId = group.id;
  const baseSummary = turningOn
    ? t("已开启「{name}」（{count} 盏）", { name: group.name, count: intents.length })
    : t("已关闭「{name}」（{count} 盏）", { name: group.name, count: intents.length });
  const summary = appendSkippedConfirmationNotice(baseSummary, blockedCount);
  return executeGroupIntents(host, group, intents, summary, recordsHabits);
}

/**
 * Brightness slider:
 * - When any member is on: writes ONLY to currently lit brightness-supporting light members
 *   (`percent === 0` turns them off if power-writable).
 * - When all members are off and `percent > 0`: wakes all online members (sets brightness on
 *   dimmable lights and turns on power-only lights / light-marked switches).
 */
export function setLocalLightGroupBrightness(
  host: MenuMijiaWindowsApp,
  groupId: string,
  percent: number,
  recordsHabits = true,
): Promise<boolean> {
  return sendGroupSlider(host, groupId, "brightness", () =>
    sendLocalLightGroupBrightness(host, groupId, percent, recordsHabits),
  );
}

async function sendLocalLightGroupBrightness(
  host: MenuMijiaWindowsApp,
  groupId: string,
  percent: number,
  recordsHabits: boolean,
): Promise<boolean> {
  const clamped = Math.max(0, Math.min(100, Math.round(percent)));
  const prepared = prepareGroup(host, groupId);
  if (!prepared) return false;
  const { group, state } = prepared;
  if (!state.supportsBrightness) return false;

  const allOff = state.onMembers.length === 0;
  if (allOff && clamped === 0) return false;

  const rawIntents: DeviceIntent[] = [];
  if (allOff) {
    for (const member of state.onlineMembers) {
      if (member.kind.kind === "light") {
        if (member.kind.brightnessWritable !== false) {
          rawIntents.push({
            targetId: member.id,
            operation: { kind: "brightness", percent: clamped },
          });
        } else if (member.kind.powerWritable !== false) {
          rawIntents.push({
            targetId: member.id,
            operation: { kind: "power", isOn: true },
          });
        }
      } else if (
        member.kind.kind === "plug" &&
        member.kind.powerWritable !== false &&
        !member.kind.switchEntityId.startsWith("button.")
      ) {
        rawIntents.push({
          targetId: member.id,
          operation: { kind: "power", isOn: true },
        });
      }
    }
  } else {
    for (const member of state.onMembers) {
      if (member.kind.kind !== "light" || member.kind.brightnessWritable === false) continue;
      if (clamped === 0) {
        if (member.kind.powerWritable !== false) {
          rawIntents.push({
            targetId: member.id,
            operation: { kind: "power", isOn: false },
          });
        }
      } else {
        rawIntents.push({
          targetId: member.id,
          operation: { kind: "brightness", percent: clamped },
        });
      }
    }
  }

  const { allowed: intents, blockedCount } = filterAllowedGroupIntents(host, rawIntents);
  if (intents.length === 0) {
    if (blockedCount > 0) notifyAllMembersRequireConfirmation(host, group, blockedCount);
    return false;
  }

  const baseSummary =
    clamped === 0
      ? t("已关闭「{name}」（{count} 盏）", { name: group.name, count: intents.length })
      : t("已调整「{name}」亮度至 {percent}%（{count} 盏）", {
          name: group.name,
          percent: clamped,
          count: intents.length,
        });
  const summary = appendSkippedConfirmationNotice(baseSummary, blockedCount);
  return executeGroupIntents(host, group, intents, summary, recordsHabits);
}

/**
 * Color temperature slider:
 * Writes ONLY to currently lit color-temperature-supporting light members,
 * clamped to the online intersection range.
 */
export function setLocalLightGroupColorTemp(
  host: MenuMijiaWindowsApp,
  groupId: string,
  kelvin: number,
  recordsHabits = true,
): Promise<boolean> {
  return sendGroupSlider(host, groupId, "colorTemperature", () =>
    sendLocalLightGroupColorTemp(host, groupId, kelvin, recordsHabits),
  );
}

async function sendLocalLightGroupColorTemp(
  host: MenuMijiaWindowsApp,
  groupId: string,
  kelvin: number,
  recordsHabits: boolean,
): Promise<boolean> {
  const prepared = prepareGroup(host, groupId);
  if (!prepared) return false;
  const { group, state } = prepared;
  if (!state.colorTempRange || state.onMembers.length === 0) return false;

  const clamped = Math.max(
    state.colorTempRange.min,
    Math.min(state.colorTempRange.max, Math.round(kelvin)),
  );
  const rawIntents: DeviceIntent[] = [];
  for (const member of state.onMembers) {
    if (
      member.kind.kind !== "light" ||
      member.kind.colorWritable === false ||
      member.kind.minKelvin >= member.kind.maxKelvin
    ) {
      continue;
    }
    const targetKelvin = Math.max(
      member.kind.minKelvin,
      Math.min(member.kind.maxKelvin, clamped),
    );
    rawIntents.push({
      targetId: member.id,
      operation: { kind: "colorTemperature", kelvin: targetKelvin },
    });
  }

  const { allowed: intents, blockedCount } = filterAllowedGroupIntents(host, rawIntents);
  if (intents.length === 0) {
    if (blockedCount > 0) notifyAllMembersRequireConfirmation(host, group, blockedCount);
    return false;
  }

  const baseSummary = t("已调整「{name}」色温至 {kelvin}K（{count} 盏）", {
    name: group.name,
    kelvin: clamped,
    count: intents.length,
  });
  const summary = appendSkippedConfirmationNotice(baseSummary, blockedCount);
  return executeGroupIntents(host, group, intents, summary, recordsHabits);
}
