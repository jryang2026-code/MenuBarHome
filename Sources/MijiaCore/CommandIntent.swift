import Foundation

// MARK: - Assistant Intent Domain Types

public enum IntentOperation: Codable, Equatable, Sendable {
    case power(Bool)
    case brightness(Int)          // 1...100
    case colorTemperature(Int)    // kelvin
    case lightEffect(String)      // Day / Night (or device-supported effect)
    case hvacMode(String)         // cool/heat/dry/fan_only/auto/off
    case targetTemperature(Double)
    case activateScene            // target is a HomeScene id
    case fanSpeed(String)         // fan preset or air-conditioner fan mode; normalized to the device's own option
    case fanPercentage(Int)       // 1...100
    case coverPosition(Int)       // 0...100
    case oscillation(Bool)        // fan swing (摇头)

    // Relative adjustments ("再暗一点", "调高两度"). IntentValidator.normalize resolves them against the
    // device's current state into .brightness / .targetTemperature, so nothing downstream ever sees them.
    case brightnessStep(Int)      // ± percent
    case temperatureStep(Double)  // ± °C

    public var isRelative: Bool {
        switch self {
        case .brightnessStep, .temperatureStep: return true
        default: return false
        }
    }
}

public struct DeviceIntent: Codable, Equatable, Sendable {
    public let targetId: String
    public let operation: IntentOperation

    public init(targetId: String, operation: IntentOperation) {
        self.targetId = targetId
        self.operation = operation
    }
}

public struct SuggestionDelaySpec: Codable, Equatable, Sendable {
    public let seconds: TimeInterval
    public let label: String

    public init(seconds: TimeInterval, label: String? = nil) {
        let clamped = seconds.isFinite ? max(1, min(DelayPhrase.maxDelay, seconds.rounded())) : 1
        self.seconds = clamped
        self.label = label ?? DelayPhrase.describe(clamped)
    }
}

extension AssistantSuggestion {
    private static let delayIdPrefix = "delay:"
    private static let labelAllowedCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))

    public var baseId: String {
        guard let parsed = Self.parseDelayedId(id) else { return id }
        return parsed.baseId
    }

    public var delaySpec: SuggestionDelaySpec? {
        guard let parsed = Self.parseDelayedId(id) else { return nil }
        return SuggestionDelaySpec(seconds: parsed.seconds, label: parsed.label)
    }

    public func withDelay(_ spec: SuggestionDelaySpec) -> AssistantSuggestion {
        let rootId = baseId
        let rootTitle = Self.stripLeadingDelayPrefix(from: title, existing: delaySpec)
        let cleanLabel = spec.label.trimmingCharacters(in: .whitespacesAndNewlines)
        let encodedLabel = cleanLabel.addingPercentEncoding(withAllowedCharacters: Self.labelAllowedCharacters) ?? ""
        let secsInt = max(1, Int(spec.seconds.rounded()))
        let delayedTitle: String
        if cleanLabel.isEmpty || rootTitle.hasPrefix(cleanLabel) {
            delayedTitle = rootTitle
        } else if cleanLabel.hasSuffix(":") {
            delayedTitle = "\(cleanLabel) \(rootTitle)"
        } else {
            delayedTitle = "\(cleanLabel) · \(rootTitle)"
        }
        return AssistantSuggestion(
            id: "\(Self.delayIdPrefix)\(secsInt):\(encodedLabel):\(rootId)",
            title: delayedTitle,
            confidencePercent: confidencePercent,
            intents: intents
        )
    }

    private static func stripLeadingDelayPrefix(from title: String, existing: SuggestionDelaySpec?) -> String {
        guard let existing else { return title }
        let prefix = existing.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty else { return title }
        if title.hasPrefix("\(prefix) · ") {
            return String(title.dropFirst(prefix.count + 3))
        }
        if prefix.hasSuffix(":"), title.hasPrefix("\(prefix) ") {
            return String(title.dropFirst(prefix.count + 1))
        }
        return title
    }

    private static func parseDelayedId(_ rawId: String) -> (seconds: TimeInterval, label: String?, baseId: String)? {
        guard rawId.hasPrefix(delayIdPrefix) else { return nil }
        let rest = rawId.dropFirst(delayIdPrefix.count)
        guard let firstColon = rest.firstIndex(of: ":") else { return nil }
        let secondsPart = String(rest[..<firstColon])
        guard let seconds = Double(secondsPart), seconds.isFinite, seconds > 0 else { return nil }
        let afterSeconds = rest[rest.index(after: firstColon)...]
        guard let secondColon = afterSeconds.firstIndex(of: ":") else { return nil }
        let encodedLabel = String(afterSeconds[..<secondColon])
        let baseId = String(afterSeconds[afterSeconds.index(after: secondColon)...])
        guard !baseId.isEmpty else { return nil }
        let decoded = encodedLabel.removingPercentEncoding
        let label = (decoded?.isEmpty == false) ? decoded : nil
        return (seconds, label, baseId)
    }
}

public struct IntentPlan: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Equatable, Sendable { case local, model }

    public var intents: [DeviceIntent]
    public var reply: String
    public var source: Source
    public var suggestions: [AssistantSuggestion]

    public init(
        intents: [DeviceIntent],
        reply: String,
        source: Source,
        suggestions: [AssistantSuggestion] = []
    ) {
        self.intents = intents
        self.reply = reply
        self.source = source
        self.suggestions = suggestions
    }
}

public enum AssistantState: Equatable, Sendable {
    case idle
    case thinking
    case done(String)
    case failed(String)
    /// Nothing ran by itself; the user picks one of the suggestion chips (#21).
    case awaitingChoice(String)

    /// The user is mid-interaction, so the proactive cache must not touch the UI (#113).
    var isUserActive: Bool {
        if case .thinking = self { return true }
        if case .awaitingChoice = self { return true }
        return false
    }
}

/// How one local command was resolved and executed, shown next to its reply (#93).
public struct AssistantExecutionReceipt: Equatable, Sendable {
    public enum Route: String, Equatable, Sendable {
        case localRule
    }

    public var route: Route
    public var elapsedMilliseconds: Int

    public init(
        route: Route = .localRule,
        elapsedMilliseconds: Int
    ) {
        self.route = route
        self.elapsedMilliseconds = max(0, elapsedMilliseconds)
    }
}

// MARK: - Device Category Used by Both Resolvers

extension SmartDevice {
    private static let switchedLightExcludedModels: [String] = [
        ".diffuser.", "kettle", "waterdispenser", "cooker", "fryer", "oven",
        "microwave", "healthpot", "heater", "blanket", "bhf_light", "ptc",
        "steril", "germicid", "disinfect", "mosquito", "inskil", "valve", "lock",
    ]

    private static let switchedLightExcludedSubstrings: [String] = [
        "插座", "插排", "排插", "插线板", "延长线", "转换器", "插头", "转接", "拖板", "排苏",
        "power strip", "powerstrip", "smart plug", "smartplug",
        "杀菌", "消毒", "紫外", "臭氧", "浴霸", "取暖", "电暖", "暖风", "暖气", "暖灯", "暖炉",
        "加热", "发热", "电热", "热水", "保温", "烤", "红外", "热风", "烘干", "干衣",
        "灭蚊", "驱蚊", "诱蚊", "捕蚊", "灭虫", "杀虫", "捕虫", "诱虫",
        "指示灯", "信号灯", "讯号灯", "警示灯", "警报灯",
        "车库", "门锁", "阀门", "水壶", "饮水", "饭煲", "饭锅", "电锅", "炸锅", "烤箱", "微波", "养生壶",
        "晾衣", "晒衣", "卷门", "开窗", "摄像", "监控", "扫地", "路由", "网关",
    ]

    private static let switchedLightExcludedAsciiWords: Set<String> = [
        "plug", "plugs", "outlet", "outlets", "socket", "sockets",
        "uv", "uva", "uvb", "uvc", "ultraviolet", "germicidal", "sterilizer", "steriliser", "sterilization", "sterilisation",
        "disinfect", "disinfection", "ozone",
        "heat", "heater", "heating", "warmer", "warming", "infrared", "ir", "ptc", "bath",
        "mosquito", "insect", "bug", "zapper", "indicator",
        "garage", "lock", "valve", "kettle", "cooker", "oven", "fryer", "microwave",
        "camera", "vacuum", "router", "gateway",
    ]

    private static let switchedLightPositiveAsciiWords: Set<String> = [
        "light", "lights", "lighting", "lamp", "lamps", "bulb", "bulbs",
        "downlight", "downlights", "spotlight", "spotlights", "lightstrip", "lightstrips",
        "chandelier", "sconce", "lantern", "pendant",
    ]

    /// True when a writable wall-switch or relay `.plug` card represents a room light rather than a hazardous load.
    public var isSwitchedLight: Bool {
        guard case .plug(let spec) = kind,
              spec.powerWritable,
              !spec.switchEntityId.hasPrefix("button.") else {
            return false
        }
        let lowerModel = model.lowercased()
        if Self.switchedLightExcludedModels.contains(where: { lowerModel.contains($0) }) {
            return false
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerName = LocalIntentParser.toSimplifiedChinese(trimmed).lowercased()
        let asciiWords = Set(lowerName.split { !($0.isASCII && $0.isLetter) }.map(String.init))
        if Self.switchedLightExcludedSubstrings.contains(where: { lowerName.contains($0) }) {
            return false
        }
        if !asciiWords.isDisjoint(with: Self.switchedLightExcludedAsciiWords) {
            return false
        }
        return lowerName.contains("灯")
            || lowerName.contains("照明")
            || !asciiWords.isDisjoint(with: Self.switchedLightPositiveAsciiWords)
    }
}

public enum IntentDeviceCategory: String, Equatable, Sendable, CaseIterable {
    case light, climate, heater, fan, airPurifier, dehumidifier, diffuser, plug, vacuum, speaker, tv, fridge, camera, sensor, cover, appliance, generic, valve
    private static let heaterNameHints = ["电暖", "暖气", "取暖", "暖风"]
    private static let airPurifierNameHints = ["净化", "空净", "新风", "加湿"]

    public init(_ device: SmartDevice) {
        switch device.kind {
        case .light: self = .light
        case .climate:
            let isHeater = device.model.contains("heater") || device.model.contains("blanket")
                || Self.heaterNameHints.contains(where: device.name.contains)
            self = isHeater ? .heater : .climate
        case .fan(let s):
            if device.model.contains(".derh.") { self = .dehumidifier; return }
            let lowerModel = device.model.lowercased()
            let isPurifier = lowerModel.contains("airp")
                || lowerModel.contains("purifier")
                || lowerModel.contains("airfresh")
                || lowerModel.contains("humidifier")
                || Self.airPurifierNameHints.contains(where: device.name.contains)
                || s.pm25Density != nil
                || s.airQuality != nil
                || s.filterLifePercent != nil
            self = isPurifier ? .airPurifier : .fan
        case .plug:
            if device.model.contains(".diffuser.") {
                self = .diffuser
            } else if device.isSwitchedLight {
                self = .light
            } else {
                self = .plug
            }
        case .vacuum: self = .vacuum
        case .speaker: self = .speaker
        case .tv: self = .tv
        case .fridge: self = .fridge
        case .camera: self = .camera
        case .sensor: self = .sensor
        case .cover: self = .cover
        case .appliance(let s):
            let lowerEntity = s.entityId.lowercased()
            let lowerModel = device.model.lowercased()
            if lowerEntity.hasPrefix("humidifier.") || lowerModel.contains("humidifier") || s.symbolName == "humidity.fill" {
                self = .airPurifier
            } else if lowerEntity.hasPrefix("valve.") {
                self = .valve
            } else {
                self = .appliance
            }
        case .generic: self = .generic
        // A humidifier keeps the air-purifier vocabulary it had as a `.fan` card: power is the
        // only operation the assistant understands for it.
        case .humidifier: self = .airPurifier
        case .valve: self = .valve
        }
    }

    /// Categories whose state the assistant can change; the rest are omitted from prompts and plans.
    public var isAssistantControllable: Bool {
        switch self {
        case .light, .climate, .heater, .fan, .airPurifier, .dehumidifier, .diffuser, .plug, .vacuum, .tv, .camera, .valve, .cover: return true
        case .speaker, .fridge, .sensor, .appliance, .generic: return false
        }
    }
}

// MARK: - Boundary Validation Shared by Local Parser and Model Resolver

public enum IntentValidator {
    private static let hvacModeAliases: [String: String] = [
        "fan": "fan_only",
        "fanonly": "fan_only",
        "heat_cool": "auto"
    ]

    private static let lightEffectAliases: [String: String] = [
        "moonlight": "Night",
        "night": "Night",
        "月光": "Night",
        "月光模式": "Night",
        "夜灯": "Night",
        "夜灯模式": "Night",
        "daylight": "Day",
        "day": "Day",
        "日光": "Day",
        "日光模式": "Day"
    ]

    /// Returns the operation adjusted to the device's limits, or nil when the device cannot perform it.
    public static func normalize(_ operation: IntentOperation, for device: SmartDevice) -> IntentOperation? {
        switch (operation, device.kind) {
        case (.power(let on), .plug(let s)):
            guard s.powerWritable else { return nil }
            if s.switchEntityId.hasPrefix("button."), !on {
                return nil
            }
            return operation

        case (.power, .light(let s)):
            return s.powerWritable ? operation : nil
        case (.power, .climate(let s)):
            return s.powerWritable ? operation : nil
        case (.power, .fan(let s)):
            return s.powerWritable ? operation : nil
        case (.power, .camera(let s)):
            return s.powerWritable ? operation : nil
        case (.power, .vacuum(let s)):
            return s.actionsWritable ? operation : nil
        case (.power, .appliance(let s)):
            return s.powerWritable ? operation : nil
        case (.power, .humidifier(let s)):
            return s.powerWritable ? operation : nil
        case (.power(let on), .valve(let s)):
            return on ? (s.openWritable ? operation : nil) : (s.closeWritable ? operation : nil)
        case (.power, .tv(let s)):
            return s.powerWritable ? operation : nil
        case (.power(let on), .cover(let s)):
            return (on ? (s.openDescription != nil || s.positionWritable) : (s.closeDescription != nil || s.positionWritable)) ? operation : nil
        case (.coverPosition(let percent), .cover(let s)):
            let clamped = max(0, min(100, percent))
            if s.positionWritable || (clamped == 100 && s.openDescription != nil) || (clamped == 0 && s.closeDescription != nil) {
                return .coverPosition(clamped)
            }
            return nil

        case (.brightness(let percent), .light(let s)):
            guard s.brightnessWritable else { return nil }
            return .brightness(min(100, max(1, percent)))

        case (.colorTemperature(let kelvin), .light(let s)):
            guard s.colorWritable, kelvin > 0 else { return nil }
            return .colorTemperature(min(s.maxKelvin, max(s.minKelvin, kelvin)))

        case (.lightEffect(let raw), .light(let s)):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let canonical = lightEffectAliases[trimmed.lowercased()] ?? lightEffectAliases[trimmed] ?? trimmed
            guard let matched = s.availableEffects.first(where: {
                $0.caseInsensitiveCompare(canonical) == .orderedSame
            }) else {
                return nil
            }
            return .lightEffect(matched)

        case (.hvacMode(let raw), .climate(let s)):
            guard !s.availableModes.isEmpty else { return nil }
            let lowered = raw.lowercased()
            let mode = hvacModeAliases[lowered] ?? lowered
            if mode == "off" || s.availableModes.contains(mode) {
                return .hvacMode(mode)
            }
            // HA climate entities expose "heat_cool" where users say "auto".
            if mode == "auto", s.availableModes.contains("heat_cool") {
                return .hvacMode("heat_cool")
            }
            return nil

        case (.targetTemperature(let t), .climate(let s)):
            guard s.temperatureWritable, t.isFinite else { return nil }
            return .targetTemperature(min(s.maxTemp, max(s.minTemp, t)))

        case (.brightnessStep(let delta), .light(let s)):
            guard s.brightnessWritable else { return nil }
            let base = s.isOn ? (s.brightnessPercent ?? 100) : 0
            // The model's step is untrusted and may be `Int.max` (`clampedInt`); bound it before
            // adding so `base + delta` cannot overflow and trap.
            let step = min(100, max(-100, delta))
            return .brightness(min(100, max(1, base + step)))

        case (.temperatureStep(let delta), .climate(let s)):
            guard s.temperatureWritable, delta.isFinite else { return nil }
            return .targetTemperature(min(s.maxTemp, max(s.minTemp, s.targetTemperature + delta)))

        case (.fanPercentage(let percent), .fan(let s)) where s.speedWritable && s.percentage != nil:
            return .fanPercentage(max(1, min(100, percent)))

        case (.fanSpeed(let raw), .fan(let s)):
            return FanSpeedMatcher.match(raw, in: s.availablePresetModes).map(IntentOperation.fanSpeed)

        case (.fanSpeed(let raw), .climate(let s)):
            return FanSpeedMatcher.match(raw, in: s.availableFanModes).map(IntentOperation.fanSpeed)

        // 「自动模式」 parses as hvacMode(auto); on a fan that means its Auto preset,
        // not an HVAC mode (#98).
        case (.hvacMode(let raw), .fan(let s)) where raw.lowercased() == "auto":
            return FanSpeedMatcher.match("auto", in: s.availablePresetModes).map(IntentOperation.fanSpeed)

        case (.oscillation, .fan(let s)) where s.swingWritable && s.isOscillating != nil:
            return operation

        default:
            return nil
        }
    }

    public static func normalizedSceneName(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Keeps only intents whose target exists and whose operation is valid for it, clamping numeric values.
    public static func sanitize(
        _ intents: [DeviceIntent],
        devices: [SmartDevice],
        scenes: [HomeScene]
    ) -> [DeviceIntent] {
        let deviceById = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let sceneIds = Set(scenes.map(\.id))
        var result: [DeviceIntent] = []
        for intent in intents {
            if intent.operation == .activateScene {
                if sceneIds.contains(intent.targetId) { result.append(intent) }
                continue
            }
            guard let device = deviceById[intent.targetId],
                  let op = normalize(intent.operation, for: device) else { continue }
            let normalized = DeviceIntent(targetId: device.id, operation: op)
            if !result.contains(normalized) { result.append(normalized) }
        }
        return result
    }
}

// MARK: - Human-Readable Receipts

public enum IntentReply {
    public static func describe(
        _ intents: [DeviceIntent],
        devices: [SmartDevice],
        scenes: [HomeScene]
    ) -> String {
        let nameById = Dictionary(
            devices.map { ($0.id, $0.name) } + scenes.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let momentaryIds = Set(devices.filter(\.isMomentaryButton).map(\.id))
        var order: [(key: String, op: IntentOperation, isMomentaryTrigger: Bool)] = []
        var targetsByOp: [String: [String]] = [:]
        for intent in intents {
            let isMomentaryTrigger: Bool = {
                if case .power(true) = intent.operation, momentaryIds.contains(intent.targetId) {
                    return true
                }
                return false
            }()
            let key = isMomentaryTrigger ? "momentaryTrigger" : String(describing: intent.operation)
            if targetsByOp[key] == nil { order.append((key, intent.operation, isMomentaryTrigger)) }
            targetsByOp[key, default: []].append(nameById[intent.targetId] ?? intent.targetId)
        }
        let isEn = L10n.isEnglish
        let clauses = order.map { entry -> String in
            let op = entry.op
            let names = targetsByOp[entry.key] ?? []
            let sep = isEn ? ", " : "、"
            let joined = names.count > 3
                ? names.prefix(3).joined(separator: sep) + L10n.format(
                    " 等 %@ 台", " (+%@ more)", String(isEn ? names.count - 3 : names.count)
                )
                : names.joined(separator: sep)
            if entry.isMomentaryTrigger {
                return L10n.format("触发%@", "Triggered %@", joined)
            }
            switch op {
            case .power(true): return L10n.format("打开%@", "Turned on %@", joined)
            case .power(false): return L10n.format("关闭%@", "Turned off %@", joined)
            case .brightness(let b): return L10n.format("%@亮度调至 %@%", "Set %@ brightness to %@%", joined, String(b))
            case .colorTemperature(let k): return L10n.format("%@色温调至 %@K", "Set %@ color temp to %@K", joined, String(k))
            case .lightEffect(let e):
                return L10n.format("%@切换为%@模式", "Switched %@ to %@ mode", joined, SmartDevice.localizeEffect(e))
            case .hvacMode(let m):
                return L10n.format("%@切换为%@", "Switched %@ to %@", joined, SmartDevice.localizeHVACMode(m))
            case .targetTemperature(let t):
                let temperature = formatTemperature(L10n.temperatureNumber(t)) + L10n.temperatureSymbol
                return L10n.format("%@设为 %@", "Set %@ to %@", joined, temperature)
            case .activateScene: return L10n.format("执行场景「%@」", "Activated scene \"%@\"", joined)
            case .fanPercentage(let percent):
                return L10n.format("%@风速调为 %@%", "Set %@ fan speed to %@%", joined, String(percent))
            case .coverPosition(let percent):
                if percent == 0 { return L10n.format("关闭%@", "Closed %@", joined) }
                if percent == 100 { return L10n.format("打开%@", "Opened %@", joined) }
                return L10n.format("%@开至 %@%", "Set %@ to %@%", joined, String(percent))
            case .fanSpeed(let v):
                let label = fanSpeedLabel(v)
                let spaced = !isEn && label.first?.isNumber == true ? " " + label : label
                return L10n.format("%@风速调为%@", "Set %@ fan speed to %@", joined, spaced)
            case .oscillation(let on):
                return on
                    ? L10n.format("%@开启摇头", "Enabled oscillation on %@", joined)
                    : L10n.format("%@关闭摇头", "Disabled oscillation on %@", joined)
            case .brightnessStep(let d):
                return d >= 0
                    ? L10n.format("%@亮度调高 %@%", "Increased %@ brightness by %@%", joined, String(d.magnitude))
                    : L10n.format("%@亮度调低 %@%", "Decreased %@ brightness by %@%", joined, String(d.magnitude))
            case .temperatureStep(let d):
                let delta = L10n.temperatureUnit == .fahrenheit ? abs(d) * 9 / 5 : abs(d)
                let temperature = formatTemperature(delta) + L10n.temperatureSymbol
                return d >= 0
                    ? L10n.format("%@温度调高 %@", "Increased %@ temp by %@", joined, temperature)
                    : L10n.format("%@温度调低 %@", "Decreased %@ temp by %@", joined, temperature)
            }
        }
        if clauses.isEmpty { return "" }
        return isEn ? clauses.joined(separator: "; ") : L10n.tr("已", "") + clauses.joined(separator: "，")
    }

    /// "Level3" → "3 档"，"high" → "高档"；其余原样返回。
    public static func fanSpeedLabel(_ raw: String) -> String {
        let lowered = raw.lowercased()
        if lowered.hasPrefix("level"), let n = Int(lowered.dropFirst(5)) {
            return L10n.format("%@ 档", "Level %@", String(n))
        }
        switch lowered {
        case "low": return L10n.tr("低档", "Low")
        case "medium", "middle", "mid": return L10n.tr("中档", "Medium")
        case "high": return L10n.tr("高档", "High")
        case "auto": return L10n.tr("自动", "Auto")
        case "silent": return L10n.tr("静音", "Silent")
        case "sleep": return L10n.tr("睡眠", "Sleep")
        case "favorite", "favourite": return L10n.tr("最爱", "Favorite")
        case "manual": return L10n.tr("手动", "Manual")
        default: return raw
        }
    }

    /// Formats 26 → "26" and 25.5 → "25.5"; URL-command replies and assistant text share one style.
    public static func formatTemperature(_ t: Double) -> String {
        if let exact = DeviceSynthesizer.roundedInt(t), Double(exact) == t {
            return String(exact)
        }
        return String(format: "%.1f", t)
    }
}

// MARK: - Device State Summary (used by AssistantDiffPreview)

public enum IntentCatalog {
    static func stateSummary(_ device: SmartDevice) -> String {
        guard device.isOnline else { return "离线" }
        switch device.kind {
        case .light(let s):
            let effects = s.availableEffects
                .map { PromptText.cleanField($0, limit: PromptText.optionLimit) }
                .filter { !$0.isEmpty }
            let effectList = effects.isEmpty ? "" : " 可用模式:\(effects.joined(separator: "/"))"
            guard s.isOn else { return "关" + effectList }
            let bri = s.brightnessPercent.map { " 亮度\($0)%" } ?? ""
            let eff = s.currentEffect
                .map { PromptText.cleanField($0, limit: PromptText.optionLimit) }
                .flatMap { $0.isEmpty ? nil : " 当前:\($0)" } ?? ""
            return "开\(bri)\(eff)\(effectList)"
        case .climate(let s):
            let modes = s.availableModes
                .map { PromptText.cleanField($0, limit: PromptText.optionLimit) }
                .filter { !$0.isEmpty }
                .joined(separator: "/")
            let range = "\(IntentReply.formatTemperature(s.minTemp))-\(IntentReply.formatTemperature(s.maxTemp))°C"
            let currentMode = PromptText.cleanField(s.hvacMode, limit: PromptText.optionLimit)
            let current = (s.isOn && s.hvacMode != "off")
                ? "\(currentMode) \(IntentReply.formatTemperature(s.targetTemperature))°C"
                : "关"
            let fanModes = s.availableFanModes
                .map { PromptText.cleanField($0, limit: PromptText.optionLimit) }
                .filter { !$0.isEmpty }
            let fan = fanModes.isEmpty ? "" : " 可选风速:\(fanModes.joined(separator: "/"))"
            return "\(current) 可用模式:\(modes) 温度范围:\(range)\(fan)"
        case .fan(let s):
            var out = s.isOn ? "开" : "关"
            if s.isOn, let preset = s.presetMode.map({ PromptText.cleanField($0, limit: PromptText.optionLimit) }), !preset.isEmpty {
                out += " 风速:\(preset)"
            }
            let presets = s.availablePresetModes
                .map { PromptText.cleanField($0, limit: PromptText.optionLimit) }
                .filter { !$0.isEmpty }
            if !presets.isEmpty { out += " 可选风速:\(presets.joined(separator: "/"))" }
            if s.isOscillating != nil { out += " 摇头:\(s.isOscillating == true ? "开" : "关")" }
            return out
        case .plug(let s): return s.isOn ? "开" : "关"
        case .vacuum(let s): return s.isCleaning ? "清扫中" : "待机"
        case .tv(let s):
            if s.state == "off" || s.state == "standby" { return "关" }
            let src = s.currentSource
                .map { PromptText.cleanField($0, limit: PromptText.optionLimit) }
                .flatMap { $0.isEmpty ? nil : " \($0)" } ?? ""
            return "开\(src) 音量\(s.volumePercent)%"
        case .camera(let s):
            return s.isOn ? "开" : "关"
        case .speaker, .fridge, .sensor, .generic: return ""
        case .cover(let s):
            if let pos = s.positionPercent { return "开\(pos)%" }
            return "未知"
        case .appliance(let s):
            var parts: [String] = [s.isOn ? "开" : "关"]
            if let current = s.currentTemperature {
                parts.append("\(IntentReply.formatTemperature(current))°C")
            }
            if let target = s.targetTemperature {
                parts.append("目标\(IntentReply.formatTemperature(target))°C")
            }
            if let mode = s.currentMode.map({ PromptText.cleanField($0, limit: PromptText.optionLimit) }), !mode.isEmpty {
                parts.append(mode)
            }
            return parts.joined(separator: " ")
        case .humidifier(let s):
            var parts: [String] = [s.isOn ? "开" : "关"]
            if let target = s.targetHumidity { parts.append("目标湿度\(target)%") }
            if let current = s.currentHumidity.flatMap(DeviceSynthesizer.roundedInt) { parts.append("当前湿度\(current)%") }
            if let mode = s.currentMode.map({ PromptText.cleanField($0, limit: PromptText.optionLimit) }), !mode.isEmpty {
                parts.append(mode)
            }
            return parts.joined(separator: " ")
        case .valve(let s):
            return s.isOpen ? "开" : "关"
        }
    }
}

// MARK: - Fan Speed Matching

/// Maps spoken speed words (高/中/低/自动, high/medium/low/auto) onto whatever option names the device
/// exposes ("Level1…3", "low/medium/high", "静音"…). Exact names win; otherwise rank among the plain
/// speed levels (first = low, middle = medium, last = high).
public enum FanSpeedMatcher {
    private enum Level { case low, medium, high, auto, sleep, favorite }

    private static let spoken: [(Level, [String])] = [
        (.auto, ["auto", "自动"]),
        (.sleep, ["sleep", "睡眠", "silent", "静音"]),
        (.favorite, ["favorite", "favourite", "最爱", "manual", "手动"]),
        (.high, ["high", "高", "大", "强", "max", "最大", "strong"]),
        (.medium, ["medium", "middle", "mid", "中"]),
        (.low, ["low", "低", "小", "弱", "min", "最小", "微"])
    ]
    private static let optionHints: [Level: [String]] = [
        .auto: ["auto", "自动"],
        .sleep: ["sleep", "睡眠", "silent", "静音"],
        .favorite: ["favorite", "favourite", "最爱", "manual", "手动"],
        .high: ["high", "strong", "高", "强"],
        .medium: ["medium", "middle", "mid", "中"],
        .low: ["low", "低", "弱"]
    ]
    /// Options that are modes rather than speed levels, so they never take part in rank matching.
    private static let nonLevelHints = ["auto", "自动", "sleep", "睡眠", "silent", "静音", "natural", "nature", "自然", "smart", "智能", "favorite", "favourite", "最爱"]

    public static func match(_ raw: String, in options: [String]) -> String? {
        let wanted = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty, !options.isEmpty else { return nil }
        if let exact = options.first(where: { $0.caseInsensitiveCompare(wanted) == .orderedSame }) { return exact }

        let lowered = wanted.lowercased()
        guard let level = spoken.first(where: { $0.1.contains(where: { lowered == $0 || lowered.hasPrefix($0) }) })?.0 else {
            return nil
        }
        if let named = options.first(where: { opt in optionHints[level]!.contains { opt.lowercased().contains($0) } }) {
            return named
        }
        let levels = options.filter { opt in !nonLevelHints.contains { opt.lowercased().contains($0) } }
        guard !levels.isEmpty else { return nil }
        switch level {
        case .low: return levels.first
        case .high: return levels.last
        case .medium: return levels[levels.count / 2]
        case .auto, .sleep, .favorite: return nil
        }
    }
}
