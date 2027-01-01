import { homeAssistantIdentity } from "../core/homeAssistant.js";
import { effectiveHaRemoteURL, getActiveHaEndpointKind, isUnrecognizedHaBaseUrl } from "../core/haTransportGate.js";
import type { LanguagePreference } from "../core/i18n.js";
import { getAccountTokenStatus, hasSecondaryMiAccountsInIndex, makeMiAccount } from "../core/miAccountsStore.js";
import type { ConnectionStatus } from "../core/models.js";
import { isCloudLoginRefused426Reason } from "../core/miCloudClient.js";
import { tr3 } from "../core/safetyAndHealth.js";
import type { MenuMijiaWindowsApp } from "./app.js";
import { SF_ICONS } from "./appConstants.js";
import { getHostHaLifecyclePhase, getHostMiAccountsState, isDualSourceEnabled, isHostHaEnabled, miSessionEntries, resolveEnabledMiAccountsForHost } from "./cloudRefresh.js";
import { hasMatchingDomShape, morphMatchingDom } from "./dom.js";
import { isVerboseConnectionFooter } from "./panelView.js";
/** Plain-language connection state for the footer and its keyboard-reachable detail card. */
export type ConnectionBadge = "online" | "connecting" | "degraded" | "reauth" | "offline" | "demo" | "unconfigured";
export interface ConnectionSourceItem {
  readonly id: "mi" | "ha" | "demo" | "identity";
  readonly name: string;
  readonly statusText: string;
  readonly badge: ConnectionBadge;
}
export type ConnectionStatusActionKind = "retry" | "retryIdentity" | "settings" | "qr" | "leaveDemo";
export interface ConnectionStatusAction { readonly kind: ConnectionStatusActionKind; readonly label: string; }
export type ConnectionTone = "online" | "syncing" | "degraded" | "offline" | "demo" | "unconfigured";
export interface ConnectionStatusPresentation {
  readonly tone: ConnectionTone;
  readonly icon: string;
  readonly text: string;
  readonly action: ConnectionStatusAction | null;
  readonly sources: readonly ConnectionSourceItem[];
}
const BADGE_ICON: Readonly<Record<ConnectionBadge, string>> = {
  online: SF_ICONS.checkmarkCircleFill,
  connecting: SF_ICONS.arrowClockwise,
  degraded: SF_ICONS.wifi,
  reauth: SF_ICONS.qrcode,
  offline: SF_ICONS.wifiSlash,
  demo: SF_ICONS.sparkles,
  unconfigured: SF_ICONS.link,
};
const BADGE_LABEL: Readonly<Record<ConnectionBadge, readonly [string, string, string]>> = {
  online: ["在线", "線上", "Online"],
  connecting: ["连接中", "連線中", "Connecting"],
  degraded: ["部分可用", "部分可用", "Degraded"],
  reauth: ["需重新登录", "需重新登入", "Sign-in required"],
  offline: ["不可用", "不可用", "Unavailable"],
  demo: ["演示", "示範", "Demo"],
  unconfigured: ["未启用", "未啟用", "Not in use"],
};
/** "system" must follow the resolved UI language, not Node's `navigator.languages` in tests. */
const prefOf = (host: MenuMijiaWindowsApp): LanguagePreference | undefined =>
  host.settings.interfaceLanguage === "system" ? undefined : host.settings.interfaceLanguage;
function tr(host: MenuMijiaWindowsApp, hans: string, hant: string, en: string, params?: Readonly<Record<string, string | number>>): string {
  return tr3(hans, hant, en, params, prefOf(host));
}
/** The footer must count every Xiaomi login the rest of the app already merges: the live session, an override
 * list, hydrated accounts, and an index that still proves a secondary login after `mi_session` went empty. */
const hasMi = (host: MenuMijiaWindowsApp): boolean =>
  host.settings.miSession !== null ||
  (host.miAccountsOverride?.length ?? 0) > 0 ||
  (getHostMiAccountsState(host)?.accounts.length ?? 0) > 0 ||
  hasSecondaryMiAccountsInIndex();
const hasUnrecognizedActiveHA = (host: MenuMijiaWindowsApp): boolean =>
  host.settings.connectionMode === "homeAssistant" && isUnrecognizedHaBaseUrl(host.settings.haBaseURL);
const hasHA = (host: MenuMijiaWindowsApp): boolean =>
  homeAssistantIdentity(host.settings.haBaseURL, host.settings.haToken) !== null || hasUnrecognizedActiveHA(host);
/** One owner for dual-source detection so the footer can never disagree with the merge pipeline. */
const usesDualSource = (host: MenuMijiaWindowsApp): boolean =>
  host.settings.connectionMode !== "demo" && isDualSourceEnabled(host);
/**
 * A Xiaomi login that still exists but was turned off in Settings is configured, not connected. Reporting the
 * platform as connected would promise control the gates then refuse, so the footer names the disabled state.
 */
function allMiAccountsDisabled(host: MenuMijiaWindowsApp): boolean {
  const listed = host.miAccountsOverride ?? getHostMiAccountsState(host)?.accounts ?? [];
  const known = listed.length > 0 ? listed : host.settings.miSession !== null ? [makeMiAccount(host.settings.miSession)] : [];
  return known.length > 0 && resolveEnabledMiAccountsForHost(host, known).length === 0;
}
interface MiExpirySummary {
  readonly configured: number;
  readonly expired: number;
}

/**
 * Expiry belongs to one login, not to the platform. A secondary account can keep serving devices after the
 * primary cookie lapses (or a merged 401 lands on only one account), so the footer may only say `reauth` when no
 * Xiaomi login is left; a partial outage stays `degraded` (#280 review).
 */
function miExpirySummary(host: MenuMijiaWindowsApp): MiExpirySummary {
  const entries = miSessionEntries(host);
  // Dual-source refreshes write the same merged snapshot, so one owner covers both merge pipelines.
  const tokenStatuses = host.multiAccountState?.merged?.accountTokenStatuses ?? {};
  let expired = 0;
  for (const entry of entries) {
    // The verdict must be the one Settings shows (`getAccountTokenStatus`): a command can park a
    // per-account rejection (`markAccountSessionRejected`) between refreshes, and the cookie clock
    // may also have moved on, so the last refresh's merged snapshot alone lags (#697).
    const rejected =
      (entry.id !== "" && tokenStatuses[entry.id]?.kind === "expired") ||
      getAccountTokenStatus(entry.session).kind === "expired";
    if (rejected) expired += 1;
  }
  // `miSessionExpired` is either the one live session's own rejection or, after a multi-account refresh, that
  // every configured account expired; both mean no usable Xiaomi login remains.
  if (host.miSessionExpired) {
    const configured = Math.max(entries.length, 1);
    return { configured, expired: configured };
  }
  // An index-only secondary login proves the platform is configured without exposing a session to inspect.
  if (entries.length === 0 && hasSecondaryMiAccountsInIndex()) return { configured: 1, expired: 0 };
  return { configured: entries.length, expired };
}

interface MiLoginRefused426Summary {
  readonly configured: number;
  readonly refused: number;
  readonly expired: number;
  readonly hasDisabledRefused: boolean;
}

/**
 * Counts currently enabled Xiaomi accounts reporting a non-destructive HTTP 426 login refusal (#625).
 * Kept strictly separate from `miExpirySummary` so HTTP 426 never marks a stored session expired.
 */
function miLoginRefused426Summary(host: MenuMijiaWindowsApp): MiLoginRefused426Summary {
  const entries = miSessionEntries(host);
  const known = entries.map((entry) => {
    const account = makeMiAccount(entry.session);
    return entry.id ? { ...account, id: entry.id } : account;
  });
  const enabled = resolveEnabledMiAccountsForHost(host, known);
  const enabledIds = new Set(enabled.map((acc) => acc.id));
  const dualStatuses = host.dualSourceCoordinator?.getLastMerged()?.accountStatuses;
  const accountStatuses =
    dualStatuses && Object.keys(dualStatuses).length > 0
      ? dualStatuses
      : host.multiAccountState?.merged?.accountStatuses ?? {};
  const tokenStatuses = host.multiAccountState?.merged?.accountTokenStatuses ?? {};
  const isAccount426 = (id: string): boolean => {
    const status = accountStatuses[id];
    return (
      host.miLoginRefusedAccountIds.has(id) ||
      (status?.kind === "disconnected" && isCloudLoginRefused426Reason(status.reason))
    );
  };
  let refused = 0;
  let expired = 0;
  for (const acc of enabled) {
    if (isAccount426(acc.id)) {
      refused += 1;
    } else if (
      tokenStatuses[acc.id]?.kind === "expired" ||
      getAccountTokenStatus(acc.session).kind === "expired"
    ) {
      expired += 1;
    }
  }
  const hasDisabledRefused =
    known.some((acc) => !enabledIds.has(acc.id) && isAccount426(acc.id)) ||
    Array.from(host.miLoginRefusedAccountIds).some((id) => !enabledIds.has(id));
  return { configured: enabled.length, refused, expired, hasDisabledRefused };
}

const IS_ACTIVE_MI = (host: MenuMijiaWindowsApp): boolean => host.settings.connectionMode !== "homeAssistant";
const IS_ACTIVE_HA = (host: MenuMijiaWindowsApp): boolean => host.settings.connectionMode === "homeAssistant";
function platformName(host: MenuMijiaWindowsApp): string {
  return IS_ACTIVE_HA(host) ? "Home Assistant" : tr(host, "米家", "米家", "Xiaomi Home");
}
function unavailableText(host: MenuMijiaWindowsApp, platform = platformName(host)): string {
  // A Latin platform name needs a space before Chinese copy; 米家 does not.
  const gap = /^[\x00-\x7f]/.test(platform) ? " " : "";
  return tr(host, `{platform}${gap}暂不可用，部分设备暂无数据`, `{platform}${gap}暫時不可用，部分裝置暫無資料`, "{platform} unavailable; some devices have no data", { platform });
}
const haErrorMessage = (host: MenuMijiaWindowsApp): string => host.haConnectionError ?? "";

/**
 * One owner for the retryable identity-migration copy (Nit-8, #293). The footer label, its recovery
 * action and the detail card all read this, so the three trilingual strings cannot drift apart.
 */
export interface IdentityMigrationPresentation {
  readonly text: string;
  readonly sourceName: string;
  readonly sourceStatus: string;
  readonly retryLabel: string;
}

export function identityMigrationPresentation(host: MenuMijiaWindowsApp): IdentityMigrationPresentation | null {
  const diagnostic = host.identityMigrationDiagnostic;
  if (!diagnostic) return null;
  // The vault and the settings payload fail for different reasons, so the copy names which one.
  const isVaultFailure = diagnostic === "credential_vault_read_failed";
  return {
    text: isVaultFailure
      ? tr(host, "凭据读取失败，可重试", "憑據讀取失敗，可重試", "Could not read credentials; retry")
      : tr(host, "本机配置读取失败，可重试", "本機設定讀取失敗，可重試", "Could not read local settings; retry"),
    sourceName: isVaultFailure
      ? tr(host, "本机凭据库", "本機憑據庫", "Credential store")
      : tr(host, "本机配置", "本機設定", "Local settings"),
    sourceStatus: isVaultFailure
      ? tr(host, "无法读取已保存凭据 · 请重试", "無法讀取已儲存憑據 · 請重試", "Could not read saved credentials · retry")
      : tr(host, "无法读取已保存配置 · 请重试", "無法讀取已儲存設定 · 請重試", "Could not read saved settings · retry"),
    retryLabel: tr(host, "重试读取", "重試讀取", "Retry"),
  };
}

interface SourcePresentation {
  readonly badge: ConnectionBadge;
  readonly text: string;
}

/**
 * Every configured Xiaomi account reports its own connection, so one broken account can never hide behind a
 * healthy first entry. `undefined` means "no per-account data" (single legacy session).
 */
function miAccountStatuses(host: MenuMijiaWindowsApp): readonly { readonly kind: string }[] {
  const dual = host.dualSourceCoordinator?.getLastMerged()?.accountStatuses;
  const statuses = dual && Object.keys(dual).length > 0 ? dual : host.multiAccountState?.merged?.accountStatuses;
  return statuses ? Object.values(statuses) : [];
}

function miAccountsConnected(host: MenuMijiaWindowsApp): number {
  return miAccountStatuses(host).filter((status) => status.kind === "connected").length;
}

/**
 * `cloudValuesStale` belongs to Xiaomi Cloud alone. Home Assistant reads its own coordinator status or its own
 * error message, never this flag and never `valuesAreStale` (which follows the active connection mode).
 */
function miSourcePresentation(host: MenuMijiaWindowsApp, dual: boolean, statuses: Readonly<Record<string, ConnectionStatus>> | null): SourcePresentation {
  if (!IS_ACTIVE_MI(host) && !dual) return { badge: "unconfigured", text: tr(host, "未启用", "未啟用", "Not in use") };
  // Turning an account off is a deliberate choice, not an expiry: name it before the session-expiry check.
  if (allMiAccountsDisabled(host)) {
    return { badge: "unconfigured", text: tr(host, "米家已停用", "米家已停用", "Xiaomi Home is turned off") };
  }
  const expiry = miExpirySummary(host);
  if (expiry.configured > 0 && expiry.expired >= expiry.configured) {
    return { badge: "reauth", text: tr(host, "登录已过期 · 需要重新扫码", "登入已過期 · 需要重新掃碼", "Session expired · re-scan required") };
  }
  if (host.isSyncingCloud) return { badge: "connecting", text: tr(host, "正在连接…", "正在連線…", "Connecting…") };
  const cloud = dual ? statuses?.xiaomiCloud ?? null : null;
  if (cloud?.kind === "connecting") return { badge: "connecting", text: tr(host, "正在连接…", "正在連線…", "Connecting…") };
  const refused426 = miLoginRefused426Summary(host);
  const allEnabledRefused426 =
    refused426.refused > 0 &&
    refused426.configured > 0 &&
    refused426.refused + refused426.expired >= refused426.configured;
  const cloudIs426 =
    cloud?.kind === "disconnected" &&
    isCloudLoginRefused426Reason(cloud.reason) &&
    (allEnabledRefused426 || (refused426.refused === 0 && !refused426.hasDisabledRefused));
  if (cloudIs426 || allEnabledRefused426) {
    return {
      badge: "reauth",
      text: tr(
        host,
        "米家云拒绝了当前登录 (HTTP 426)，请重新扫码登录",
        "米家雲拒絕了目前登入 (HTTP 426)，請重新掃碼登入",
        "Xiaomi cloud refused the current sign-in (HTTP 426); please scan again",
      ),
    };
  }
  if (refused426.refused > 0) {
    return {
      badge: "degraded",
      text: tr(
        host,
        "有米家账号被拒绝登录 (HTTP 426)，请重新扫码登录",
        "有米家帳號遭拒絕登入 (HTTP 426)，請重新掃碼登入",
        "A Xiaomi account sign-in was refused (HTTP 426); please scan again",
      ),
    };
  }
  if (cloud?.kind === "disconnected") return { badge: "offline", text: unavailableText(host, tr(host, "米家", "米家", "Xiaomi Home")) };
  if (host.cloudValuesStale) return { badge: "degraded", text: tr(host, "暂不可用 · 设备状态可能过期", "暫時不可用 · 裝置狀態可能過期", "Unavailable · device states may be stale") };
  const total = miAccountStatuses(host).length;
  if (total > 0) {
    const connected = miAccountsConnected(host);
    if (connected === 0) return { badge: "offline", text: unavailableText(host, tr(host, "米家", "米家", "Xiaomi Home")) };
    if (connected < total) {
      return {
        badge: "degraded",
        text: tr(host, "部分米家账号异常 · 部分设备暂无数据", "部分米家帳號異常 · 部分裝置暫無資料", "Some Xiaomi Home accounts unavailable · some devices have no data"),
      };
    }
  }
  // A lapsed login the server still accepts one moment longer is still a partial outage, not a healthy platform.
  if (expiry.expired > 0) {
    return {
      badge: "degraded",
      text: tr(host, "部分米家账号异常 · 部分设备暂无数据", "部分米家帳號異常 · 部分裝置暫無資料", "Some Xiaomi Home accounts unavailable · some devices have no data"),
    };
  }
  return dual
    ? { badge: "online", text: tr(host, "已连接", "已連線", "Connected") }
    : { badge: "online", text: tr(host, "已连接 · {count} 台设备", "已連線 · {count} 台裝置", "Connected · {count} devices", { count: host.devices.length }) };
}

/** Home Assistant owns only its own coordinator status, error message and sync state. */
function haSourcePresentation(host: MenuMijiaWindowsApp, dual: boolean, statuses: Readonly<Record<string, ConnectionStatus>> | null): SourcePresentation {
  if (!IS_ACTIVE_HA(host) && !dual) return { badge: "unconfigured", text: tr(host, "未启用", "未啟用", "Not in use") };
  const haPhase = getHostHaLifecyclePhase(host);
  if (haPhase === "stop_timeout") {
    return { badge: "degraded", text: tr(host, "还在停止 · 重试", "還在停止 · 重試", "Still stopping · Retry") };
  }
  if (haPhase === "stopping") {
    return { badge: "connecting", text: tr(host, "正在停止…", "正在停止…", "Stopping…") };
  }
  if (isUnrecognizedHaBaseUrl(host.settings.haBaseURL)) {
    return {
      badge: "reauth",
      text: tr(host, "Home Assistant 地址无法识别", "Home Assistant 位址無法辨識", "Home Assistant address unrecognized"),
    };
  }
  if (!isHostHaEnabled(host)) {
    return {
      badge: "unconfigured",
      text: tr(host, "Home Assistant 已停用", "Home Assistant 已停用", "Home Assistant is turned off"),
    };
  }
  const message = haErrorMessage(host);
  if (message.includes("Home Assistant authentication rejected")) {
    return { badge: "reauth", text: tr(host, "凭据或地址需更新", "憑證或地址需更新", "Credentials or address need attention") };
  }
  if (message.includes("Home Assistant endpoint has not been approved") || message.includes("未授权的网络来源")) {
    return { badge: "offline", text: tr(host, "未连接（已拒绝明文 http）", "未連線（已拒絕明文 http）", "Not connected (plaintext http declined)") };
  }
  const status = dual ? statuses?.homeAssistant ?? null : null;
  if (status?.kind === "connecting") return { badge: "connecting", text: tr(host, "正在连接…", "正在連線…", "Connecting…") };
  if (status?.kind === "disconnected") return { badge: "offline", text: unavailableText(host, "Home Assistant") };
  if (!dual) {
    if (message !== "") return { badge: "offline", text: unavailableText(host, "Home Assistant") };
    // In single-source Home Assistant mode `valuesAreStale` is Home Assistant's own staleness, never Xiaomi's.
    if (IS_ACTIVE_HA(host) && host.valuesAreStale) {
      return { badge: "degraded", text: tr(host, "设备状态可能过期，正在等待同步", "裝置狀態可能過期，正在等待同步", "Device states may be stale; waiting to sync") };
    }
  }
  if (host.isSyncingCloud) return { badge: "connecting", text: tr(host, "正在连接…", "正在連線…", "Connecting…") };
  const hasRemote = effectiveHaRemoteURL(host.settings.haBaseURL, host.settings.haRemoteURL) !== null;
  const activeKind = hasRemote ? getActiveHaEndpointKind(host.settings.haBaseURL) : null;
  const endpointTag =
    activeKind === "remote"
      ? tr(host, "远程", "遠端", "Remote")
      : activeKind === "primary"
        ? tr(host, "本地", "本機", "Local")
        : null;
  if (dual) {
    return {
      badge: "online",
      text: endpointTag
        ? tr(host, "已连接（{endpoint}）", "已連線（{endpoint}）", "Connected ({endpoint})", { endpoint: endpointTag })
        : tr(host, "已连接", "已連線", "Connected"),
    };
  }
  return {
    badge: "online",
    text: endpointTag
      ? tr(host, "已连接（{endpoint}） · {count} 台设备", "已連線（{endpoint}） · {count} 台裝置", "Connected ({endpoint}) · {count} devices", { endpoint: endpointTag, count: host.devices.length })
      : tr(host, "已连接 · {count} 台设备", "已連線 · {count} 台裝置", "Connected · {count} devices", { count: host.devices.length }),
  };
}
export function resolveConnectionStatus(host: MenuMijiaWindowsApp): ConnectionStatusPresentation {
  // Nit-1 (#293 comment): a read failure outranks demo mode. A demo home whose settings or vault
  // could not be read must still offer `retryIdentity`, or the footer strands the user in a sample
  // home with no way to learn why their real configuration is missing.
  const identity = identityMigrationPresentation(host);
  if (identity) {
    return {
      tone: "offline",
      icon: SF_ICONS.exclamationTriangleFill,
      text: identity.text,
      action: { kind: "retryIdentity", label: identity.retryLabel },
      sources: [{ id: "identity", name: identity.sourceName, statusText: identity.sourceStatus, badge: "offline" }],
    };
  }
  if (host.settings.connectionMode === "demo") {
    return {
      tone: "demo",
      icon: SF_ICONS.sparkles,
      text: tr(host, "示例家庭，不会控制真实设备", "範例家庭，不會控制真實裝置", "Demo home; won't control real devices"),
      action: { kind: "leaveDemo", label: tr(host, "连接真实家庭", "連線真實家庭", "Connect a real home") },
      sources: [{ id: "demo", name: tr(host, "示例家庭", "範例家庭", "Demo home"), statusText: tr(host, "本地演示数据", "本機示範資料", "Local demo data"), badge: "demo" }],
    };
  }
  if (!hasMi(host) && !hasHA(host)) {
    return {
      tone: "unconfigured",
      icon: SF_ICONS.link,
      text: tr(host, "还没连接家居平台", "還沒連線家居平台", "No smart home platform connected"),
      action: { kind: "settings", label: tr(host, "去连接", "去連線", "Connect") },
      sources: [],
    };
  }
  const dual = usesDualSource(host);
  const dualStatuses = dual ? host.dualSourceCoordinator?.getSourceStatuses() ?? null : null;
  const miView = hasMi(host) ? miSourcePresentation(host, dual, dualStatuses) : null;
  const haView = hasHA(host) ? haSourcePresentation(host, dual, dualStatuses) : null;
  const haUnrecognized = isUnrecognizedHaBaseUrl(host.settings.haBaseURL);
  const haPhase = hasHA(host) ? getHostHaLifecyclePhase(host) : "enabled";
  const haTurnedOff = hasHA(host) && !haUnrecognized && !isHostHaEnabled(host) && haPhase !== "stopping";
  const sources: ConnectionSourceItem[] = [];
  if (miView) sources.push({ id: "mi", name: tr(host, "米家", "米家", "Xiaomi Home"), statusText: miView.text, badge: miView.badge });
  if (haView) sources.push({ id: "ha", name: "Home Assistant", statusText: haView.text, badge: haView.badge });
  const actions = {
    retry: { kind: "retry" as const, label: tr(host, "重试连接", "重試連線", "Retry connection") },
    settings: { kind: "settings" as const, label: tr(host, "查看连接", "查看連線", "Check connection") },
    qr: { kind: "qr" as const, label: tr(host, "重新扫码", "重新掃碼", "Re-scan") },
  };
  const present = (tone: ConnectionTone, icon: string, text: string, action: ConnectionStatusAction | null) =>
    ({ tone, icon, text, action, sources });
  const miExpiredText = tr(host, "米家登录已过期 · 重新扫码", "米家登入已過期 · 重新掃碼", "Xiaomi Home session expired · re-scan");
  const haAuthText = tr(host, "Home Assistant 凭据或地址需更新", "Home Assistant 憑證或地址需更新", "Home Assistant credentials or address need attention");
  const haPlaintextText = tr(host, "Home Assistant 未连接（已拒绝明文 http）", "Home Assistant 未連線（已拒絕明文 http）", "Home Assistant not connected (plaintext http declined)");
  const haMessage = haErrorMessage(host);
  const haPlaintextDeclined = haMessage.includes("Home Assistant endpoint has not been approved") || haMessage.includes("未授权的网络来源");
  const miIs426 = miView !== null && isCloudLoginRefused426Reason(miView.text);
  /** Every badge owns one recovery entry point, so a partial outage never offers a dead-end retry. */
  const recoveryFor = (id: "mi" | "ha", badge: ConnectionBadge): ConnectionStatusAction | null => {
    if (badge === "connecting") return null;
    if (badge === "unconfigured") return actions.settings;
    if (id === "mi") return badge === "reauth" || miIs426 ? actions.qr : actions.retry;
    // A dead credential or a declined plaintext endpoint is fixed in Settings, not by retrying.
    return badge === "reauth" || haPlaintextDeclined ? actions.settings : actions.retry;
  };
  const miDownText = miView === null
    ? unavailableText(host, tr(host, "米家", "米家", "Xiaomi Home"))
    : miView.badge === "reauth"
      ? (miIs426 ? miView.text : miExpiredText)
      : miIs426
        ? miView.text
        : miView.badge === "unconfigured"
          ? miView.text
          : host.cloudValuesStale ? unavailableText(host, tr(host, "米家", "米家", "Xiaomi Home")) : miView.text;
  const haDownText = haView === null
    ? unavailableText(host, "Home Assistant")
    : haUnrecognized
      ? haView.text
      : haView.badge === "reauth"
        ? haAuthText
        : haPlaintextDeclined ? haPlaintextText : haView.text;
  if (dual) {
    // Each platform stands on its own status; `cloudValuesStale` and `valuesAreStale` never cross over here.
    const miBadge = miView?.badge ?? "online";
    const haBadge = haView?.badge ?? "online";
    const miUp = miBadge === "online";
    const haUp = haBadge === "online";
    if (!miUp && haUp) {
      if (miBadge === "connecting") return present("syncing", SF_ICONS.arrowClockwise, tr(host, "正在连接米家…", "正在連線米家…", "Connecting to Xiaomi Home…"), null);
      // A healthy Home Assistant keeps the panel usable; name the specific Xiaomi fault and its own recovery.
      return present("degraded", BADGE_ICON[miBadge], miDownText, recoveryFor("mi", miBadge));
    }
    if (miUp && !haUp) {
      if (haPhase === "stopping") {
        return present("syncing", SF_ICONS.arrowClockwise, tr(host, "正在停止 Home Assistant…", "正在停止 Home Assistant…", "Stopping Home Assistant…"), null);
      }
      if (haTurnedOff) {
        if (host.isSyncingCloud) return present("syncing", SF_ICONS.arrowClockwise, tr(host, "正在同步家居平台…", "正在同步家居平台…", "Syncing smart home platforms…"), null);
        return present("online", SF_ICONS.checkmarkCircleFill, tr(host, "设备同步正常", "裝置同步正常", "Devices synced"), null);
      }
      if (haBadge === "connecting") return present("syncing", SF_ICONS.arrowClockwise, tr(host, "正在连接 Home Assistant…", "正在連線 Home Assistant…", "Connecting to Home Assistant…"), null);
      return present("degraded", BADGE_ICON[haBadge], haDownText, recoveryFor("ha", haBadge));
    }
    if (!miUp && !haUp) {
      if (haPhase === "stopping") {
        return present("syncing", SF_ICONS.arrowClockwise, tr(host, "正在停止 Home Assistant…", "正在停止 Home Assistant…", "Stopping Home Assistant…"), null);
      }
      if (haTurnedOff) {
        if (miBadge === "unconfigured") {
          return present("unconfigured", SF_ICONS.wifiSlash, tr(host, "米家与 Home Assistant 均已停用", "米家與 Home Assistant 均已停用", "Xiaomi Home and Home Assistant are turned off"), actions.settings);
        }
        if (miBadge === "connecting") {
          return present("syncing", SF_ICONS.arrowClockwise, tr(host, "正在连接米家…", "正在連線米家…", "Connecting to Xiaomi Home…"), null);
        }
        if (miBadge === "degraded") {
          return present("degraded", SF_ICONS.wifi, miDownText, recoveryFor("mi", miBadge));
        }
        return present("offline", BADGE_ICON[miBadge], miDownText, recoveryFor("mi", miBadge));
      }
      if (miBadge === "connecting" || haBadge === "connecting") {
        return present("syncing", SF_ICONS.arrowClockwise, tr(host, "正在连接家居平台…", "正在連線家居平台…", "Connecting to smart home platforms…"), null);
      }
      // A partially reachable account is not a total outage: keep the degraded tone and name the dead platform.
      if (miBadge === "degraded" || haBadge === "degraded") {
        const haFullyDown = haBadge === "offline" || haBadge === "reauth";
        return present(
          "degraded",
          SF_ICONS.wifi,
          unavailableText(host, haFullyDown ? "Home Assistant" : tr(host, "米家", "米家", "Xiaomi Home")),
          haFullyDown ? recoveryFor("ha", haBadge) : recoveryFor("mi", miBadge),
        );
      }
      // Both sides are dead (expired, declined, or disconnected): the detail card carries each reason.
      return present("offline", SF_ICONS.wifiSlash, tr(host, "米家与 Home Assistant 均不可用", "米家與 Home Assistant 均不可用", "Xiaomi Home and Home Assistant are both unavailable"), actions.settings);
    }
    if (host.isSyncingCloud) return present("syncing", SF_ICONS.arrowClockwise, tr(host, "正在同步家居平台…", "正在同步家居平台…", "Syncing smart home platforms…"), null);
    return present("online", SF_ICONS.checkmarkCircleFill, tr(host, "设备同步正常", "裝置同步正常", "Devices synced"), null);
  }
  if (IS_ACTIVE_HA(host) && haView) {
    if (haPhase === "stopping") return present("syncing", SF_ICONS.arrowClockwise, haView.text, null);
    if (haView.badge === "unconfigured") return present("unconfigured", SF_ICONS.wifiSlash, haView.text, actions.settings);
    if (haView.badge === "reauth") return present("offline", SF_ICONS.exclamationTriangleFill, haDownText, actions.settings);
    if (haView.badge === "offline") return present("offline", SF_ICONS.wifiSlash, haDownText, actions.settings);
    if (haView.badge === "degraded") return present("degraded", SF_ICONS.wifi, haView.text, actions.retry);
    if (haView.badge === "connecting") {
      return present("syncing", SF_ICONS.arrowClockwise, tr(host, "正在连接{platform}…", "正在連線{platform}…", "Connecting to {platform}…", { platform: platformName(host) }), null);
    }
    return present("online", SF_ICONS.checkmarkCircleFill, tr(host, "设备同步正常", "裝置同步正常", "Devices synced"), null);
  }
  if (miView) {
    if (miView.badge === "unconfigured") return present("unconfigured", SF_ICONS.wifiSlash, miView.text, actions.settings);
    if (miView.badge === "reauth") return present("offline", SF_ICONS.qrcode, miIs426 ? miView.text : miExpiredText, actions.qr);
    if (miView.badge === "offline") return present("offline", SF_ICONS.wifiSlash, miDownText, actions.retry);
    if (miView.badge === "degraded") return present("degraded", SF_ICONS.wifi, miDownText, miIs426 ? actions.qr : actions.retry);
    if (miView.badge === "connecting") {
      return present("syncing", SF_ICONS.arrowClockwise, tr(host, "正在连接{platform}…", "正在連線{platform}…", "Connecting to {platform}…", { platform: platformName(host) }), null);
    }
  }
  return present("online", SF_ICONS.checkmarkCircleFill, tr(host, "设备同步正常", "裝置同步正常", "Devices synced"), null);
}
const dotClass = (tone: ConnectionTone): string =>
  tone === "syncing" ? "is-syncing" : tone === "degraded" ? "is-degraded" : tone === "demo" ? "is-demo" : tone === "online" ? "is-online" : "is-offline";
/** The footer trigger and its detail card; rendered inside the footer so both themes keep one DOM shape. */
export function renderConnectionStatus(host: MenuMijiaWindowsApp, resolved?: ConnectionStatusPresentation): string {
  const status = resolved ?? resolveConnectionStatus(host);
  const label = host.escapeHtml(status.text);
  const title = host.escapeHtml(tr(host, "连接详情", "連線詳情", "Connection details"));
  // The trigger's accessible name carries the plain-language state before naming what the click opens;
  // a bare "Connection details" would hide the status from screen readers.
  const accessibleName = host.escapeHtml(`${status.text} · ${tr(host, "连接详情", "連線詳情", "Connection details")}`);
  const open = host.connectionDetailsOpen;
  const action = status.action
    ? `<button type="button" class="cc-footer-action" id="btn-connection-action" data-connection-action="${status.action.kind}">${host.escapeHtml(status.action.label)}</button>`
    : "";
  const sources = status.sources.length
    ? status.sources.map((source) => `<li class="cc-conn-source" data-connection-source="${source.id}"><span class="cc-conn-badge" data-connection-badge="${source.badge}" aria-label="${host.escapeHtml(tr3(...BADGE_LABEL[source.badge], undefined, prefOf(host)))}">${BADGE_ICON[source.badge]}</span><span class="cc-conn-name">${host.escapeHtml(source.name)}</span><span class="cc-conn-state">${host.escapeHtml(source.statusText)}</span></li>`).join("")
    : `<li class="cc-conn-source is-empty">${host.escapeHtml(tr(host, "还没连接家居平台", "還沒連線家居平台", "No smart home platform connected"))}</li>`;
  const identity = identityMigrationPresentation(host);
  const retryLabel = identity
    ? identity.retryLabel
    : tr(host, "重试连接", "重試連線", "Retry connection");
  const details = open
    ? `<div class="cc-conn-popover" id="cc-connection-details" data-connection-details role="dialog" aria-label="${title}">
        <div class="cc-conn-popover-header"><strong>${title}</strong><button type="button" class="cc-conn-close" data-close-connection-details aria-label="${host.escapeHtml(tr(host, "关闭连接详情", "關閉連線詳情", "Close connection details"))}" title="${host.escapeHtml(tr(host, "关闭连接详情", "關閉連線詳情", "Close connection details"))}">${SF_ICONS.xmark}</button></div>
        <ul class="cc-conn-sources">${sources}</ul>
        <div class="cc-conn-actions"><button type="button" class="cc-inline-pill" data-connection-retry>${host.escapeHtml(retryLabel)}</button><button type="button" class="cc-inline-pill" data-connection-settings>${host.escapeHtml(tr(host, "连接设置…", "連線設定…", "Connection settings…"))}</button></div>
      </div>`
    : "";
  return `<button type="button" class="cc-status-trigger" id="btn-connection-status" data-connection-status-trigger aria-expanded="${open}" aria-controls="cc-connection-details" aria-label="${accessibleName}" title="${label}"><span class="cc-status-dot ${dotClass(status.tone)}" aria-hidden="true"></span><span class="cc-status-icon" aria-hidden="true">${status.icon}</span><span class="cc-footer-label">${label}</span></button>${action}${details}`;
}

const CONNECTION_PART_SELECTOR = "#btn-connection-status, #btn-connection-action, #cc-connection-details";

/**
 * Keeps the mounted footer honest after a silent cloud refresh. Writing a legacy label straight into
 * `.cc-footer-label` reverted the plain-language copy and left the trigger, the recovery action and the detail
 * card disagreeing with each other, so the whole connection block is re-derived from `resolveConnectionStatus`.
 * Returns `false` when the caller must do a full render (a different structure, or the detail dialog is open).
 */
export function patchConnectionStatusFooter(host: MenuMijiaWindowsApp): boolean {
  const container = host.root.querySelector<HTMLElement>(".cc-footer-status");
  if (!container) return true;
  // The dialog holds keyboard focus and re-binds its own handlers on a full render: defer to that render.
  if (host.connectionDetailsOpen) return false;
  const status = resolveConnectionStatus(host);
  const template = host.root.ownerDocument.createElement("template");
  template.innerHTML = renderConnectionStatus(host, status).trim();
  const desired = Array.from(template.content.children);
  const current = Array.from(container.children).filter((el) => el.matches(CONNECTION_PART_SELECTOR));
  if (current.length !== desired.length) return false;
  if (!current.every((el, index) => hasMatchingDomShape(el, desired[index]!))) return false;
  // Morph instead of replace: the trigger and the dialog buttons keep their delegated click handlers.
  current.forEach((el, index) => morphMatchingDom(el, desired[index]!));
  // A longer warning needs the two-row footer, or the honest copy would be truncated instead of wrapped.
  container.closest<HTMLElement>(".cc-footer")?.classList.toggle("is-verbose-status", isVerboseConnectionFooter(status));
  return true;
}
