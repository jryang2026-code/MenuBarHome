import { tr3, type LanguagePreference } from "./i18n.js";

const JWT_PATTERN = /\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*)?/g;
const BEARER_OR_API_KEY_PATTERN =
  /\b(?:Bearer\s+[A-Za-z0-9._~+/=-]{8,}|sk-[A-Za-z0-9_-]{12,}|gh[pousr]_[A-Za-z0-9]{16,})\b/gi;
const URL_SCHEME_PATTERN = /\b(?:https?|wss?|rtsp|rtsps):\/\/[^\s)`"'>]+/gi;
const MAC_ADDRESS_PATTERN = /\b(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\b/g;
const EMAIL_PATTERN = /\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b/g;
const PRIVATE_OR_LAN_IPV4_PATTERN =
  /\b(?:10(?:\.\d{1,3}){3}|127(?:\.\d{1,3}){3}|169\.254(?:\.\d{1,3}){2}|192\.168(?:\.\d{1,3}){2}|172\.(?:1[6-9]|2\d|3[01])(?:\.\d{1,3}){2}|192\.0\.2\.\d{1,3}|198\.51\.100\.\d{1,3}|203\.0\.113\.\d{1,3})\b/g;
const ANY_IPV4_PATTERN = /\b(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?:\.(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}\b/g;
const PRIVATE_IPV6_PATTERN = /\b(?:fe80|fc[0-9a-f]{2}|fd[0-9a-f]{2}):[0-9a-f:]+/gi;
const MI_ACCOUNT_ID_PATTERN = /\bmi:[a-z0-9_-]+:[0-9a-f]{8,}\b/gi;
const MIOT_DID_PREFIX_PATTERN =
  /\b(?:miot(?:-action)?:[^\s)`"'>]+|blt\.[A-Za-z0-9._-]+|group\.\d{4,})\b/gi;
const LONG_NUMERIC_ID_PATTERN = /\b\d{6,}(?:\.s\d+)?\b/g;
const LONG_OPAQUE_TOKEN_PATTERN = /\b[A-Za-z0-9+/=_-]{32,}\b/g;
const SECRET_KV_PATTERN =
  /\b(?:serviceToken|ssecurity|passToken|haToken|bridgeToken|access_token|authorization)\s*[:=]\s*[^\s,;)"']+/gi;

/** Reuses the existing redaction logic verbatim from the removed diagnosticsAndScanner module. */
export function redactSensitiveText(raw: string, extraForbiddenLiterals: readonly string[] = []): string {
  let out = raw;
  for (const literal of extraForbiddenLiterals) {
    const trimmed = literal.trim();
    if (trimmed.length >= 2) out = out.split(trimmed).join("[redacted]");
  }
  return out
    .replace(SECRET_KV_PATTERN, "[redacted-secret]")
    .replace(JWT_PATTERN, "[redacted-jwt]")
    .replace(BEARER_OR_API_KEY_PATTERN, "[redacted-token]")
    .replace(URL_SCHEME_PATTERN, "[redacted-url]")
    .replace(MAC_ADDRESS_PATTERN, "[redacted-mac]")
    .replace(EMAIL_PATTERN, "[redacted-email]")
    .replace(PRIVATE_OR_LAN_IPV4_PATTERN, "[redacted-ip]")
    .replace(ANY_IPV4_PATTERN, "[redacted-ip]")
    .replace(PRIVATE_IPV6_PATTERN, "[redacted-ip]")
    .replace(MI_ACCOUNT_ID_PATTERN, "[redacted-account]")
    .replace(MIOT_DID_PREFIX_PATTERN, "[redacted-did]")
    .replace(LONG_NUMERIC_ID_PATTERN, "[redacted-id]")
    .replace(LONG_OPAQUE_TOKEN_PATTERN, (candidate) => (candidate.includes(".") ? candidate : "[redacted-token]"));
}

export interface DiagnosticsConnectionEntry { readonly type: string; readonly state: string; }
export interface DiagnosticsSourceCount { readonly source: string; readonly total: number; readonly online: number; }
export interface DiagnosticsSummaryInput {
  readonly appVersion: string;
  readonly osVersion: string;
  readonly connections: readonly DiagnosticsConnectionEntry[];
  readonly deviceCounts: readonly DiagnosticsSourceCount[];
  readonly lastSyncErrors: readonly string[];
  readonly forbiddenLiterals?: readonly string[];
  readonly languagePreference?: LanguagePreference;
}

export function renderDiagnosticsSummary(input: DiagnosticsSummaryInput): string {
  const pref = input.languagePreference;
  const forbidden = input.forbiddenLiterals ?? [];
  const clean = (v: string) => redactSensitiveText(v.trim(), forbidden);
  const conns = input.connections.length === 0
    ? tr3("未配置", "未設定", "Not configured", undefined, pref)
    : input.connections.map((c) => `${clean(c.type)} (${clean(c.state)})`).join(", ");
  const devs = input.deviceCounts.length === 0
    ? "0"
    : input.deviceCounts
        .map((d) => `${clean(d.source)}: ${d.total} (${tr3("在线", "在線", "online", undefined, pref)} ${d.online})`)
        .join(", ");
  const errors = input.lastSyncErrors.map(clean).filter((s) => s.length > 0);
  return [
    `MenuBarHome ${tr3("诊断信息", "診斷資訊", "Diagnostics", undefined, pref)}`,
    `${tr3("版本", "版本", "Version", undefined, pref)}: ${clean(input.appVersion)}`,
    `${tr3("系统", "系統", "OS", undefined, pref)}: ${clean(input.osVersion)}`,
    `${tr3("连接", "連線", "Connections", undefined, pref)}: ${conns}`,
    `${tr3("设备", "裝置", "Devices", undefined, pref)}: ${devs}`,
    `${tr3("最近同步错误", "最近同步錯誤", "Last sync errors", undefined, pref)}: ${errors.length > 0 ? errors.join(" | ") : tr3("无", "無", "none", undefined, pref)}`,
  ].join("\n");
}

/** Tiny in-memory ring of recent redacted sync errors (zero persistence; nothing leaves the machine). */
class SyncErrorRing {
  private entries: string[] = [];
  record(input: {
    readonly error?: unknown;
    readonly summary?: string;
    readonly category?: string;
    readonly statusCode?: number | null;
    readonly forbiddenLiterals?: readonly string[];
  }): void {
    const raw = input.summary ?? (input.error instanceof Error ? input.error.message : input.error !== undefined ? String(input.error) : "");
    const clean = redactSensitiveText(raw.trim(), input.forbiddenLiterals ?? []).slice(0, 160);
    if (!clean) return;
    if (this.entries[this.entries.length - 1] === clean) return;
    this.entries.push(clean);
    if (this.entries.length > 5) this.entries.splice(0, this.entries.length - 5);
  }
  recent(): readonly string[] { return [...this.entries]; }
  count(): number { return this.entries.length; }
  clear(): void { this.entries = []; }
}

export const appDiagnosticsLog = new SyncErrorRing();
