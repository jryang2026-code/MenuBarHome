import Foundation

// MARK: - External URL Scheme (#57)

/// An action requested by a `menumijia://` (or `menubarhome://`) link from Alfred, Stream Deck,
/// a script, or a web page.
///
/// Links are easy to trigger from a browser, so handlers must not run them silently:
/// `URLDirectControl` decides whether the user has to confirm the action first (default: confirm).
///
/// `toggle` flips whatever the device is doing now; the parameterized cases set an exact value.
public enum AppURLCommand: Equatable, Sendable {
    case toggle(deviceId: String)
    case scene(name: String)
    /// `menumijia://power?device=<id>&on=true|false`
    case power(deviceId: String, isOn: Bool)
    /// `menumijia://brightness?device=<id>&percent=0…100`
    case brightness(deviceId: String, percent: Int)
    /// `menumijia://color-temp?device=<id>&kelvin=<k>`
    case colorTemp(deviceId: String, kelvin: Int)
    /// `menumijia://temperature?device=<id>&celsius=<°C>`
    case temperature(deviceId: String, celsius: Double)
    /// `menumijia://fan?device=<id>&percent=<1…100>` or `&preset=<mode>`
    case fan(deviceId: String, percent: Int?, preset: String?)
    /// `menumijia://cover-position?device=<id>&percent=0…100`
    case coverPosition(deviceId: String, percent: Int)
    /// `menumijia://volume?device=<id>&percent=0…100`
    case volume(deviceId: String, percent: Int)
    /// `menumijia://mute?device=<id>&muted=true|false`
    case mute(deviceId: String, isMuted: Bool)
    /// `menumijia://media-play-pause?device=<id>`
    case mediaPlayPause(deviceId: String)
    /// `menumijia://focus?device=<id>` opens the panel on that device's drawer.
    case focus(deviceId: String)
    /// `menumijia://focus?room=<id>` opens the panel filtered to that room.
    case focusRoom(roomId: String)

    /// True when the link changes a device, so the confirmation gate must run first.
    public var controlsDevice: Bool {
        switch self {
        case .focus, .focusRoom: return false
        case .toggle, .scene, .power, .brightness, .colorTemp, .temperature, .fan,
             .coverPosition, .volume, .mute, .mediaPlayPause:
            return true
        }
    }
}

/// Result of parsing an external URL link, distinguishing retired companion `token=` links
/// (which fail closed with a dedicated retirement message) from unrecognized links.
public enum AppURLParseResult: Equatable, Sendable {
    case command(AppURLCommand)
    case retiredToken
    case invalid
}

/// Built-in quick actions and undo entry points addressable via `menumijia://scene?name=<id>`.
public enum BuiltInURLScene: String, CaseIterable, Equatable, Sendable {
    case lightsOff
    case softNightLight
    case climateSleepOff
    case allOff
    case undo

    public static func resolve(_ raw: String) -> BuiltInURLScene? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized: String
        if trimmed.lowercased().hasPrefix("quick:") {
            normalized = String(trimmed.dropFirst("quick:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            normalized = trimmed
        }
        switch normalized.lowercased() {
        case "lightsoff", "lights_off", "全屋关灯":
            return .lightsOff
        case "softnightlight", "soft_night_light", "柔和夜灯":
            return .softNightLight
        case "climatesleepoff", "climate_sleep_off", "关温控风扇", "睡眠关空调":
            return .climateSleepOff
        case "alloff", "all_off", "一键全关", "全关":
            return .allOff
        case "undo", "撤销上一步", "撤销":
            return .undo
        default:
            return nil
        }
    }

    public var quickAction: QuickAction? {
        switch self {
        case .lightsOff: return .lightsOff
        case .softNightLight: return .softNightLight
        case .climateSleepOff: return .climateSleepOff
        case .allOff, .undo: return nil
        }
    }

    public var displayTitle: String {
        switch self {
        case .lightsOff: return QuickAction.lightsOff.title
        case .softNightLight: return QuickAction.softNightLight.title
        case .climateSleepOff: return QuickAction.climateSleepOff.title
        case .allOff: return L10n.tr("一键全关", "Turn All Off")
        case .undo: return L10n.tr("撤销上一步", "Undo Last Action")
        }
    }
}

/// Parses `menumijia://toggle?device=<id>`, `menumijia://scene?name=<scene>`, and the
/// parameterized device controls (`power`, `brightness`, `color-temp`, `temperature`, `fan`,
/// `cover-position`, `volume`, `mute`, `media-play-pause`, `focus`).
///
/// All parameters are required and trimmed. Any link carrying the retired `token=` parameter is
/// rejected fail-closed so legacy companion links never silently downgrade. Out-of-range or
/// non-numeric values are rejected too: a link that sends 250% must not reach the device.
public enum AppURLParser {
    public static let scheme = "menumijia"
    /// Accepted as an exact synonym of `scheme` (#166).
    public static let aliasSchemes = ["menubarhome"]
    public static var acceptedSchemes: [String] { [scheme] + aliasSchemes }
    public static let maximumNameLength = 200
    public static let maximumURLLength = 4096
    public static let brightnessRange = 0...100
    public static let colorTempRange = 1000...20000
    public static let celsiusRange = -30.0...100.0

    public static func parse(_ url: URL) -> AppURLCommand? {
        if case .command(let command) = parseResult(url) {
            return command
        }
        return nil
    }

    public static func parseResult(_ url: URL) -> AppURLParseResult {
        guard let urlScheme = url.scheme?.lowercased(),
              acceptedSchemes.contains(urlScheme),
              url.absoluteString.count <= maximumURLLength,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .invalid
        }

        // Retired companion bridge tokens fail closed regardless of route or value, so old
        // companion scripts never silently downgrade to ordinary URL handling.
        if (components.queryItems ?? []).contains(where: { $0.name.lowercased() == "token" }) {
            return .retiredToken
        }

        // `menumijia://toggle?...` puts the route in the host; also accept `menumijia:/toggle?...`.
        // Extra path segments (`menumijia://toggle/extra`) are rejected across platforms.
        // `color-temp` and `color_temp` reach the same route as `colortemp`.
        if components.host != nil, !components.path.isEmpty, components.path != "/" {
            return .invalid
        }
        let rawRoute = (components.host ?? components.path)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rawRoute.contains("/") else { return .invalid }
        let route = rawRoute
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")

        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            let key = item.name.lowercased()
            guard query[key] == nil, let raw = item.value else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                query[key] = trimmed
            }
        }

        let command: AppURLCommand
        switch route {
        case "toggle":
            guard let deviceId = query["device"], deviceId.count <= maximumNameLength else { return .invalid }
            command = .toggle(deviceId: deviceId)
        case "scene":
            guard let name = query["name"], name.count <= maximumNameLength else { return .invalid }
            command = .scene(name: name)
        case "power":
            guard let deviceId = query["device"], deviceId.count <= maximumNameLength,
                  let raw = query["on"] ?? query["state"],
                  let isOn = boolean(raw) else { return .invalid }
            command = .power(deviceId: deviceId, isOn: isOn)
        case "brightness":
            guard let deviceId = query["device"], deviceId.count <= maximumNameLength,
                  let percent = integer(query["percent"], in: brightnessRange) else { return .invalid }
            command = .brightness(deviceId: deviceId, percent: percent)
        case "colortemp":
            guard let deviceId = query["device"], deviceId.count <= maximumNameLength,
                  let kelvin = integer(query["kelvin"] ?? query["value"], in: colorTempRange) else { return .invalid }
            command = .colorTemp(deviceId: deviceId, kelvin: kelvin)
        case "temperature":
            guard let deviceId = query["device"], deviceId.count <= maximumNameLength,
                  let celsius = decimal(query["celsius"] ?? query["value"]),
                  celsiusRange.contains(celsius) else { return .invalid }
            command = .temperature(deviceId: deviceId, celsius: celsius)
        case "fan":
            guard let deviceId = query["device"], deviceId.count <= maximumNameLength else { return .invalid }
            // One link names one speed. A percent outside 1…100 is rejected, not dropped, and a
            // link that carries both a percent and a preset is ambiguous: which one wins would
            // depend on this parser's order rather than on the caller's intent.
            let rawPercent = query["percent"]
            let rawPreset = query["preset"]
            let percent = integer(rawPercent, in: 1...100)
            let preset = rawPreset.flatMap { $0.count <= maximumNameLength ? $0 : nil }
            if rawPercent != nil, percent == nil { return .invalid }
            if rawPreset != nil, preset == nil { return .invalid }
            guard (percent != nil) != (preset != nil) else { return .invalid }
            command = .fan(deviceId: deviceId, percent: percent, preset: preset)
        case "coverposition":
            guard let deviceId = query["device"], deviceId.count <= maximumNameLength,
                  let percent = integer(query["percent"] ?? query["value"], in: brightnessRange) else { return .invalid }
            command = .coverPosition(deviceId: deviceId, percent: percent)
        case "volume":
            guard let deviceId = query["device"], deviceId.count <= maximumNameLength,
                  let percent = integer(query["percent"] ?? query["value"], in: brightnessRange) else { return .invalid }
            command = .volume(deviceId: deviceId, percent: percent)
        case "mute":
            guard let deviceId = query["device"], deviceId.count <= maximumNameLength,
                  let raw = query["muted"] ?? query["on"] ?? query["state"],
                  let isMuted = boolean(raw) else { return .invalid }
            command = .mute(deviceId: deviceId, isMuted: isMuted)
        case "mediaplaypause":
            guard let deviceId = query["device"], deviceId.count <= maximumNameLength else { return .invalid }
            command = .mediaPlayPause(deviceId: deviceId)
        case "focus":
            // One route, two targets: `device` focuses a device drawer, `room` filters to a room.
            // Both only navigate, so neither reaches a device write. Carrying both is ambiguous.
            switch (query["device"], query["room"]) {
            case let (deviceId?, nil):
                guard deviceId.count <= maximumNameLength else { return .invalid }
                command = .focus(deviceId: deviceId)
            case let (nil, roomId?):
                guard roomId.count <= maximumNameLength else { return .invalid }
                command = .focusRoom(roomId: roomId)
            default:
                return .invalid
            }
        default:
            return .invalid
        }

        return .command(command)
    }

    private static let trueWords: Set<String> = ["1", "true", "on", "yes"]
    private static let falseWords: Set<String> = ["0", "false", "off", "no"]

    static func boolean(_ raw: String) -> Bool? {
        let word = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trueWords.contains(word) { return true }
        if falseWords.contains(word) { return false }
        return nil
    }

    static func integer(_ raw: String?, in range: ClosedRange<Int>) -> Int? {
        guard let raw,
              let value = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              range.contains(value) else { return nil }
        return value
    }

    static func decimal(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Plain decimals only: `Double` would also take exponents and hex floats (`0x1p3`),
        // which the Windows parser rejects.
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "." || $0 == "-" || $0 == "+") }),
              let value = Double(trimmed),
              value.isFinite else { return nil }
        return value
    }
}

/// Confirmation gate for external links (#57).
///
/// A web page can navigate to a custom URL scheme without any user gesture the app can verify, so
/// every control action asks inside the app first. Only when the user explicitly turns on
/// “允许外部链接直控（跳过确认）” in Settings does a link run without the confirmation sheet
/// (high-risk devices still enforce manual confirmation and screen-lock blocking).
public enum URLDirectControl {
    public static let allowDirectControlKey = "allow_url_direct_control"

    public static var retiredTokenMessage: String {
        L10n.tr(
            "伴生令牌（token=）已停用，请移除链接中的 token 参数后重试",
            "Companion tokens (token=) are retired; remove the token parameter and try again"
        )
    }

    public static func allowsDirectControl(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: allowDirectControlKey)
    }

    public static func requiresConfirmation(allowDirectControl: Bool) -> Bool {
        !allowDirectControl
    }

    public static func requiresConfirmation(in defaults: UserDefaults = .standard) -> Bool {
        requiresConfirmation(allowDirectControl: allowsDirectControl(in: defaults))
    }
}
