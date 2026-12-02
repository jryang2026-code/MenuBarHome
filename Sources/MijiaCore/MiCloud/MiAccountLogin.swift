import CryptoKit
import Foundation
import Security

public struct QRLoginTicket: Equatable, Sendable {
    public let qrImageURL: URL
    public let loginURL: URL
    public let longPollURL: URL
    public let timeout: TimeInterval

    public init(qrImageURL: URL, loginURL: URL, longPollURL: URL, timeout: TimeInterval) {
        self.qrImageURL = qrImageURL
        self.loginURL = loginURL
        self.longPollURL = longPollURL
        self.timeout = timeout
    }
}

public struct MiSession: Codable, Equatable, Sendable {
    public var userId: String
    public var cUserId: String
    public var ssecurity: String
    public var serviceToken: String
    public var region: String
    /// The absolute end the login response carried (or the last server rejection time); nil means undated.
    public var expiresAt: Date?

    public init(
        userId: String,
        cUserId: String,
        ssecurity: String,
        serviceToken: String,
        region: String = "cn",
        expiresAt: Date? = nil
    ) {
        self.userId = userId
        self.cUserId = cUserId
        self.ssecurity = ssecurity
        self.serviceToken = serviceToken
        self.region = region
        self.expiresAt = expiresAt
    }

    /// `12****89` style mask so the UI can show which account is signed in without exposing the full id.
    public var maskedUserId: String {
        guard userId.count > 4 else { return String(repeating: "*", count: userId.count) }
        return "\(userId.prefix(2))****\(userId.suffix(2))"
    }

    /// Stable, non-reversible namespace identifier derived from the active session's region and full
    /// `userId`, so accounts sharing the same `maskedUserId` (e.g. `12345689` vs `12999989`) never
    /// collide while keeping the raw `userId` out of `UserDefaults`.
    public var historyScopeIdentifier: String {
        let normalizedRegion = region.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveRegion = normalizedRegion.isEmpty ? "cn" : normalizedRegion
        let digest = SHA256.hash(data: Data("\(effectiveRegion):\(userId)".utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "mi:\(effectiveRegion):\(hex)"
    }

    public var apiBaseURL: String {
        let r = region.lowercased()
        return r.isEmpty || r == "cn" ? "https://api.io.mi.com/app" : "https://\(r).api.io.mi.com/app"
    }
}

public enum MiLoginError: LocalizedError, Equatable, Sendable {
    case http(Int)
    case badResponse(String)
    case qrExpired
    case missingServiceToken

    public var errorDescription: String? {
        switch self {
        case .http(let code): return L10n.tr("无法连接小米账号服务，请稍后重试（状态码 \(code)）", "Could not reach Xiaomi account service; please try again (HTTP \(code))")
        case .badResponse: return L10n.tr("小米账号服务返回了无法识别的响应，请重试", "Xiaomi account service returned an unexpected response; please try again")
        case .qrExpired: return L10n.tr("二维码已过期，请重新获取", "QR code expired; please refresh")
        case .missingServiceToken: return L10n.tr("扫码已确认但未获取到登录凭据，请重新扫码", "Scan confirmed, but sign-in credentials were missing; please scan again")
        }
    }
}

/// Mi account QR login: get ticket → user scans in Mi Home → long-poll → exchange `location` for `serviceToken`.
public struct MiAccountLogin: Sendable {
    private let transport: any MiHTTPTransport
    private let redirectlessTransport: any MiHTTPTransport
    private let region: String
    private let pollRequestTimeout: TimeInterval

    public init(
        transport: any MiHTTPTransport = URLSessionMiTransport(),
        redirectlessTransport: (any MiHTTPTransport)? = nil,
        region: String = "cn",
        pollRequestTimeout: TimeInterval = 15
    ) {
        self.transport = transport
        self.redirectlessTransport = redirectlessTransport ?? URLSessionMiTransport(followRedirects: false)
        self.region = region
        self.pollRequestTimeout = pollRequestTimeout
    }

    public func start(now: Date = Date()) async throws -> QRLoginTicket {
        // `qs` is deliberately pre-encoded and then encoded again, exactly as the reference client sends it.
        let query = MiCloudCrypto.formURLEncode([
            ("_qrsize", "480"),
            ("qs", "%3Fsid%3Dxiaomiio%26_json%3Dtrue"),
            ("callback", "https://sts.api.io.mi.com/sts"),
            ("_hasLogo", "false"),
            ("sid", "xiaomiio"),
            ("serviceParam", ""),
            ("_locale", "zh_CN"),
            ("_dc", String(Int64(now.timeIntervalSince1970 * 1000))),
        ])
        var req = URLRequest(url: URL(string: "https://account.xiaomi.com/longPolling/loginUrl?\(query)")!)
        req.httpMethod = "GET"
        let (data, http) = try await transport.send(req)
        guard http.statusCode == 200 else { throw MiLoginError.http(http.statusCode) }
        return try Self.parseTicket(data)
    }

    public static func parseTicket(_ data: Data) throws -> QRLoginTicket {
        guard let json = MiResponseText.parseJSON(data) else { throw MiLoginError.badResponse("非 JSON") }
        guard let qr = json["qr"]?.stringValue.flatMap(URL.init(string:)),
              let login = json["loginUrl"]?.stringValue.flatMap(URL.init(string:)),
              let lp = json["lp"]?.stringValue.flatMap(URL.init(string:)) else {
            let code = json["code"]?.idString ?? "?"
            throw MiLoginError.badResponse("缺少二维码字段 (code \(code))")
        }
        let timeout = json["timeout"]?.doubleValue ?? 300
        return QRLoginTicket(qrImageURL: qr, loginURL: login, longPollURL: lp, timeout: timeout)
    }

    /// Long-polls until the QR code is scanned and confirmed, then fetches the service token.
    /// Honors task cancellation (throws `CancellationError`).
    public func waitForScan(_ ticket: QRLoginTicket) async throws -> MiSession {
        let deadline = Date().addingTimeInterval(ticket.timeout)
        var scanned: ScanResult?
        while scanned == nil {
            try Task.checkCancellation()
            guard Date() < deadline else { throw MiLoginError.qrExpired }
            var req = URLRequest(url: ticket.longPollURL)
            req.timeoutInterval = pollRequestTimeout
            do {
                let (data, http) = try await transport.send(req)
                if http.statusCode == 200 {
                    if String(data: data, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .isEmpty == true {
                        // An empty 200 means "not scanned yet" answered early; pace the retry like
                        // the Windows client so this cannot become a tight request loop.
                        try await Task.sleep(for: .milliseconds(800))
                        continue
                    }
                    scanned = try Self.parseScanResult(data)
                } else {
                    try await Task.sleep(for: .seconds(1))
                }
            } catch let error as URLError where error.code == .timedOut {
                continue
            }
        }
        let serviceToken = try await fetchServiceToken(location: scanned!.location)
        // The login response's `location` carries the account's data centre (`p_idc`) and country
        // (`p_ur`). Using it prevents a cross-region scan from saving a session the chosen region's
        // API will keep rejecting (#9). Unknown hosts or hints keep the selected region.
        let resolvedRegion = Self.regionCode(fromLoginLocation: scanned!.location) ?? region
        return MiSession(
            userId: scanned!.userId,
            cUserId: scanned!.cUserId,
            ssecurity: scanned!.ssecurity,
            serviceToken: serviceToken.token,
            region: resolvedRegion,
            expiresAt: serviceToken.expiresAt
        )
    }

    public struct ScanResult: Equatable, Sendable {
        public var userId: String
        public var cUserId: String
        public var ssecurity: String
        public var location: URL
    }

    public static func parseScanResult(_ data: Data) throws -> ScanResult {
        guard let json = MiResponseText.parseJSON(data) else { throw MiLoginError.badResponse("非 JSON") }
        guard let userId = json["userId"]?.idString,
              let ssecurity = json["ssecurity"]?.stringValue,
              let location = json["location"]?.stringValue.flatMap(URL.init(string:)) else {
            let code = json["code"]?.idString ?? "?"
            throw MiLoginError.badResponse("扫码结果缺少字段 (code \(code))")
        }
        return ScanResult(
            userId: userId,
            cUserId: json["cUserId"]?.idString ?? "",
            ssecurity: ssecurity,
            location: location
        )
    }

    /// Infers the account's cloud region from the `login` response's `location` URL (#9).
    ///
    /// Xiaomi puts the account's data centre in `p_idc` (`China`, `Europe`, `India`, `Russia`,
    /// `Singapore`, `America`) and the country in `p_ur` (`CN`, `DE`, …). Only Xiaomi-owned HTTPS
    /// hosts are trusted; an unknown domain, a missing hint or an unmapped value returns `nil`, so
    /// the caller keeps the region the user picked instead of guessing.
    public static func regionCode(fromLoginLocation location: URL) -> String? {
        guard isTrustedXiaomiLoginRedirect(location),
              let components = URLComponents(url: location.absoluteURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            guard let value = item.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { continue }
            query[item.name.lowercased()] = value
        }
        if let idc = query["p_idc"]?.lowercased(), let region = regionByDataCenter[idc] {
            return region
        }
        if let country = query["p_ur"]?.uppercased(), let region = regionByCountryCode[country] {
            return region
        }
        return nil
    }

    private static let regionByDataCenter: [String: String] = [
        "china": "cn",
        "europe": "de",
        "india": "i2",
        "russia": "ru",
        "singapore": "sg",
        "america": "us",
        "north america": "us",
        "united states": "us",
        "usa": "us",
    ]

    /// Only the region codes this app models are accepted; any other country code is ambiguous.
    private static let regionByCountryCode: [String: String] = [
        "CN": "cn",
        "DE": "de",
        "IN": "i2",
        "RU": "ru",
        "SG": "sg",
        "US": "us",
    ]

    public static func isTrustedXiaomiLoginRedirect(_ url: URL) -> Bool {
        let raw = url.absoluteString
        guard !raw.contains("\\"),
              let components = URLComponents(url: url.absoluteURL, resolvingAgainstBaseURL: false),
              components.user == nil,
              components.password == nil,
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(),
              !host.isEmpty,
              !host.hasPrefix("["),
              !host.hasSuffix(".") else {
            return false
        }
        return host == "xiaomi.com"
            || host.hasSuffix(".xiaomi.com")
            || host == "mi.com"
            || host.hasSuffix(".mi.com")
    }

    private func fetchServiceToken(location: URL) async throws -> (token: String, expiresAt: Date?) {
        guard Self.isTrustedXiaomiLoginRedirect(location) else {
            throw MiLoginError.badResponse("非小米登录跳转地址")
        }
        var url = location
        for _ in 0..<5 {
            var req = URLRequest(url: url)
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            let (_, http) = try await redirectlessTransport.send(req)
            if let token = Self.serviceTokenCookie(in: http, url: url) {
                return token
            }
            guard (300...399).contains(http.statusCode),
                  let rawLocation = http.value(forHTTPHeaderField: "Location")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawLocation.isEmpty else {
                break
            }
            guard !rawLocation.contains("\\"),
                  let next = URL(string: rawLocation, relativeTo: url)?.absoluteURL,
                  Self.isTrustedXiaomiLoginRedirect(next) else {
                throw MiLoginError.badResponse("非小米登录跳转地址")
            }
            url = next
        }
        throw MiLoginError.missingServiceToken
    }

    static func cookie(named name: String, in response: HTTPURLResponse, url: URL) -> HTTPCookie? {
        var fields: [String: String] = [:]
        for (k, v) in response.allHeaderFields {
            if let ks = k as? String, let vs = v as? String { fields[ks] = vs }
        }
        return HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            .first { $0.name == name && !$0.value.isEmpty }
    }

    /// Extracts `serviceToken` and its declared expiry from `Set-Cookie`.
    /// Foundation's `HTTPCookie` ignores `Max-Age` unless `Version=1` is present; RFC 6265 §4.1.2.2
    /// specifies `Max-Age` (in seconds) takes precedence over `Expires` on all modern cookies.
    static func serviceTokenCookie(
        in response: HTTPURLResponse,
        url: URL,
        now: Date = Date()
    ) -> (token: String, expiresAt: Date?)? {
        guard let cookie = cookie(named: "serviceToken", in: response, url: url) else {
            return nil
        }
        let explicitExpiry = parseSetCookieExpiry(named: "serviceToken", in: response, now: now)
        return (cookie.value, explicitExpiry ?? cookie.expiresDate)
    }

    static func parseSetCookieExpiry(named name: String, in response: HTTPURLResponse, now: Date = Date()) -> Date? {
        var rawHeaders: [String] = []
        for (k, v) in response.allHeaderFields {
            guard let ks = k as? String, ks.caseInsensitiveCompare("Set-Cookie") == .orderedSame,
                  let vs = v as? String else { continue }
            let separated = vs.replacingOccurrences(of: #",\s*(?=[^;,=\s]+=)"#, with: "\n", options: .regularExpression)
            rawHeaders.append(contentsOf: separated.components(separatedBy: "\n"))
        }
        for header in rawHeaders {
            let parts = header.split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let first = parts.first,
                  let eq = first.firstIndex(of: "="),
                  first[..<eq].trimmingCharacters(in: .whitespaces) == name else {
                continue
            }
            var maxAgeSeconds: Int?
            var expiresDate: Date?
            for attr in parts.dropFirst() {
                guard let attrEq = attr.firstIndex(of: "=") else { continue }
                let attrName = attr[..<attrEq].trimmingCharacters(in: .whitespaces).lowercased()
                let attrVal = attr[attr.index(after: attrEq)...].trimmingCharacters(in: .whitespaces)
                if attrName == "max-age", let secs = Int(attrVal) {
                    maxAgeSeconds = secs
                } else if attrName == "expires", let parsed = parseHTTPDate(String(attrVal)) {
                    expiresDate = parsed
                }
            }
            if let secs = maxAgeSeconds {
                return secs <= 0 ? now : now.addingTimeInterval(TimeInterval(secs))
            }
            if let expiresDate {
                return expiresDate
            }
        }
        return nil
    }

    private static func parseHTTPDate(_ raw: String) -> Date? {
        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
            "EEE, dd-MMM-yyyy HH:mm:ss zzz"
        ]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in formats {
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) {
                return date
            }
        }
        return nil
    }
}

/// One signed-in Xiaomi account. The same user in the same region stays one account across re-login.
public struct MiAccount: Equatable, Sendable, Identifiable {
    public var session: MiSession

    public init(session: MiSession) { self.session = session }

    /// Stable across re-login: the same user in the same region is one account.
    public var id: String { session.historyScopeIdentifier }
    public var maskedUserId: String { session.maskedUserId }
    public var region: MiCloudRegion { MiCloudRegion(rawValue: session.region.lowercased()) ?? .cn }
    public var displayName: String { "\(maskedUserId) · \(region.label)" }
}

/// Keychain persistence for the signed-in `MiAccount`s (service `com.jryang1997.MenuBarMijia`, account
/// `mi_session`). `.standard` stores them only in the Keychain (#16); any other suite keeps a test-only
/// copy in `UserDefaults` so store tests never touch the real Keychain.
public enum MiSessionStore {
    static let keychainAccount = "mi_session"
    /// Test seam for non-`.standard` suites. ≤1.0.6 also wrote this key for `.standard`; startup migration moves
    /// that plaintext copy into the Keychain and deletes it (#16).
    public static let fallbackDefaultsKey = "mi_session_fallback_v1"
    /// v2 payload: a versioned list in the slot that used to hold one bare `MiSession`.
    private struct Envelope: Codable {
        var version: Int
        var accounts: [MiSession]
    }
    private static let envelopeVersion = 2

    /// Distinguishes an unreadable/corrupt Keychain read from an empty account list so launch
    /// capability resolution and legacy home-ID migration never diverge on a transient read failure.
    public enum AccountsLoadResult: Equatable, Sendable {
        case loaded([MiAccount])
        case unavailable

        public var accounts: [MiAccount] {
            switch self {
            case .loaded(let accounts): return accounts
            case .unavailable: return []
            }
        }
    }

    public static func loadAccounts(
        defaults: UserDefaults = .standard,
        vault: CredentialVault? = nil
    ) -> [MiAccount] {
        loadAccountsResult(
            defaults: defaults,
            vault: vault,
            retryingUnavailable: false,
            migrateLegacyEnvelope: true
        ).accounts
    }

    static func loadAccountsResult(
        defaults: UserDefaults = .standard,
        vault: CredentialVault? = nil,
        retryingUnavailable: Bool = false,
        migrateLegacyEnvelope: Bool = true
    ) -> AccountsLoadResult {
        let data: Data
        if vault != nil || defaults === UserDefaults.standard {
            switch (vault ?? .shared).lookup(keychainAccount, retryingUnavailable: retryingUnavailable) {
            case .missing:
                return .loaded([])
            case .unavailable:
                return .unavailable
            case .value(let stored):
                data = stored
            }
        } else {
            if defaults.object(forKey: fallbackDefaultsKey) == nil {
                return .loaded([])
            }
            guard let stored = defaults.data(forKey: fallbackDefaultsKey) else {
                return .unavailable
            }
            data = stored
        }
        // Every earlier build wrote one bare session here; rewrite the slot in the v2 envelope once
        // (#27, ADR-0004). A v2 envelope is never re-encoded, so a normal launch does not write the
        // Keychain just because JSONEncoder's key order changed.
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
           envelope.version == envelopeVersion {
            let sessions = deduped(envelope.accounts)
            if migrateLegacyEnvelope, sessions.count != envelope.accounts.count, let canonical = encode(sessions) {
                store(canonical, defaults: defaults, vault: vault)
            }
            return .loaded(sessions.map { MiAccount(session: $0) })
        }
        guard let legacy = try? JSONDecoder().decode(MiSession.self, from: data) else {
            return .unavailable
        }
        if migrateLegacyEnvelope, let canonical = encode([legacy]) {
            store(canonical, defaults: defaults, vault: vault)
        }
        return .loaded([MiAccount(session: legacy)])
    }

    @discardableResult
    public static func saveAccounts(
        _ accounts: [MiAccount],
        defaults: UserDefaults = .standard,
        vault: CredentialVault? = nil
    ) -> Bool {
        let sessions = deduped(accounts.map(\.session))
        guard !sessions.isEmpty else {
            return clear(defaults: defaults, vault: vault)
        }
        guard let data = encode(sessions) else { return false }
        return store(data, defaults: defaults, vault: vault)
    }

    @discardableResult
    public static func save(
        _ session: MiSession,
        defaults: UserDefaults = .standard,
        vault: CredentialVault? = nil
    ) -> Bool {
        upsert(session, defaults: defaults, vault: vault)
    }

    public static func load(
        defaults: UserDefaults = .standard,
        vault: CredentialVault? = nil
    ) -> MiSession? {
        loadAccounts(defaults: defaults, vault: vault).first?.session
    }

    @discardableResult
    public static func upsert(
        _ session: MiSession,
        defaults: UserDefaults = .standard,
        vault: CredentialVault? = nil
    ) -> Bool {
        guard var accounts = readExistingAccounts(defaults: defaults, vault: vault) else {
            return false
        }
        let updated = MiAccount(session: session)
        if let index = accounts.firstIndex(where: { $0.id == updated.id }) {
            accounts[index] = updated
        } else {
            accounts.append(updated)
        }
        return saveAccounts(accounts, defaults: defaults, vault: vault)
    }

    @discardableResult
    public static func remove(
        accountID: String,
        defaults: UserDefaults = .standard,
        vault: CredentialVault? = nil
    ) -> Bool {
        guard let accounts = readExistingAccounts(defaults: defaults, vault: vault) else {
            return false
        }
        return saveAccounts(accounts.filter { $0.id != accountID }, defaults: defaults, vault: vault)
    }

    /// Records a server-classified rejection as the stored session's end. Compare before write: when the
    /// stored credential is no longer the rejected one (`userId` or `serviceToken` changed), a late
    /// failure must not condemn a newer scan. The updated session is returned even if the store refuses
    /// the write, so the running UI still reflects the rejection.
    public static func markRejected(
        _ rejected: MiSession,
        at date: Date = Date(),
        defaults: UserDefaults = .standard,
        vault: CredentialVault? = nil
    ) -> MiSession? {
        var accounts = loadAccounts(defaults: defaults, vault: vault)
        guard let index = accounts.firstIndex(where: {
            $0.session.userId == rejected.userId && $0.session.serviceToken == rejected.serviceToken
        }) else { return nil }
        accounts[index].session.expiresAt = date
        saveAccounts(accounts, defaults: defaults, vault: vault)
        return accounts[index].session
    }

    /// `vault` is the revocation test seam: when supplied, the delete is attempted against that
    /// vault even for a custom defaults suite. Production passes nil and keeps the suite behaviour.
    @discardableResult
    public static func clear(
        defaults: UserDefaults = .standard,
        vault: CredentialVault? = nil
    ) -> Bool {
        defaults.removeObject(forKey: fallbackDefaultsKey)
        if let vault {
            return KeychainHelper.writeKeychainData(nil, account: keychainAccount, vault: vault)
        }
        guard defaults === UserDefaults.standard else { return true }
        return KeychainHelper.writeKeychainData(nil, account: keychainAccount, vault: .shared)
    }

    /// Re-encodes a ≤1.0.6 `UserDefaults` session for the Keychain as a v2 envelope, dropping the
    /// `passToken` it carried (#27). Returns nil when the legacy data cannot be decoded.
    static func migratedData(fromLegacyDefaults data: Data) -> Data? {
        guard let sessions = decodeSessions(from: data) else { return nil }
        return encode(deduped(sessions))
    }

    /// Reads the current account list before a write (`upsert` / `remove`). Returns `nil` when the
    /// Keychain slot is unreadable or corrupt, so a failed read never overwrites existing accounts.
    static func readExistingAccounts(
        defaults: UserDefaults,
        vault: CredentialVault?
    ) -> [MiAccount]? {
        switch loadAccountsResult(
            defaults: defaults,
            vault: vault,
            retryingUnavailable: true,
            migrateLegacyEnvelope: false
        ) {
        case .loaded(let accounts):
            return accounts
        case .unavailable:
            return nil
        }
    }

    /// Accepts the v2 envelope or the bare `MiSession` that every earlier build wrote.
    static func decodeAccountsStrict(from data: Data) -> [MiAccount]? {
        guard let sessions = decodeSessions(from: data) else { return nil }
        return deduped(sessions).map { MiAccount(session: $0) }
    }

    static func encodeAccounts(_ accounts: [MiAccount]) -> Data? {
        encode(deduped(accounts.map(\.session)))
    }

    private static func decodeSessions(from data: Data) -> [MiSession]? {
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: data), envelope.version == envelopeVersion {
            return envelope.accounts
        }
        if let session = try? JSONDecoder().decode(MiSession.self, from: data) {
            return [session]
        }
        return nil
    }

    private static func encode(_ sessions: [MiSession]) -> Data? {
        try? JSONEncoder().encode(Envelope(version: envelopeVersion, accounts: sessions))
    }

    private static func deduped(_ sessions: [MiSession]) -> [MiSession] {
        var seen = Set<String>()
        return sessions.filter { seen.insert(MiAccount(session: $0).id).inserted }
    }

    /// `data` is already re-encoded through `MiSession` in a v2 envelope, so no `passToken` reaches the store.
    @discardableResult
    private static func store(_ data: Data, defaults: UserDefaults, vault: CredentialVault?) -> Bool {
        guard vault != nil || defaults === UserDefaults.standard else {
            defaults.set(data, forKey: fallbackDefaultsKey)
            return true
        }
        // The vault item itself is `AfterFirstUnlockThisDeviceOnly`, so the session stays off backups.
        let written = KeychainHelper.writeKeychainData(data, account: keychainAccount, vault: vault ?? .shared)
        guard written else { return false }
        // The plaintext mirror is gone (#16): the Keychain is the only store.
        defaults.removeObject(forKey: fallbackDefaultsKey)
        return true
    }
}
