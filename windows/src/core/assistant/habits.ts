import type {
  AssistantSuggestion,
  DeviceIntent,
  HomeScene,
  IntentOperation,
  SmartDevice,
} from "../models.js";
import { deviceAcceptsControlWrites, deviceCanTogglePower, isDeviceActiveOn } from "../models.js";
import { IntentReply } from "./intent.js";

/** One frequency + recency counter for a device or scene action. */
export interface HabitEntry {
  targetId: string;
  operationKey: string;
  count: number;
  lastRecordedAtMs?: number;
}

export interface HabitEntryChange {
  readonly targetId: string;
  readonly operationKey: string;
  /** `null` means the entry was inserted by the call and should be removed on undo. */
  readonly previousCount: number | null;
  readonly previousLastRecordedAtMs: number | null;
}

/** What one `record` call changed, so undoing the action can take the entry back (#34). */
export interface HabitRecordingReceipt {
  readonly entries: readonly HabitEntryChange[];
}

export const MAX_HABIT_ENTRIES = 60;

export function compareHabitEntries(a: HabitEntry, b: HabitEntry): number {
  if (a.count !== b.count) return b.count - a.count;
  const ta = a.lastRecordedAtMs ?? Number.NEGATIVE_INFINITY;
  const tb = b.lastRecordedAtMs ?? Number.NEGATIVE_INFINITY;
  if (ta !== tb) return tb - ta;
  if (a.targetId !== b.targetId) return a.targetId < b.targetId ? -1 : 1;
  return a.operationKey < b.operationKey ? -1 : a.operationKey > b.operationKey ? 1 : 0;
}

/**
 * Tolerantly normalizes persisted entries (including legacy entries carrying `bucket` / `dayType`)
 * by merging duplicates on `(targetId, operationKey)` and sorting by pure frequency then recency.
 */
export function normalizeHabitEntries(raw: unknown): HabitEntry[] {
  if (!Array.isArray(raw)) return [];
  const merged = new Map<string, HabitEntry>();
  for (const item of raw) {
    if (!item || typeof item !== "object") continue;
    const obj = item as Record<string, unknown>;
    const targetId = typeof obj.targetId === "string" ? obj.targetId : "";
    const operationKey = typeof obj.operationKey === "string" ? obj.operationKey : "";
    const count = typeof obj.count === "number" && Number.isFinite(obj.count) ? Math.floor(obj.count) : 0;
    if (!targetId || !operationKey || count <= 0) continue;
    const rawTs = typeof obj.lastRecordedAtMs === "number" && Number.isFinite(obj.lastRecordedAtMs)
      ? obj.lastRecordedAtMs
      : undefined;
    const key = `${targetId}\0${operationKey}`;
    const existing = merged.get(key);
    if (existing) {
      existing.count += count;
      if (rawTs !== undefined) {
        existing.lastRecordedAtMs = existing.lastRecordedAtMs === undefined
          ? rawTs
          : Math.max(existing.lastRecordedAtMs, rawTs);
      }
    } else {
      merged.set(key, rawTs !== undefined
        ? { targetId, operationKey, count, lastRecordedAtMs: rawTs }
        : { targetId, operationKey, count });
    }
  }
  const out = [...merged.values()].sort(compareHabitEntries);
  if (out.length > MAX_HABIT_ENTRIES) out.length = MAX_HABIT_ENTRIES;
  return out;
}

export function partitionHabitReceipt(
  receipt: HabitRecordingReceipt,
  failedDeviceIds: ReadonlySet<string>,
): { succeeded: HabitRecordingReceipt | null; remaining: HabitRecordingReceipt | null } {
  if (failedDeviceIds.size === 0) {
    return { succeeded: receipt, remaining: null };
  }
  const succeededEntries = receipt.entries.filter((entry) => !failedDeviceIds.has(entry.targetId));
  const remainingEntries = receipt.entries.filter((entry) => failedDeviceIds.has(entry.targetId));
  return {
    succeeded: succeededEntries.length === 0 ? null : { entries: succeededEntries },
    remaining: remainingEntries.length === 0 ? null : { entries: remainingEntries },
  };
}

/** Encodes an operation into the stable key; `null` for relative steps (never recorded). */
export function encodeHabitOperation(op: IntentOperation): string | null {
  switch (op.kind) {
    case "power": return op.isOn ? "power:on" : "power:off";
    case "lightEffect": return `effect:${op.effect}`;
    case "brightness": return `brightness:${op.percent}`;
    case "colorTemperature": return `ct:${op.kelvin}`;
    case "hvacMode": return `hvac:${op.mode}`;
    case "targetTemperature": return `temp:${Math.round(op.celsius)}`;
    case "activateScene": return "scene:activate";
    case "fanSpeed": return `fan:${op.speed}`;
    case "fanPercentage": return `fanpct:${op.percent}`;
    case "coverPosition": return `coverpos:${op.percent}`;
    case "oscillation": return op.enabled ? "swing:on" : "swing:off";
    case "brightnessStep":
    case "temperatureStep": return null;
  }
}

export function decodeHabitOperation(key: string): IntentOperation | null {
  const sep = key.indexOf(":");
  if (sep < 0) return null;
  const head = key.slice(0, sep);
  const value = key.slice(sep + 1);
  switch (head) {
    case "power": return value === "on" ? { kind: "power", isOn: true } : value === "off" ? { kind: "power", isOn: false } : null;
    case "effect": return value ? { kind: "lightEffect", effect: value } : null;
    case "brightness": return Number.isFinite(Number(value)) ? { kind: "brightness", percent: Number(value) } : null;
    case "ct": return Number.isFinite(Number(value)) ? { kind: "colorTemperature", kelvin: Number(value) } : null;
    case "hvac": return value ? { kind: "hvacMode", mode: value } : null;
    case "temp": return Number.isFinite(Number(value)) ? { kind: "targetTemperature", celsius: Number(value) } : null;
    case "scene": return value === "activate" ? { kind: "activateScene" } : null;
    case "fan": return value ? { kind: "fanSpeed", speed: value } : null;
    case "fanpct": return Number.isFinite(Number(value)) ? { kind: "fanPercentage", percent: Number(value) } : null;
    case "coverpos": return Number.isFinite(Number(value)) ? { kind: "coverPosition", percent: Number(value) } : null;
    case "swing": return value === "on" ? { kind: "oscillation", enabled: true } : value === "off" ? { kind: "oscillation", enabled: false } : null;
    default: return null;
  }
}

/** Whether the intent's target is online and not already in the wanted state; mirrors macOS `isActionable`. */
export function habitActionable(
  intent: DeviceIntent,
  devices: readonly SmartDevice[],
  scenes: readonly HomeScene[],
): boolean {
  const op = intent.operation;
  if (op.kind === "activateScene") return scenes.some((s) => s.id === intent.targetId);
  const dev = devices.find((d) => d.id === intent.targetId && d.isOnline);
  if (!dev || !deviceAcceptsControlWrites(dev)) return false;
  const k = dev.kind;
  switch (op.kind) {
    case "power":
      return deviceCanTogglePower(dev) && isDeviceActiveOn(dev) !== op.isOn;
    case "lightEffect":
      return k.kind === "light" && (!k.isOn || (k.currentEffect ?? "").toLowerCase() !== op.effect.toLowerCase());
    case "brightness":
      return k.kind === "light" && k.brightnessWritable !== false && (!k.isOn || Math.abs((k.brightnessPercent ?? 0) - op.percent) >= 10);
    case "colorTemperature":
      return k.kind === "light" && k.colorWritable !== false && k.colorTempKelvin !== op.kelvin;
    case "hvacMode":
      return k.kind === "climate" && k.availableModes.length > 0 && (!k.isOn || k.hvacMode !== op.mode);
    case "targetTemperature":
      return k.kind === "climate" && k.temperatureWritable !== false && (!k.isOn || Math.abs(k.targetTemperature - op.celsius) >= 0.5);
    case "fanPercentage":
      return k.kind === "fan" && k.speedWritable !== false && k.percentage !== null && (!k.isOn || k.percentage !== op.percent);
    case "coverPosition":
      return k.kind === "cover"
        && (k.positionWritable || (op.percent === 100 && k.openDescription !== null) || (op.percent === 0 && k.closeDescription !== null))
        && k.positionPercent !== op.percent;
    case "fanSpeed":
      if (k.kind === "fan") return k.availablePresetModes.length > 0 && (!k.isOn || k.presetMode !== op.speed);
      if (k.kind === "climate") return k.availableFanModes.length > 0 && k.fanMode !== op.speed;
      if (k.kind === "humidifier") return k.modeWritable && k.availableModes.length > 0 && (!k.isOn || k.currentMode !== op.speed);
      return false;
    case "oscillation":
      return k.kind === "fan" && k.swingWritable !== false && k.isOscillating !== null && (!k.isOn || k.isOscillating !== op.enabled);
    default:
      return false;
  }
}

export function habitSuggestionTitle(
  intent: DeviceIntent,
  devices: readonly SmartDevice[],
  scenes: readonly HomeScene[],
): string | null {
  if (intent.operation.kind === "activateScene") {
    const scene = scenes.find((s) => s.id === intent.targetId);
    return scene ? scene.name : null;
  }
  if (!devices.some((d) => d.id === intent.targetId)) return null;
  return IntentReply.describe([intent], devices, scenes).replace(/^已/, "");
}

/**
 * Pure frequency + recency action memory ("最近常用"), mirroring macOS `UserHabitMemory`.
 * No decay model, time buckets, weekday/weekend context, sequences, or padding.
 * Pinned by `Tests/Fixtures/habit_golden.json` on both platforms.
 */
export class UserHabitMemory {
  entries: HabitEntry[] = [];

  constructor(entries: readonly HabitEntry[] = []) {
    this.entries = normalizeHabitEntries(entries);
  }

  record(
    intents: readonly DeviceIntent[],
    now: Date = new Date(),
  ): HabitRecordingReceipt | null {
    if (intents.length === 0) return null;
    const nowMs = now.getTime();
    const encoded = intents
      .map((intent) => ({ targetId: intent.targetId, operationKey: encodeHabitOperation(intent.operation) }))
      .filter((item): item is { targetId: string; operationKey: string } => item.operationKey !== null);
    if (encoded.length === 0) return null;

    const changes: HabitEntryChange[] = [];
    for (const intent of encoded) {
      const idx = this.entries.findIndex(
        (e) => e.targetId === intent.targetId && e.operationKey === intent.operationKey,
      );
      if (idx >= 0) {
        changes.push({
          targetId: intent.targetId,
          operationKey: intent.operationKey,
          previousCount: this.entries[idx]!.count,
          previousLastRecordedAtMs: this.entries[idx]!.lastRecordedAtMs ?? null,
        });
        this.entries[idx]!.count += 1;
        this.entries[idx]!.lastRecordedAtMs = nowMs;
      } else {
        changes.push({
          targetId: intent.targetId,
          operationKey: intent.operationKey,
          previousCount: null,
          previousLastRecordedAtMs: null,
        });
        this.entries.push({
          targetId: intent.targetId,
          operationKey: intent.operationKey,
          count: 1,
          lastRecordedAtMs: nowMs,
        });
      }
    }

    this.entries.sort(compareHabitEntries);
    if (this.entries.length > MAX_HABIT_ENTRIES) this.entries.length = MAX_HABIT_ENTRIES;
    return changes.length === 0 ? null : { entries: changes };
  }

  /** Undoes the exact changes from one `record` call, leaving earlier entries untouched (#34). */
  unrecord(receipt: HabitRecordingReceipt): void {
    for (const change of [...receipt.entries].reverse()) {
      const idx = this.entries.findIndex(
        (e) => e.targetId === change.targetId && e.operationKey === change.operationKey,
      );
      if (idx < 0) continue;
      if (change.previousCount !== null) {
        this.entries[idx]!.count = change.previousCount;
        this.entries[idx]!.lastRecordedAtMs = change.previousLastRecordedAtMs ?? undefined;
      } else {
        this.entries.splice(idx, 1);
      }
    }
    this.entries.sort(compareHabitEntries);
  }

  /**
   * Devices ordered by total recorded frequency descending, breaking ties by most recent
   * timestamp descending, then device id ascending.
   */
  usageOrder(): string[] {
    const totals = new Map<string, { count: number; latestMs: number }>();
    for (const entry of this.entries) {
      const current = totals.get(entry.targetId);
      const ts = entry.lastRecordedAtMs ?? Number.NEGATIVE_INFINITY;
      if (current) {
        current.count += entry.count;
        if (ts > current.latestMs) current.latestMs = ts;
      } else {
        totals.set(entry.targetId, { count: entry.count, latestMs: ts });
      }
    }
    return [...totals.entries()]
      .sort(([leftId, left], [rightId, right]) => {
        if (left.count !== right.count) return right.count - left.count;
        if (left.latestMs !== right.latestMs) return right.latestMs - left.latestMs;
        return leftId < rightId ? -1 : leftId > rightId ? 1 : 0;
      })
      .map(([id]) => id);
  }

  /**
   * Top ≤4 actionable recently-used items ranked by pure frequency then recency (zero padding).
   */
  topSuggestions(options: {
    devices: readonly SmartDevice[];
    scenes: readonly HomeScene[];
    limit?: number;
  }): AssistantSuggestion[] {
    const limit = options.limit ?? 4;
    if (limit <= 0) return [];
    const sorted = [...this.entries].sort(compareHabitEntries);
    const results: AssistantSuggestion[] = [];
    const seenTargets = new Set<string>();

    for (const entry of sorted) {
      if (seenTargets.has(entry.targetId)) continue;
      const op = decodeHabitOperation(entry.operationKey);
      if (!op) continue;
      const intent: DeviceIntent = { targetId: entry.targetId, operation: op };
      if (!habitActionable(intent, options.devices, options.scenes)) continue;
      const title = habitSuggestionTitle(intent, options.devices, options.scenes);
      if (title === null) continue;
      seenTargets.add(entry.targetId);
      results.push({
        id: `recent:${entry.targetId}:${entry.operationKey}`,
        title,
        confidencePercent: null,
        intents: [intent],
      });
      if (results.length >= limit) break;
    }
    return results;
  }
}
