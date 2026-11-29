import type { MenuMijiaWindowsApp } from "./app.js";
import { t } from "../core/i18n.js";
import { answerStateQuery, parseStateQuery } from "../core/assistant/stateQuery.js";
import { parseQuickActionCommand } from "../core/quickActions.js";
import {
  IntentReply,
  IntentValidator,
  LocalIntentParser,
  ManualControlPolicy,
  ModelActionPolicy,
  UndoPhrase,
  UserHabitMemory,
  type LocalIntentParseOptions,
} from "../core/assistant.js";
import type { DeviceIntent, IntentPlan } from "../core/models.js";
import { withAliases } from "./panelPrefs.js";
import { executeBuiltInQuickAction } from "./speechGuard.js";
import { tr3 } from "./undoTracker.js";
import { buildHostCapabilityContext, isDualSourceEnabled } from "./cloudRefresh.js";
import { buildDiffPreview, requiresDiffPreview } from "../core/assistantDiffPreview.js";
import {
  evaluateDisabledUtteranceGate,
  evaluateIntentsWriteGate,
} from "../core/miAccountControl.js";

function localParseOptions(host: MenuMijiaWindowsApp): LocalIntentParseOptions {
  const cut = host.listCut;
  return {
    panelRoom: cut.kind === "room"
      ? { id: cut.roomId, name: cut.roomName }
      : null,
    usageOrder: new UserHabitMemory(
      host.settings.habitEntries,
      host.habitSequences(),
      host.lastHabitAction(),
    ).usageOrder(),
  };
}

export async function handleNaturalCommand(
  host: MenuMijiaWindowsApp,
  rawInput: string,
  preferDiffPreview = false,
): Promise<void> {
    const trimmed = rawInput.trim();
    if (!trimmed) return;
    const sourceRevision = host.sourceRevision;
    const homeRevision = host.homeRevision;
    host.pendingDiffPreview = null;
    host.pendingSuggestions = [];

    const query = parseStateQuery(trimmed);
    if (query) {
      const plan = answerStateQuery(query, withAliases(host.layout, host.devices));
      host.replyBanner = plan
        ? { text: plan.reply, source: t("本地直达") }
        : { text: t("当前快照没有可回答的状态"), source: t("本地直达"), isError: true };
      host.render();
      return;
    }

    const quickActionId = parseQuickActionCommand(trimmed);
    if (quickActionId) {
      await executeBuiltInQuickAction(host, quickActionId);
      if (homeRevision !== host.homeRevision) return;
      return;
    }

    if (UndoPhrase.isUndo(trimmed)) {
      await host.performUndo();
      if (homeRevision !== host.homeRevision) return;
      return;
    }

    const learnedMatch = host.settings.learnedShortcuts.find(
      (s) => s.phrase.replace(/\s+/g, "") === trimmed.replace(/\s+/g, ""),
    );
    if (learnedMatch) {
      await host.executeIntents(learnedMatch.intents, learnedMatch.reply, t("习惯记忆 0ms"), { recordHabits: true });
      if (homeRevision !== host.homeRevision) return;
      return;
    }

    host.isResolvingIntent = true;
    host.render();

    try {
      const aliasedDevices = withAliases(host.layout, host.devices);
      const localOutcome = LocalIntentParser.parseWithDiagnostic(trimmed, aliasedDevices, host.scenes, localParseOptions(host));
      let plan: IntentPlan | null = localOutcome.kind === "matched" ? localOutcome.plan : null;
      let sourceLabel = t("本地直达");

      if (
        (!plan || (plan.intents.length === 0 && plan.suggestions.length === 0)) &&
        (host.settings.connectionMode !== "demo" || isDualSourceEnabled(host))
      ) {
        const disabledMsg = evaluateDisabledUtteranceGate({
          utterance: trimmed,
          context: buildHostCapabilityContext(host),
          aliases: host.layout.aliases,
          languagePreference: host.settings.interfaceLanguage,
        });
        if (disabledMsg !== null) {
          host.pendingSuggestions = [];
          host.replyBanner = { text: disabledMsg, source: t("控制失败"), isError: true };
          host.isResolvingIntent = false;
          host.render();
          return;
        }
      }

      if (!plan && localOutcome.kind === "missed" && localOutcome.reason !== "unrecognizedPhrasing") {
        host.pendingSuggestions = [];
        host.replyBanner = {
          text:
            localOutcome.reason === "unsupportedAction"
              ? t("该设备不支持此操作")
              : t("未找到匹配的设备，请检查房间或设备名称"),
          source: t("本地直达"),
          isError: true,
        };
        host.isResolvingIntent = false;
        host.render();
        return;
      }

      if (!plan) {
        host.pendingSuggestions = [];
        host.replyBanner = {
          text: tr3(
            "未识别到可执行的指令。试试「打开客厅灯」「空调调到 26 度」这类说法",
            "未辨識到可執行的指令。試試「打開客廳燈」「冷氣調到 26 度」這類說法",
            'Command not recognized. Try phrases like "Turn on the living room light" or "Set the AC to 26"',
          ),
          source: t("本地直达"),
          isError: true,
        };
        host.isResolvingIntent = false;
        host.render();
        return;
      }

      if (plan.intents.length > 0 && (host.settings.connectionMode !== "demo" || isDualSourceEnabled(host))) {
        const gateMsg = evaluateIntentsWriteGate({
          intents: plan.intents,
          context: buildHostCapabilityContext(host),
          languagePreference: host.settings.interfaceLanguage,
        });
        if (gateMsg !== null) {
          host.pendingSuggestions = [];
          host.replyBanner = { text: gateMsg, source: t("控制失败"), isError: true };
          host.isResolvingIntent = false;
          host.render();
          return;
        }
      }

      const sanitized = IntentValidator.sanitize(plan.intents, aliasedDevices, host.scenes);
      host.pendingSuggestions = [...plan.suggestions];
      // A local plan has no confirmation step of its own, so a high-risk auto-resolved target waits
      // for a tap before it runs (#274 review). Low-risk devices execute immediately.
      const hazardous = sanitized.filter((intent) =>
        ManualControlPolicy.requiresConfirmation(intent, aliasedDevices),
      );
      if (preferDiffPreview && sanitized.length > 0 && requiresDiffPreview(sanitized, aliasedDevices)) {
        const replyText = plan.reply || IntentReply.describe(sanitized, aliasedDevices, host.scenes);
        host.pendingDiffPreview = buildDiffPreview({
          intents: sanitized,
          devices: aliasedDevices,
          scenes: host.scenes,
          replyText,
          sourceLabel,
          utterance: trimmed,
          recordHabits: plan.source === "local",
          learnAfterRun: false,
          sourceRevision,
          homeRevision,
        });
        if (hazardous.length > 0) {
          host.pendingSuggestions = ModelActionPolicy.chips(sanitized, null, "confirm:local", aliasedDevices, host.scenes, true);
          const hint = ManualControlPolicy.wallSwitchLightHintForIntents(hazardous, aliasedDevices);
          host.replyBanner = {
            text: t("「{action}」属于高风险设备，再点一次确认执行", {
              action: IntentReply.describe(hazardous, aliasedDevices, host.scenes).replace(/^已/, ""),
            }),
            source: t("需要确认"),
            ...(hint ? { hint } : {}),
          };
        }
        host.isResolvingIntent = false;
        host.render();
        return;
      }
      if (hazardous.length > 0) {
        host.pendingSuggestions = ModelActionPolicy.chips(sanitized, null, "confirm:local", aliasedDevices, host.scenes, true);
        const hint = ManualControlPolicy.wallSwitchLightHintForIntents(hazardous, aliasedDevices);
        host.replyBanner = {
          text: t("「{action}」属于高风险设备，再点一次确认执行", {
            action: IntentReply.describe(hazardous, aliasedDevices, host.scenes).replace(/^已/, ""),
          }),
          source: t("需要确认"),
          ...(hint ? { hint } : {}),
        };
        host.render();
        return;
      }
      if (sanitized.length === 0 && plan.suggestions.length > 0) {
        host.replyBanner = { text: plan.reply || ModelActionPolicy.confirmationReply(null), source: t("需要确认") };
        return;
      }
      if (sanitized.length === 0) {
        host.replyBanner =
          plan.intents.length > 0
            ? { text: t("无法找到指令对应的设备"), source: t("控制失败"), isError: true }
            : { text: plan.reply || t("无法找到指令对应的设备"), source: sourceLabel, isError: !plan.reply };
        return;
      }
      const replyText =
        plan.reply || IntentReply.describe(sanitized, aliasedDevices, host.scenes);
      await host.executeIntents(sanitized, replyText, sourceLabel, {
        recordHabits: plan.source === "local",
      });
      if (sourceRevision !== host.sourceRevision || homeRevision !== host.homeRevision) return;
    } catch (err) {
      if (sourceRevision !== host.sourceRevision || homeRevision !== host.homeRevision) return;
      const msg = err instanceof Error ? err.message : String(err);
      host.replyBanner = {
        text: msg,
        source: t("出错提示"),
        isError: true,
      };
    } finally {
      if (sourceRevision === host.sourceRevision && homeRevision === host.homeRevision) {
        host.isResolvingIntent = false;
        host.render();
      }
    }
  }

export function learnShortcut(
    host: MenuMijiaWindowsApp,
    phrase: string,
    reply: string,
    intents: readonly DeviceIntent[],
  ): void {
    const clean = phrase.trim();
    if (clean.length < 2 || clean.length > 18) return;
    if (host.settings.learnedShortcuts.some((s) => s.phrase === clean)) return;
    host.settings.learnedShortcuts.unshift({
      phrase: clean,
      reply,
      intents,
      learnedAt: new Date().toISOString(),
    });
    if (host.settings.learnedShortcuts.length > 25) {
      host.settings.learnedShortcuts.length = 25;
    }
    host.saveSettings();
  }
