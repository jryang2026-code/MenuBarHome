import { t } from "../core/i18n.js";
import { evaluateIntentsWriteGate } from "../core/miAccountControl.js";
import type { MenuMijiaWindowsApp } from "./app.js";
import { buildHostCapabilityContext, isDualSourceEnabled } from "./cloudRefresh.js";
import { isWorkstationLockBlockingControl } from "./transport.js";

export function renderDiffPreviewCard(host: MenuMijiaWindowsApp): string {
  const preview = host.pendingDiffPreview;
  if (!preview) return "";
  const title = preview.hasHighRiskDevice
    ? t("确认执行 {count} 项变更（含高风险设备）", { count: preview.items.length })
    : t("确认执行 {count} 项设备变更", { count: preview.items.length });
  const rows = preview.items
    .map((item) => `<div class="cc-diff-preview-row ${item.isHighRisk ? "is-high-risk" : ""}">
      <span class="cc-diff-preview-name">${host.escapeHtml(item.deviceName)}</span>
      <span class="cc-diff-preview-change">${host.escapeHtml(item.fromState)} → ${host.escapeHtml(item.toState)}</span>
    </div>`)
    .join("");
  return `<div class="cc-diff-preview-card ${preview.hasHighRiskDevice ? "is-high-risk" : ""}" id="assistant-diff-preview" role="region" aria-label="${host.escapeHtml(title)}">
    <div class="cc-diff-preview-title">${host.escapeHtml(title)}</div>
    <div class="cc-diff-preview-list">${rows}</div>
    <div class="cc-diff-preview-actions">
      <button type="button" class="cc-inline-pill" id="btn-diff-cancel">${t("取消")}</button>
      <button type="button" class="cc-inline-pill is-primary" id="btn-diff-confirm">${t("确认执行")}</button>
    </div>
  </div>`;
}

export async function confirmPendingDiffPreview(host: MenuMijiaWindowsApp): Promise<boolean> {
  const preview = host.pendingDiffPreview;
  if (!preview) return false;
  host.pendingDiffPreview = null;
  if (preview.sourceRevision !== host.sourceRevision || preview.homeRevision !== host.homeRevision) {
    host.render();
    return false;
  }
  if (await isWorkstationLockBlockingControl(host)) {
    host.replyBanner = { text: t("屏幕已锁定，已阻止控制操作"), source: t("控制失败"), isError: true };
    host.render();
    return false;
  }
  if (host.settings.connectionMode !== "demo" || isDualSourceEnabled(host)) {
    const gateMsg = evaluateIntentsWriteGate({
      intents: preview.intents,
      context: buildHostCapabilityContext(host),
      languagePreference: host.settings.interfaceLanguage,
    });
    if (gateMsg !== null) {
      host.replyBanner = { text: gateMsg, source: t("控制失败"), isError: true };
      host.render();
      return false;
    }
  }
  const ok = await host.executeIntents([...preview.intents], preview.replyText, preview.sourceLabel, {
    recordHabits: preview.recordHabits,
  });
  host.render();
  return ok;
}

export function cancelPendingDiffPreview(host: MenuMijiaWindowsApp): void {
  if (!host.pendingDiffPreview) return;
  host.pendingDiffPreview = null;
  host.replyBanner = { text: t("已取消"), source: t("已取消") };
  host.render();
}
