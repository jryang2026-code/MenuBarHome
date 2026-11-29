import type { MenuMijiaWindowsApp } from "./app.js";
import { UserHabitMemory, habitActionable } from "../core/assistant.js";
import { tr3 } from "../core/i18n.js";
import type { AssistantSuggestion, SmartDevice } from "../core/models.js";
import { withAliases, type LayoutPrefs } from "./panelPrefs.js";

type ExtendedLayoutPrefs = LayoutPrefs & {
  readonly hiddenDeviceIds?: unknown;
};

function recentVisibleDevices(host: MenuMijiaWindowsApp): SmartDevice[] {
  const rawHidden = (host.layout as ExtendedLayoutPrefs).hiddenDeviceIds;
  const hiddenSet = new Set(
    Array.isArray(rawHidden)
      ? rawHidden.filter((id): id is string => typeof id === "string")
      : [],
  );
  const visible = hiddenSet.size > 0
    ? host.devices.filter((d) => !hiddenSet.has(d.id))
    : host.devices;
  return withAliases(host.layout, visible);
}

/** Up to 4 actionable recently-used items ranked by pure frequency then recency (zero padding). */
export function currentProactiveSuggestions(host: MenuMijiaWindowsApp): AssistantSuggestion[] {
  if (host.pendingSuggestions.length > 0) return [];
  const aliasedDevices = recentVisibleDevices(host);
  const local = new UserHabitMemory(host.settings.habitEntries).topSuggestions({
    devices: aliasedDevices,
    scenes: host.scenes,
    limit: 4,
  });
  const result: AssistantSuggestion[] = [];
  for (const item of local) {
    const actionableIntents = item.intents.filter((intent) => habitActionable(intent, aliasedDevices, host.scenes));
    if (actionableIntents.length === 0) continue;
    const candidate: AssistantSuggestion = { ...item, intents: actionableIntents };
    if (result.some((existing) => JSON.stringify(existing.intents) === JSON.stringify(candidate.intents))) continue;
    result.push(candidate);
    if (result.length === 4) break;
  }
  return result;
}

export function renderProactiveInlinePill(host: MenuMijiaWindowsApp, item: AssistantSuggestion): string {
  const tooltip = `${tr3("最近常用", "最近常用", "Recently Used")} · ${item.title}`;
  return `<button class="cc-inline-pill" data-proactive-id="${host.escapeHtml(item.id)}" title="${host.escapeHtml(tooltip)}" style="display:inline-flex;align-items:center;gap:4px;"><span>${host.escapeHtml(item.title)}</span></button>`;
}
