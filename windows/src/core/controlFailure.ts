import { isHaBlockedRequestError } from "./haTransportGate.js";
import { t, type LanguagePreference } from "./i18n.js";
import { controlTargetRejectionMessage, isCapabilityGateError } from "./miAccountControl.js";
import { isCloudRateLimitError } from "./miCloud/client.js";
import { MiCloudError } from "./miCloud/session.js";
import { trText } from "./quickActions.js";

/**
 * MIoT per-item error code for "device offline" (`ControlFailure.deviceOfflineMiotCode` on macOS).
 * Other negative per-item MIoT codes represent device/gateway rejections rather than offline state.
 */
export const MIOT_DEVICE_OFFLINE_CODE = -704042011;

type ClassifiedControlFailure =
  | { readonly kind: "cancelled"; readonly isCancellation: true }
  | { readonly kind: "deviceOffline"; readonly isCancellation: false }
  | { readonly kind: "rateLimited"; readonly isCancellation: false }
  | { readonly kind: "sessionExpired"; readonly isCancellation: false }
  | { readonly kind: "loginRefused"; readonly isCancellation: false }
  | { readonly kind: "signedOut"; readonly isCancellation: false }
  | { readonly kind: "tokenRejected"; readonly isCancellation: false }
  | { readonly kind: "deviceRejected"; readonly code: number; readonly isCancellation: false }
  | { readonly kind: "network"; readonly isCancellation: false };

interface ClassifyControlFailureOptions {
  /** Last known online state of the target device; mirrors `ControlFailure.swift` `isDeviceOnline`. */
  readonly isDeviceOnline?: boolean;
}

interface ControlFailureFormatOptions extends ClassifyControlFailureOptions {
  readonly deviceName?: string;
  readonly adjustment?: boolean;
  /** Returned when the failure does not fit any structured bucket (e.g. generic HTTP 500). */
  readonly fallback?: string;
  readonly languagePreference?: LanguagePreference;
}

interface ExtractedErrorShape {
  readonly name: string;
  readonly message: string;
  readonly code: number | string | null;
  readonly status: number | null;
}

function extractErrorShape(error: unknown): ExtractedErrorShape {
  if (typeof error === "string") {
    return { name: "", message: error.trim(), code: null, status: null };
  }
  if (!error || typeof error !== "object") {
    return { name: "", message: error == null ? "" : String(error), code: null, status: null };
  }
  const rec = error as Record<string, unknown>;
  const name = typeof rec["name"] === "string" ? rec["name"].trim() : "";
  const message =
    typeof rec["message"] === "string"
      ? rec["message"].trim()
      : error instanceof Error
        ? error.message.trim()
        : "";
  const rawCode = rec["code"];
  const code =
    typeof rawCode === "number" && Number.isFinite(rawCode)
      ? Math.trunc(rawCode)
      : typeof rawCode === "string" && rawCode.trim() !== ""
        ? rawCode.trim()
        : null;
  const rawStatus = rec["status"] ?? rec["statusCode"] ?? rec["httpStatus"];
  const status =
    typeof rawStatus === "number" && Number.isFinite(rawStatus)
      ? Math.trunc(rawStatus)
      : null;
  return { name, message, code, status };
}

/**
 * Returns `true` when an error comes from an aborted/preempted slider debounce or cancelled task,
 * which callers must silently ignore without surfacing an error banner (`ControlFailure.isCancellation`).
 */
export function isCancellationError(error: unknown): boolean {
  if (error == null) return false;
  const { name, message, code } = extractErrorShape(error);
  if (name === "AbortError" || name === "CancellationError") return true;
  if (code === "ABORT_ERR" || code === "ERR_CANCELED" || code === -999) return true;
  // DOMException.ABORT_ERR === 20 in browser / JSDOM environments.
  if (code === 20 && (name.toLowerCase().includes("abort") || /abort/i.test(message))) {
    return true;
  }
  if (!message) return false;
  const lower = message.toLowerCase();
  if (
    /\baborterror\b/.test(lower) ||
    /\baborted\b/.test(lower) ||
    /\bcancell?ed\b/.test(lower) ||
    lower.includes("the operation was aborted") ||
    lower.includes("signal is aborted") ||
    message.includes("请求已取消") ||
    message.includes("操作已取消")
  ) {
    return true;
  }
  return false;
}

function neverLeftClient(shape: ExtractedErrorShape): boolean {
  if (shape.code === "CAPABILITY_GATE_REJECTED" || shape.code === "HA_CONNECTION_DISABLED") {
    return true;
  }
  const lower = shape.message.toLowerCase();
  return (
    lower.includes("invalid url") ||
    lower.includes("backend not configured") ||
    lower.includes("backendnotconfigured") ||
    lower.includes("unsupported miot") ||
    shape.message.includes("未配置连接地址") ||
    shape.message.includes("地址格式无效") ||
    shape.message.includes("不支持此控制项")
  );
}

function classifyHttpStatus(
  status: number,
  authKind: "sessionExpired" | "tokenRejected",
): ClassifiedControlFailure | null {
  switch (adapterErrorCodeForHttpStatus(status)) {
    case "authExpired":
      return { kind: authKind, isCancellation: false };
    case "rateLimited":
      return { kind: "rateLimited", isCancellation: false };
    case "unreachable":
      return { kind: "network", isCancellation: false };
    default:
      return null;
  }
}

function parseHttpStatusFromMessage(message: string): number | null {
  const match =
    message.match(/\bHTTP\s+(\d{3})\b/i) ??
    message.match(/\bstatus(?:\s+code)?\s*[:=]?\s*(\d{3})\b/i);
  if (!match?.[1]) return null;
  const parsed = Number.parseInt(match[1], 10);
  return Number.isFinite(parsed) ? parsed : null;
}

const hasAny = (text: string, tokens: readonly string[]): boolean => tokens.some((tok) => text.includes(tok));

const NETWORK_ERR_CODES = new Set([
  "ETIMEDOUT", "ESOCKETTIMEDOUT", "ECONNREFUSED", "ECONNRESET", "ENOTFOUND",
  "EHOSTUNREACH", "ENETUNREACH", "ECONNABORTED", "EAI_AGAIN", "UND_ERR_CONNECT_TIMEOUT",
]);
const RATE_LIMIT_LOWER = ["too many requests", "rate limit", "rate_limit", "ratelimit"];
const RATE_LIMIT_RAW = ["请求过于频繁", "请求太频繁", "請求過於頻繁", "請求太頻繁", "限流"];
const SIGNED_OUT_LOWER = ["notlogged", "not logged in", "not signed in", "sign in to mi home"];
const SIGNED_OUT_RAW = ["未登录米家", "请先扫码登录米家", "未登入米家", "請先掃碼登入米家"];
const SESSION_EXPIRED_LOWER = ["sessionexpired", "session expired", "servicetoken_expired", "token expired", "mi cloud command failed (2)", "mi cloud command failed (3)"];
const SESSION_EXPIRED_RAW = ["米家登录已过期", "登录已过期", "米家云指令失败 (2)", "米家云指令失败 (3)", "米家登入已過期", "登入已過期", "米家雲指令失敗 (2)", "米家雲指令失敗 (3)"];
const TOKEN_REJECTED_LOWER = ["unauthorized", "forbidden", "invalid_token", "invalid access token", "token rejected", "authentication rejected", "auth err"];
const TOKEN_REJECTED_RAW = ["访问令牌无效", "令牌已失效", "令牌无效", "存取權杖無效", "訪問令牌無效", "權杖已失效", "權杖無效"];
const OFFLINE_RAW = ["设备未响应或离线", "设备离线", "当前离线", "裝置未響應或離線", "裝置離線", "目前離線"];
const NETWORK_LOWER = ["timeout", "timed out", "etimedout", "econnrefused", "econnreset", "enotfound", "ehostunreach", "enetunreach", "econnaborted", "connection refused", "socket hang up", "failed to fetch", "fetch failed", "networkerror", "network error"];
const NETWORK_RAW = ["网络超时", "网络连接超时", "网络异常", "网络不可达", "连接超时", "網路逾時", "網路連線逾時", "網路異常", "網路不可達", "連線逾時", "網絡超時"];

function classifyRawError(error: unknown, shape: ExtractedErrorShape): ClassifiedControlFailure | null {
  if (isCancellationError(error)) return { kind: "cancelled", isCancellation: true };

  if (error instanceof MiCloudError) {
    if (isCloudRateLimitError(error)) return { kind: "rateLimited", isCancellation: false };
    switch (error.kind) {
      case "notLoggedIn": return { kind: "signedOut", isCancellation: false };
      case "sessionExpired": return { kind: "sessionExpired", isCancellation: false };
      case "http":
        if (error.code === 426) return { kind: "loginRefused", isCancellation: false };
        if (typeof error.code === "number") return classifyHttpStatus(error.code, "sessionExpired");
        break;
      case "api":
        if (error.code === 2 || error.code === 3) return { kind: "sessionExpired", isCancellation: false };
        if (typeof error.code === "number" && error.code < 0) {
          return error.code === MIOT_DEVICE_OFFLINE_CODE
            ? { kind: "deviceOffline", isCancellation: false }
            : { kind: "deviceRejected", code: error.code, isCancellation: false };
        }
        return null;
      case "badResponse":
        return null;
    }
  }

  if (typeof shape.code === "number") {
    if (shape.code === MIOT_DEVICE_OFFLINE_CODE) return { kind: "deviceOffline", isCancellation: false };
    if (shape.code === 2 || shape.code === 3) return { kind: "sessionExpired", isCancellation: false };
    if (shape.code < 0) return { kind: "deviceRejected", code: shape.code, isCancellation: false };
  }

  if (typeof shape.code === "string" && NETWORK_ERR_CODES.has(shape.code.toUpperCase())) {
    return { kind: "network", isCancellation: false };
  }

  const msg = shape.message;
  const lower = msg.toLowerCase();
  const isMijiaContext =
    error instanceof MiCloudError ||
    hasAny(lower, ["mi cloud", "micloud", "mi home", "xiaomi", "miot"]) ||
    msg.includes("米家");

  for (const code of [shape.status, parseHttpStatusFromMessage(msg)]) {
    if (code === null) continue;
    if (code === 426 && isMijiaContext) return { kind: "loginRefused", isCancellation: false };
    const classified = classifyHttpStatus(code, isMijiaContext ? "sessionExpired" : "tokenRejected");
    if (classified) return classified;
  }

  if (!msg) return null;

  if (/\b429\b/.test(lower) || hasAny(lower, RATE_LIMIT_LOWER) || hasAny(msg, RATE_LIMIT_RAW)) {
    return { kind: "rateLimited", isCancellation: false };
  }
  if (hasAny(lower, SIGNED_OUT_LOWER) || hasAny(msg, SIGNED_OUT_RAW)) {
    return { kind: "signedOut", isCancellation: false };
  }
  if (/\bcode\s*[:=]?\s*[23]\b/.test(lower) || hasAny(lower, SESSION_EXPIRED_LOWER) || hasAny(msg, SESSION_EXPIRED_RAW)) {
    return { kind: "sessionExpired", isCancellation: false };
  }
  if (/\b(?:401|403)\b/.test(lower) || hasAny(lower, TOKEN_REJECTED_LOWER) || hasAny(msg, TOKEN_REJECTED_RAW)) {
    return { kind: isMijiaContext ? "sessionExpired" : "tokenRejected", isCancellation: false };
  }
  if (msg.includes(String(MIOT_DEVICE_OFFLINE_CODE)) || /\b(?:offline|unavailable)\b/.test(lower) || hasAny(msg, OFFLINE_RAW)) {
    return { kind: "deviceOffline", isCancellation: false };
  }

  const negMijiaMatch =
    msg.match(/米家(?:错误码|云指令失败|錯誤碼|雲指令失敗)\s*\(?(-[1-9]\d*)\)?/) ??
    msg.match(/\bmi\s+cloud\s+command\s+failed\s*\((-[1-9]\d*)\)/i) ??
    msg.match(/\bmiot\s+error\s+(-[1-9]\d*)\b/i);
  if (negMijiaMatch?.[1]) {
    const negCode = Number.parseInt(negMijiaMatch[1], 10);
    if (Number.isFinite(negCode) && negCode < 0) {
      return negCode === MIOT_DEVICE_OFFLINE_CODE
        ? { kind: "deviceOffline", isCancellation: false }
        : { kind: "deviceRejected", code: negCode, isCancellation: false };
    }
  }

  if (/\b(?:network|unreachable)\b/.test(lower) || hasAny(lower, NETWORK_LOWER) || hasAny(msg, NETWORK_RAW)) {
    return { kind: "network", isCancellation: false };
  }

  return null;
}

/**
 * Classifies a raw control failure into an actionable bucket (`ControlFailure.swift` parity).
 * Account-wide verdicts (`sessionExpired`, `signedOut`, `tokenRejected`, `rateLimited`) win even if
 * the device was marked offline; otherwise an offline device overrides generic transport/device errors.
 */
export function classifyControlFailure(
  error: unknown,
  options: ClassifyControlFailureOptions = {},
): ClassifiedControlFailure | null {
  const shape = extractErrorShape(error);
  const direct = classifyRawError(error, shape);
  if (direct?.isCancellation) {
    return direct;
  }
  if (
    direct &&
    (direct.kind === "sessionExpired" ||
      direct.kind === "loginRefused" ||
      direct.kind === "signedOut" ||
      direct.kind === "tokenRejected" ||
      direct.kind === "rateLimited")
  ) {
    return direct;
  }
  if (options.isDeviceOnline === false && !neverLeftClient(shape)) {
    return { kind: "deviceOffline", isCancellation: false };
  }
  return direct;
}

export type AdapterErrorCode =
  | "authExpired"
  | "unreachable"
  | "rateLimited"
  | "unsupported"
  | "deviceOffline"
  | "unknown";

function adapterErrorCodeForHttpStatus(status: number | null): AdapterErrorCode {
  switch (status) {
    case 401:
    case 403:
      return "authExpired";
    case 408:
    case 502:
    case 503:
    case 504:
      return "unreachable";
    case 429:
      return "rateLimited";
    case 501:
      return "unsupported";
    default:
      return "unknown";
  }
}

export function adapterErrorCode(error: unknown): AdapterErrorCode {
  const shape = extractErrorShape(error);
  const { message, status } = shape;
  const httpStatus = error instanceof MiCloudError && error.kind === "http"
    ? error.code ?? null
    : status ?? parseHttpStatusFromMessage(message);
  if (
    adapterErrorCodeForHttpStatus(httpStatus) === "unsupported" ||
    message.startsWith("Unsupported ") ||
    message === "Scenes are not Miot device properties" ||
    message === "setMiotProperty is a Xiaomi-only command"
  ) {
    return "unsupported";
  }
  // The native HA bridge rejects with strings. Keep its diagnostics intact.
  if (/^Home Assistant (?:connection failed\b|disconnected$|send failed$)/.test(message)) {
    return "unreachable";
  }
  switch (classifyRawError(error, shape)?.kind) {
    case "sessionExpired":
    case "signedOut":
    case "tokenRejected":
      return "authExpired";
    case "network":
      return "unreachable";
    case "rateLimited":
      return "rateLimited";
    case "deviceOffline":
      return "deviceOffline";
    default:
      return "unknown";
  }
}

function controlFailureVerb(deviceName: string, adjustment = false): string {
  const trimmed = deviceName.trim();
  if (!trimmed) {
    return adjustment
      ? trText("调节未生效", "Adjustment failed")
      : trText("操作未生效", "Action failed");
  }
  return adjustment
    ? trText("{name} 调节未生效", "{name} adjustment failed", { name: trimmed })
    : trText("{name} 操作未生效", "{name} action failed", { name: trimmed });
}

function formatControlFailureReason(
  failure: Exclude<ClassifiedControlFailure, { readonly kind: "cancelled" }>,
): string {
  switch (failure.kind) {
    case "deviceOffline":
      return trText(
        "设备当前离线，请等它重新上线后再试",
        "device is currently offline, try again when it reconnects",
      );
    case "rateLimited":
      return trText(
        "请求过于频繁，请稍后再试",
        "too many requests, please try again shortly",
      );
    case "sessionExpired":
      return trText(
        "登录已过期，请前往设置重新连接",
        "sign-in has expired, reconnect in Settings",
      );
    case "loginRefused":
      return t("米家云拒绝了当前登录 (HTTP 426)，请重新扫码登录");
    case "signedOut":
      return trText(
        "未登录米家，请前往设置重新连接",
        "not signed in to Xiaomi Home, sign in from Settings",
      );
    case "tokenRejected":
      return trText(
        "登录状态或访问令牌已失效，请前往设置重新连接",
        "sign-in or access token is invalid, reconnect in Settings",
      );
    case "deviceRejected":
      return trText(
        "设备拒绝了这次操作（米家错误码 {code}）",
        "the device rejected this command (Mijia error code {code})",
        { code: failure.code },
      );
    case "network":
      return trText(
        "网络连接超时或不可达，请检查网络后重试",
        "network connection timed out or is unreachable, check the connection and try again",
      );
  }
}

/**
 * Formats a user-facing bilingual control failure message, or returns `null` when the error is a
 * preemption/debounce cancellation (`isCancellation === true`) so the caller stays silent.
 */
export function controlFailureUserMessage(
  error: unknown,
  options: ControlFailureFormatOptions = {},
): string | null {
  const pref =
    options.languagePreference && options.languagePreference !== "system"
      ? options.languagePreference
      : undefined;
  if (isCapabilityGateError(error)) {
    return controlTargetRejectionMessage(error.reason, pref);
  }
  if (isHaBlockedRequestError(error)) {
    return controlTargetRejectionMessage(
      { code: "connectionScopeDisabled", connection: "home-assistant", scope: error.scope },
      pref,
    );
  }
  const failure = classifyControlFailure(error, options);
  if (failure?.isCancellation) {
    return null;
  }
  const deviceName = options.deviceName?.trim() ?? "";
  const adjustment = options.adjustment === true;
  if (!failure) {
    if (options.fallback !== undefined && options.fallback.trim() !== "") {
      return options.fallback;
    }
    return controlFailureVerb(deviceName, adjustment);
  }
  const reason = formatControlFailureReason(failure);
  if (!deviceName) {
    return reason.charAt(0).toUpperCase() + reason.slice(1);
  }
  return trText("{verb}：{reason}", "{verb}: {reason}", {
    verb: controlFailureVerb(deviceName, adjustment),
    reason,
  });
}
