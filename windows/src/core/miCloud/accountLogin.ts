import { t } from "../i18n.js";
import { MiCloudCrypto } from "../miCloudCrypto.js";
import {
  asIdString,
  MiCloudError,
  parseJsonObject,
  type HttpTransport,
  type MiSession,
  type QRLoginTicket,
} from "./session.js";

export class MiAccountLogin {
  private readonly transport: HttpTransport;
  private readonly region: string;

  constructor(transport: HttpTransport, region = "cn") {
    this.transport = transport;
    this.region = region;
  }

  async start(nowMs = Date.now()): Promise<QRLoginTicket> {
    const query = MiCloudCrypto.formURLEncode([
      ["_qrsize", "480"],
      ["qs", "%3Fsid%3Dxiaomiio%26_json%3Dtrue"],
      ["callback", "https://sts.api.io.mi.com/sts"],
      ["_hasLogo", "false"],
      ["sid", "xiaomiio"],
      ["serviceParam", ""],
      ["_locale", "zh_CN"],
      ["_dc", String(nowMs)],
    ]);
    const resp = await this.transport({
      url: `https://account.xiaomi.com/longPolling/loginUrl?${query}`,
      method: "GET",
    });
    if (resp.status !== 200) {
      throw new MiCloudError("http", t("小米账号服务返回 HTTP {status}", { status: resp.status }), resp.status);
    }
    return MiAccountLogin.parseTicket(resp.body);
  }

  static parseTicket(body: string): QRLoginTicket {
    const json = parseJsonObject(body);
    if (!json) throw new MiCloudError("badResponse", t("小米账号服务响应非 JSON"));
    const qr = typeof json["qr"] === "string" ? json["qr"] : null;
    const loginUrl = typeof json["loginUrl"] === "string" ? json["loginUrl"] : null;
    const lp = typeof json["lp"] === "string" ? json["lp"] : null;
    if (!qr || !loginUrl || !lp) {
      const code = asIdString(json["code"]) ?? "?";
      throw new MiCloudError("badResponse", t("缺少二维码字段 (code {code})", { code }));
    }
    const timeoutRaw = json["timeout"];
    const timeout =
      typeof timeoutRaw === "number"
        ? timeoutRaw
        : typeof timeoutRaw === "string"
          ? Number(timeoutRaw) || 300
          : 300;
    return { qrImageURL: qr, loginURL: loginUrl, longPollURL: lp, timeout };
  }

  static parseScanResult(body: string): {
    userId: string;
    cUserId: string;
    ssecurity: string;
    passToken: string;
    location: string;
  } {
    const json = parseJsonObject(body);
    if (!json) throw new MiCloudError("badResponse", t("扫码结果非 JSON"));
    const userId = asIdString(json["userId"]);
    const ssecurity = typeof json["ssecurity"] === "string" ? json["ssecurity"] : null;
    const location = typeof json["location"] === "string" ? json["location"] : null;
    if (!userId || !ssecurity || !location) {
      const code = asIdString(json["code"]) ?? "?";
      throw new MiCloudError("badResponse", t("扫码结果缺少字段 (code {code})", { code }));
    }
    return {
      userId,
      cUserId: asIdString(json["cUserId"]) ?? "",
      ssecurity,
      passToken: typeof json["passToken"] === "string" ? json["passToken"] : "",
      location,
    };
  }

  async waitForScan(
    ticket: QRLoginTicket,
    signal?: AbortSignal,
    deadline = Date.now() + ticket.timeout * 1000,
  ): Promise<MiSession> {
    let scanned: ReturnType<typeof MiAccountLogin.parseScanResult> | null = null;
    while (!scanned) {
      if (signal?.aborted) throw new Error("Cancelled");
      const remainingMs = deadline - Date.now();
      if (remainingMs <= 0) {
        throw new MiCloudError("badResponse", t("二维码已过期，请重新获取"));
      }
      try {
        const resp = await this.transport({
          url: ticket.longPollURL,
          method: "GET",
          timeoutMs: Math.min(15_000, remainingMs),
        });
        signal?.throwIfAborted();
        if (Date.now() >= deadline) continue;
        if (resp.status === 200 && resp.body.trim().length > 0) {
          scanned = MiAccountLogin.parseScanResult(resp.body);
        } else {
          await new Promise((r) => setTimeout(r, 800));
        }
      } catch (err) {
        const msg = err instanceof Error ? err.message.toLowerCase() : String(err).toLowerCase();
        if (msg.includes("timeout") || msg.includes("timed out")) {
          continue;
        }
        throw err;
      }
    }

    signal?.throwIfAborted();
    const cookie = await this.fetchServiceToken(scanned.location, signal);
    signal?.throwIfAborted();
    return {
      userId: scanned.userId,
      cUserId: scanned.cUserId,
      ssecurity: scanned.ssecurity,
      serviceToken: cookie.token,
      passToken: scanned.passToken,
      // The login response's `location` proves the account's data centre; a hand-picked region
      // would keep sending a cross-region session to an API that rejects it (#9).
      region: regionCodeFromLoginLocation(scanned.location) ?? this.region,
      ...(cookie.expiresAt !== undefined ? { expiresAt: cookie.expiresAt } : {}),
    };
  }

  /**
   * Extracts `serviceToken` and its declared expiry from `Set-Cookie` headers (`MiAccountLogin.swift`).
   * Per RFC 6265 §4.1.2.2, `Max-Age` (seconds) takes precedence over `Expires`.
   * Also supports `native_http`'s `; `-flattened header representation (`userId=1; Path=/; serviceToken=tok; Path=/`).
   */
  static parseServiceTokenCookie(
    headers: Readonly<Record<string, string>>,
    nowMs = Date.now(),
  ): { token: string; expiresAt?: number } | null {
    const rawHeaders: string[] = [];
    for (const [key, value] of Object.entries(headers)) {
      if (key.toLowerCase() !== "set-cookie" || !value) continue;
      const separated = value.replace(/,\s*(?=[^;,=\s]+=)/g, "\n");
      rawHeaders.push(...separated.split("\n"));
    }
    for (const header of rawHeaders) {
      const parts = header
        .split(";")
        .map((part) => part.trim())
        .filter((part) => part.length > 0);
      for (let i = 0; i < parts.length; i += 1) {
        const part = parts[i]!;
        const eq = part.indexOf("=");
        if (eq < 0) continue;
        const cookieName = part.slice(0, eq).trim();
        const cookieValue = part.slice(eq + 1).trim();
        if (cookieName !== "serviceToken" || cookieValue.length === 0) continue;

        let maxAgeSeconds: number | undefined;
        let expiresMs: number | undefined;
        for (let j = i + 1; j < parts.length; j += 1) {
          const attr = parts[j]!;
          const attrEq = attr.indexOf("=");
          if (attrEq < 0) continue;
          const attrName = attr.slice(0, attrEq).trim().toLowerCase();
          if (!COOKIE_ATTR_NAMES.has(attrName)) {
            // Next cookie in a `; `-flattened `Set-Cookie` header (`native_http`).
            break;
          }
          const attrVal = attr.slice(attrEq + 1).trim();
          if (attrName === "max-age" && /^[-+]?\d+$/.test(attrVal)) {
            const parsed = Number.parseInt(attrVal, 10);
            if (Number.isFinite(parsed)) maxAgeSeconds = parsed;
          } else if (attrName === "expires") {
            const parsedDate = parseHttpCookieDate(attrVal);
            if (parsedDate !== null) expiresMs = parsedDate;
          }
        }
        if (maxAgeSeconds !== undefined) {
          return {
            token: cookieValue,
            expiresAt: maxAgeSeconds <= 0 ? nowMs : nowMs + maxAgeSeconds * 1000,
          };
        }
        return expiresMs !== undefined ? { token: cookieValue, expiresAt: expiresMs } : { token: cookieValue };
      }
    }
    return null;
  }

  static isTrustedXiaomiLoginRedirect(rawUrl: string): boolean {
    return isTrustedXiaomiLoginRedirect(rawUrl);
  }

  private async fetchServiceToken(initialLocation: string, signal?: AbortSignal): Promise<{ token: string; expiresAt?: number }> {
    if (!isTrustedXiaomiLoginRedirect(initialLocation)) {
      throw new MiCloudError("badResponse", t("非小米登录跳转地址"));
    }
    let url = initialLocation;
    for (let i = 0; i < 5; i++) {
      signal?.throwIfAborted();
      const resp = await this.transport({
        url,
        method: "GET",
        headers: { "Content-Type": "application/x-www-form-urlencoded" },
        followRedirects: false,
      });
      const parsedCookie = MiAccountLogin.parseServiceTokenCookie(resp.headers);
      if (parsedCookie) {
        return parsedCookie;
      }
      const nextLoc = (resp.headers["location"] ?? resp.headers["Location"])?.trim();
      if (resp.status >= 300 && resp.status < 400 && nextLoc) {
        let resolved: string;
        try {
          if (nextLoc.includes("\\")) {
            throw new Error("invalid redirect");
          }
          resolved = new URL(nextLoc, url).toString();
        } catch {
          throw new MiCloudError("badResponse", t("非小米登录跳转地址"));
        }
        if (!isTrustedXiaomiLoginRedirect(resolved)) {
          throw new MiCloudError("badResponse", t("非小米登录跳转地址"));
        }
        url = resolved;
        continue;
      }
      break;
    }
    throw new MiCloudError("badResponse", t("登录成功但未拿到 serviceToken，请重试"));
  }
}

const REGION_BY_DATA_CENTER: Readonly<Record<string, string>> = {
  china: "cn",
  europe: "de",
  india: "i2",
  russia: "ru",
  singapore: "sg",
  america: "us",
  "north america": "us",
  "united states": "us",
  usa: "us",
};

/** Only the region codes this app models are accepted; any other country code is ambiguous. */
const REGION_BY_COUNTRY_CODE: Readonly<Record<string, string>> = {
  CN: "cn",
  DE: "de",
  IN: "i2",
  RU: "ru",
  SG: "sg",
  US: "us",
};

/**
 * Infers the account's cloud region from the QR login response's `location` URL (#9).
 * Xiaomi puts the data centre in `p_idc` and the country in `p_ur`; unknown hosts or
 * unmapped values return `null`, so the caller keeps the region the user picked.
 */
export function regionCodeFromLoginLocation(rawUrl: string): string | null {
  if (!isTrustedXiaomiLoginRedirect(rawUrl)) return null;
  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return null;
  }
  const query = new Map<string, string>();
  for (const [key, value] of parsed.searchParams.entries()) {
    const trimmed = value.trim();
    if (trimmed !== "") query.set(key.toLowerCase(), trimmed);
  }
  const idc = query.get("p_idc")?.toLowerCase();
  if (idc !== undefined && REGION_BY_DATA_CENTER[idc] !== undefined) {
    return REGION_BY_DATA_CENTER[idc]!;
  }
  const country = query.get("p_ur")?.toUpperCase();
  if (country !== undefined && REGION_BY_COUNTRY_CODE[country] !== undefined) {
    return REGION_BY_COUNTRY_CODE[country]!;
  }
  return null;
}

export function isTrustedXiaomiLoginRedirect(rawUrl: string): boolean {
  if (rawUrl.includes("\\")) return false;
  let parsed: URL;
  try {
    parsed = new URL(rawUrl);
  } catch {
    return false;
  }
  if (parsed.protocol !== "https:") return false;
  if (parsed.username !== "" || parsed.password !== "") return false;
  const host = parsed.hostname.toLowerCase();
  if (!host || host.endsWith(".")) return false;
  return (
    host === "xiaomi.com" ||
    host.endsWith(".xiaomi.com") ||
    host === "mi.com" ||
    host.endsWith(".mi.com")
  );
}

const COOKIE_ATTR_NAMES = new Set([
  "expires",
  "max-age",
  "domain",
  "path",
  "secure",
  "httponly",
  "samesite",
  "priority",
  "partitioned",
  "version",
  "comment",
]);

function parseHttpCookieDate(raw: string): number | null {
  const normalized = raw.trim().replace(/^([A-Za-z]+,\s*\d{1,2})-([A-Za-z]{3})-(\d{2,4})\b/, (_m, prefix: string, mon: string, yr: string) => {
    const fullYear = yr.length === 2 ? (Number(yr) >= 70 ? `19${yr}` : `20${yr}`) : yr;
    return `${prefix} ${mon} ${fullYear}`;
  });
  const ms = Date.parse(normalized);
  return Number.isFinite(ms) ? ms : null;
}
