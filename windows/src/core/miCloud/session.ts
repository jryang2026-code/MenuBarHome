

import { t } from "../i18n.js";

export interface HttpRequest {
  readonly url: string;
  readonly method?: "GET" | "POST";
  readonly headers?: Readonly<Record<string, string>>;
  readonly body?: string;
  readonly followRedirects?: boolean;
  readonly timeoutMs?: number;
  readonly signal?: AbortSignal;
  readonly haConnection?: { readonly baseUrl: string; readonly generation: number; readonly signal: AbortSignal };
}

export interface HttpResponse {
  readonly status: number;
  readonly headers: Readonly<Record<string, string>>;
  readonly body: string;
}

export type HttpTransport = (req: HttpRequest) => Promise<HttpResponse>;

export interface QRLoginTicket {
  readonly qrImageURL: string;
  readonly loginURL: string;
  readonly longPollURL: string;
  readonly timeout: number;
}

export interface MiSession {
  readonly userId: string;
  readonly cUserId: string;
  readonly ssecurity: string;
  readonly serviceToken: string;
  readonly passToken: string;
  readonly region: string;
  /** Optional Unix timestamp (ms) extracted from the login `serviceToken` cookie (#181). */
  readonly expiresAt?: number;
}

export type MiSessionExpiryState =
  | { readonly kind: "valid" }
  | { readonly kind: "expiringSoon"; readonly expiresAtMs: number }
  | { readonly kind: "expired" };

/** Lead time before declared cookie expiry where the 3-day warning surfaces (`MiSessionExpiry.swift`). */
export const MI_SESSION_WARNING_LEAD_MS = 3 * 24 * 60 * 60 * 1000;

/** An undated session (`expiresAt === undefined`) never warns and never expires on a guess (#181). */
export function miSessionExpiryState(
  session: MiSession | null | undefined,
  nowMs = Date.now(),
  warningLeadMs = MI_SESSION_WARNING_LEAD_MS,
): MiSessionExpiryState {
  if (!session || typeof session.expiresAt !== "number" || !Number.isFinite(session.expiresAt)) {
    return { kind: "valid" };
  }
  if (nowMs >= session.expiresAt) return { kind: "expired" };
  if (session.expiresAt - nowMs <= warningLeadMs) {
    return { kind: "expiringSoon", expiresAtMs: session.expiresAt };
  }
  return { kind: "valid" };
}

export function maskedMiUserId(userId: string): string {
  if (userId.length <= 4) return "*".repeat(userId.length);
  return `${userId.slice(0, 2)}****${userId.slice(-2)}`;
}

export interface MiCloudRegionOption {
  /** Xiaomi cloud region code, used as the API subdomain (`<code>.api.io.mi.com`). */
  readonly code: string;
  /** Label shown in the region dropdown. */
  readonly label: string;
}

/**
 * Xiaomi cloud regions offered by both apps (#37). Order and membership are shared with
 * macOS: Tests/Fixtures/region_golden.json is the single source of truth and both ends'
 * tests assert against it (macOS `MiCloudRegion.allCases`, Windows `MI_CLOUD_REGIONS`).
 */
export const MI_CLOUD_REGIONS: ReadonlyArray<MiCloudRegionOption> = [
  { code: "cn", get label() { return t("中国大陆 (cn)"); } },
  { code: "de", get label() { return t("欧洲 (de)"); } },
  { code: "i2", get label() { return t("印度 (i2)"); } },
  { code: "ru", get label() { return t("俄罗斯 (ru)"); } },
  { code: "sg", get label() { return t("新加坡 / 国际 (sg)"); } },
  { code: "us", get label() { return t("美区 (us)"); } },
];

/** Falls back to China Mainland for unknown/missing values coming from older settings. */
export function normalizeMiCloudRegion(raw: unknown): string {
  if (typeof raw !== "string") return "cn";
  const code = raw.trim().toLowerCase();
  return MI_CLOUD_REGIONS.some((region) => region.code === code) ? code : "cn";
}

export function miCloudRegionLabel(code: string): string {
  const normalized = normalizeMiCloudRegion(code);
  return MI_CLOUD_REGIONS.find((region) => region.code === normalized)?.label ?? normalized;
}

export function miApiBaseURL(region = "cn"): string {
  const r = region.trim().toLowerCase();
  return r === "" || r === "cn" ? "https://api.io.mi.com/app" : `https://${r}.api.io.mi.com/app`;
}

export class MiCloudError extends Error {
  readonly kind: "notLoggedIn" | "sessionExpired" | "http" | "api" | "badResponse";
  readonly code?: number;

  constructor(
    kind: "notLoggedIn" | "sessionExpired" | "http" | "api" | "badResponse",
    message: string,
    code?: number
  ) {
    super(message);
    this.kind = kind;
    this.code = code;
  }
}

export function stripStartPrefix(raw: string): string {
  const trimmed = raw.trim();
  const marker = "&&&START&&&";
  const idx = trimmed.indexOf(marker);
  return idx >= 0 ? trimmed.slice(idx + marker.length).trim() : trimmed;
}

export function parseJsonObject(raw: string): Record<string, unknown> | null {
  const stripped = stripStartPrefix(raw);
  if (stripped.length === 0 || stripped[0] !== "{") return null;
  try {
    const parsed: unknown = JSON.parse(stripped);
    if (parsed !== null && typeof parsed === "object" && !Array.isArray(parsed)) {
      return parsed as Record<string, unknown>;
    }
    return null;
  } catch {
    return null;
  }
}

const INT64_MIN = -9223372036854775808;
const INT64_UPPER_EXCLUSIVE = 9223372036854775808;

export function asIdString(v: unknown): string | null {
  if (typeof v === "string" && v.length > 0) return v;
  if (typeof v === "number" && Number.isFinite(v)) {
    const truncated = Math.trunc(v);
    if (truncated >= INT64_MIN && truncated < INT64_UPPER_EXCLUSIVE) {
      return BigInt(Object.is(truncated, -0) ? 0 : truncated).toString();
    }
  }
  return null;
}
