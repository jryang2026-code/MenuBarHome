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
  resolveLocalLightGroupState,
  type LocalLightGroup,
  type LocalLightGroupState,
} from "../core/localLightGroup.js";
import { type DeviceIntent, type SmartDevice } from "../core/models.js";
import { switchLightMarkIds } from "../core/switchLightMarks.js";
import type { MenuMijiaWindowsApp } from "./app.js";
import { withAliases } from "./panelPrefs.js";

function prepareGroup(
  host: MenuMijiaWindowsApp,
  groupId: string,
): { readonly group: LocalLightGroup; readonly state: LocalLightGroupState } | null {
  const group = host.localLightGroups.find((item) => item.id === groupId);
  if (!group) return null;
  const state = resolveLocalLightGroupState(group, host.devices, switchLightMarkIds());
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
): DeviceIntent[] {
  if (intents.length === 0) return [];
  const aliased = withAliases(host.layout, host.devices);
  const marks = switchLightMarkIds();
  return intents.filter((intent) => !ManualControlPolicy.requiresConfirmation(intent, aliased, marks));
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
  const intents = filterAllowedGroupIntents(host, rawIntents);
  if (intents.length === 0) return false;
  host.poppedDeviceId = group.id;
  const summary = turningOn
    ? t("已开启「{name}」（{count} 盏）", { name: group.name, count: intents.length })
    : t("已关闭「{name}」（{count} 盏）", { name: group.name, count: intents.length });
  return host.executeIntents(intents, summary, group.name, { recordHabits: recordsHabits });
}

/**
 * Brightness slider:
 * - When any member is on: writes ONLY to currently lit brightness-supporting light members
 *   (`percent === 0` turns them off if power-writable).
 * - When all members are off and `percent > 0`: wakes all online members (sets brightness on
 *   dimmable lights and turns on power-only lights / light-marked switches).
 */
export async function setLocalLightGroupBrightness(
  host: MenuMijiaWindowsApp,
  groupId: string,
  percent: number,
  recordsHabits = true,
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

  const intents = filterAllowedGroupIntents(host, rawIntents);
  if (intents.length === 0) return false;

  const summary =
    clamped === 0
      ? t("已关闭「{name}」（{count} 盏）", { name: group.name, count: intents.length })
      : t("已调整「{name}」亮度至 {percent}%（{count} 盏）", {
          name: group.name,
          percent: clamped,
          count: intents.length,
        });
  return host.executeIntents(intents, summary, group.name, { recordHabits: recordsHabits });
}

/**
 * Color temperature slider:
 * Writes ONLY to currently lit color-temperature-supporting light members,
 * clamped to the online intersection range.
 */
export async function setLocalLightGroupColorTemp(
  host: MenuMijiaWindowsApp,
  groupId: string,
  kelvin: number,
  recordsHabits = true,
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

  const intents = filterAllowedGroupIntents(host, rawIntents);
  if (intents.length === 0) return false;

  const summary = t("已调整「{name}」色温至 {kelvin}K（{count} 盏）", {
    name: group.name,
    kelvin: clamped,
    count: intents.length,
  });
  return host.executeIntents(intents, summary, group.name, { recordHabits: recordsHabits });
}
