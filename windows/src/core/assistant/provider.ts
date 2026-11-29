

// MARK: - Local network endpoint classification

export interface AssistantEndpoint {
  readonly scheme: "http" | "https";
  /** Lowercased host without IPv6 brackets or a trailing dot. */
  readonly host: string;
  readonly port: number | null;
}

/** Parses a user-typed endpoint. A missing scheme means https (`home.example.com`). Mirrors macOS `AssistantEndpoint`. */
export function parseAssistantEndpoint(raw: string): AssistantEndpoint | null {
  let text = raw.trim();
  if (!text) return null;
  if (!text.includes("://")) text = `https://${text}`;
  let url: URL;
  try {
    url = new URL(text);
  } catch {
    return null;
  }
  const scheme = url.protocol.replace(/:$/, "").toLowerCase();
  if (scheme !== "http" && scheme !== "https") return null;
  let host = url.hostname.toLowerCase();
  if (host.startsWith("[") && host.endsWith("]")) host = host.slice(1, -1);
  host = host.replace(/\.+$/, "");
  if (!host) return null;
  return { scheme, host, port: url.port ? Number(url.port) : null };
}

/** Four dotted decimal octets, or null when `host` is not an IPv4 literal (so `10.evil.com` is not a LAN address). */
export function ipv4Octets(host: string): number[] | null {
  const parts = host.split(".");
  if (parts.length !== 4) return null;
  const octets: number[] = [];
  for (const part of parts) {
    if (!/^[0-9]{1,3}$/.test(part)) return null;
    const value = Number(part);
    if (value > 255) return null;
    octets.push(value);
  }
  return octets;
}

const LOCAL_HOST_SUFFIXES = [".local", ".lan", ".home.arpa", ".internal"] as const;

/**
 * Loopback, private LAN, link-local, CGNAT/Tailscale, IPv6 ULA/link-local,
 * or `.local`/`.lan`/`.home.arpa`/`.internal` names. Dotless single-label hosts such as `homeassistant`
 * require explicit plaintext consent before credentials are sent over plain HTTP (#11).
 */
export function isLocalNetworkEndpoint(endpoint: AssistantEndpoint): boolean {
  const host = endpoint.host;
  if (host === "localhost" || host === "::1" || LOCAL_HOST_SUFFIXES.some((suffix) => host.endsWith(suffix))) {
    return true;
  }
  const octets = ipv4Octets(host);
  if (octets) {
    const [a, b] = octets as [number, number, number, number];
    return (
      a === 127 ||
      a === 10 ||
      (a === 192 && b === 168) ||
      (a === 169 && b === 254) ||
      (a === 172 && b >= 16 && b <= 31) ||
      (a === 100 && b >= 64 && b <= 127)
    );
  }
  if (host.includes(":")) {
    return /^(fc|fd|fe[89ab])/.test(host);
  }
  return false;
}

/** Secrets only travel over https, or over plain http that stays on the local network. */
export function endpointAllowsSendingSecrets(baseURL: string): boolean {
  const endpoint = parseAssistantEndpoint(baseURL);
  if (!endpoint) return false;
  return endpoint.scheme === "https" || isLocalNetworkEndpoint(endpoint);
}

/** True when a raw user-typed address stays on this computer or the local network. */
export function isLocalNetworkURL(baseURL: string): boolean {
  const endpoint = parseAssistantEndpoint(baseURL);
  return endpoint ? isLocalNetworkEndpoint(endpoint) : false;
}
