import Foundation

public enum LocalIntentMissReason: String, Equatable, Sendable {
    case unknownDevice, unsupportedAction, unrecognizedPhrasing
}

public enum LocalIntentParseOutcome: Equatable, Sendable {
    case matched(IntentPlan)
    case missed(LocalIntentMissReason)
    public var plan: IntentPlan? { if case .matched(let plan) = self { return plan }; return nil }
}

/// Deterministic, zero-network parser for short Chinese and English home commands.
/// Every recognized phrase is consumed from the utterance; any leftover text means the
/// command has parts this parser does not understand, so it returns nil and the model takes over.
public enum LocalIntentParser {
    private static let consumed: Character = "\u{1F}"

    private static let powerVerbs: [String: Bool] = [
        "打开": true, "开启": true, "开": true, "拉开": true, "拉起": true,
        "关闭": false, "关掉": false, "关上": false, "熄灭": false, "熄掉": false, "关": false, "拉上": false, "合上": false
    ]

    private static let coverPositionWords: [String: Int] = [
        "开到一半": 50, "拉到一半": 50, "开一半": 50, "拉一半": 50, "半开": 50
    ]

    private static let brightnessWords: [String: Int] = [
        "调暗": 20, "变暗": 20, "最暗": 1,
        "调亮": 100, "变亮": 100, "最亮": 100
    ]

    private static let colorTemperatureWords: [String: Int] = [
        "暖光": 2700, "暖白": 2700, "暖白光": 2700, "暖色": 2700, "黄光": 2700,
        "自然光": 4000,
        "冷光": 4000, "冷白": 4000, "冷白光": 4000,
        "白光": 6500, "日光": 6500, "正白光": 6500,
        "烛光": 1900, "蜡烛光": 1900
    ]

    private static let lightEffectWords: [String: String] = [
        "月光模式": "Night", "月光灯": "Night", "月光": "Night",
        "夜灯模式": "Night", "夜灯": "Night",
        "日光模式": "Day", "日光灯": "Day"
    ]

    /// Relative brightness ("暗一点"), resolved against the light's current level.
    private static let brightnessStepWords: [String: Int] = [
        "暗一点": -20, "暗一些": -20, "暗点": -20,
        "亮一点": 20, "亮一些": 20, "亮点": 20
    ]

    /// Relative temperature words without a number ("温度低一点"); numbered ones ("调高两度") are regex-parsed.
    private static let temperatureStepWords: [String: Double] = [
        "高一点": 1, "高一些": 1, "低一点": -1, "低一些": -1,
        "热一点": 1, "冷一点": -1, "凉快一点": -1
    ]

    private static let fanSpeedWords: [String: String] = [
        "高档": "high", "三档": "high", "高速": "high", "大风": "high", "最大风": "high", "强风": "high",
        "风速调高": "high", "风速调大": "high", "风速最大": "high",
        "中档": "medium", "二档": "medium", "中速": "medium", "风速调中": "medium",
        "低档": "low", "一档": "low", "低速": "low", "小风": "low", "微风": "low", "最小风": "low",
        "风速调低": "low", "风速调小": "low", "风速最小": "low",
        "自动风": "auto", "自动档": "auto", "风速自动": "auto",
        "睡眠模式": "sleep", "睡眠档": "sleep", "静音模式": "sleep", "静音档": "sleep",
        "最爱模式": "favorite", "最爱档": "favorite", "最爱": "favorite"
    ]

    /// Longer "stop" phrases are consumed first, so "关闭摇头" never reads as 关闭 + 摇头.
    private static let oscillationWords: [String: Bool] = [
        "摇头": true, "摆头": true, "摆风": true,
        "停止摇头": false, "关闭摇头": false, "关掉摇头": false, "不要摇头": false, "别摇头": false, "不摇头": false,
        "停止摆头": false, "关闭摆头": false, "关掉摆头": false, "不要摆头": false, "别摆头": false, "不摆头": false,
        "停止摆风": false, "关闭摆风": false, "关掉摆风": false, "不要摆风": false, "别摆风": false, "不摆风": false
    ]

    private static let hvacModeWords: [String: String] = [
        "制冷": "cool", "制热": "heat", "除湿": "dry", "送风": "fan_only", "自动": "auto"
    ]

    private static let scopeWords: Set<String> = [
        "所有设备", "全部设备", "全屋设备",
        "全部", "所有", "全屋", "全家", "家里", "整个家"
    ]

    private static let categoryWords: [String: IntentDeviceCategory] = [
        "灯": .light, "灯光": .light, "电灯": .light,
        "空调": .climate,
        "暖气": .heater, "电暖器": .heater, "电暖气": .heater, "取暖器": .heater, "暖风机": .heater,
        "风扇": .fan, "电风扇": .fan, "电扇": .fan,
        "空气净化器": .airPurifier, "净化器": .airPurifier, "空净": .airPurifier,
        "新风机": .airPurifier, "新风": .airPurifier, "加湿器": .airPurifier,
        "除湿机": .dehumidifier, "香氛机": .diffuser,
        "插座": .plug,
        "扫地机": .vacuum, "扫地机器人": .vacuum,
        "电视": .tv, "电视机": .tv,
        "摄像头": .camera, "摄像机": .camera, "监控": .camera,
        "阀门": .valve, "水阀": .valve, "气阀": .valve, "燃气阀": .valve, "总阀": .valve,
        "窗帘": .cover, "布帘": .cover, "纱帘": .cover, "卷帘": .cover, "百叶窗": .cover, "开窗器": .cover, "车库门": .cover, "晾衣架": .cover
    ]

    /// Generic room words users say, mapped to room names they may correspond to in HA.
    private static let roomAliases: [String: [String]] = [
        "卧室": ["卧室", "主卧"], "主卧": ["主卧", "卧室"],
        "次卧": ["次卧", "小卧室"], "小卧室": ["小卧室", "次卧"],
        "客厅": ["客厅"], "书房": ["书房"], "厨房": ["厨房"], "阳台": ["阳台"], "餐厅": ["餐厅"],
        "卫生间": ["卫生间", "浴室"], "浴室": ["浴室", "卫生间"]
    ]

    /// Bedroom words name different rooms that contain each other's text (小卧室 contains 卧室), so as an
    /// alias they match a whole room name only. 浴室 and 卫生间 name the same room and stay substrings.
    private static let wholeNameRoomAliases: Set<String> = ["卧室", "主卧", "次卧", "小卧室"]

    private static let fillers: Set<String> = [
        "请", "帮我", "帮忙", "麻烦", "给我", "把", "将", "给", "一下", "一点", "一些",
        "吧", "了", "的", "呢", "啊", "呀", "都", "里", "模式",
        "再", "稍微", "稍", "更", "温度", "风速", "亮度", "色温",
        "调到", "调成", "调为", "调至", "设为", "设成", "设置为", "设置成", "设置", "调节", "调", "到", "为",
        "切换为", "切换到", "切到", "切为", "切成", "切换", "切", "改成", "改为"
    ]

    private static let sceneVerbs: Set<String> = ["执行", "启动", "打开", "开启", "激活", "切换到", "切换", "进入", "运行"]
    private static let sceneSuffixes = ["场景", "模式"]

    private static let ignorable = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "，。！？、；：,!?;:~～\"'“”‘’"))

    private static let tradToSimpMap: [Character: Character] = {
        let trad = Array("開關啟啓閉滅調變設為換執動進運場燈電氣機風熱涼溫濕溼乾淨掃視攝頭監閥門總鎖簾紗捲葉車庫揚聲魚寵餵煙霧應傳臥廳書廚陽臺檯衛間裡裏內頂帶環點黃藍綠紅檔擋級強靜愛搖擺別製備個盞隻條請幫煩給將兩過時鐘鍾後銷剛暫還計線轉殺發驅誘號訊壺飲飯鍋養網長報蟲爐蘇曬嗎問謝著麼")
        let simp = Array("开关启启闭灭调变设为换执动进运场灯电气机风热凉温湿湿干净扫视摄头监阀门总锁帘纱卷叶车库扬声鱼宠喂烟雾应传卧厅书厨阳台台卫间里里内顶带环点黄蓝绿红档档级强静爱摇摆别制备个盏只条请帮烦给将两过时钟钟后销刚暂还计线转杀发驱诱号讯壶饮饭锅养网长报虫炉苏晒吗问谢着么")
        precondition(trad.count == simp.count && Set(trad).count == trad.count)
        var map: [Character: Character] = [:]
        for (idx, ch) in trad.enumerated() {
            map[ch] = simp[idx]
        }
        return map
    }()

    private static let sortedSceneVerbs = sceneVerbs.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
    private static let sortedScopeWords = longestFirst(scopeWords)
    private static let sortedCategoryWords = longestFirst(Set(categoryWords.keys))
    private static let sortedOscillationWords = longestFirst(Set(oscillationWords.keys))
    private static let sortedFanSpeedWords = longestFirst(Set(fanSpeedWords.keys))
    private static let sortedCoverPositionWords = longestFirst(Set(coverPositionWords.keys))
    private static let sortedBrightnessStepWords = longestFirst(Set(brightnessStepWords.keys))
    private static let sortedTemperatureStepWords = longestFirst(Set(temperatureStepWords.keys))
    private static let sortedLightEffectWords = longestFirst(Set(lightEffectWords.keys))
    private static let sortedBrightnessWords = longestFirst(Set(brightnessWords.keys))
    private static let sortedColorTemperatureWords = longestFirst(Set(colorTemperatureWords.keys))
    private static let sortedHvacModeWords = longestFirst(Set(hvacModeWords.keys))
    private static let sortedPowerVerbs = longestFirst(Set(powerVerbs.keys))
    private static let sortedFillers = longestFirst(fillers)
    private static let sortedEnglishFillers = englishFillers.sorted { $0.count > $1.count }

    public static func toSimplifiedChinese(_ input: String) -> String {
        guard !input.isEmpty else { return input }
        if input.utf8.allSatisfy({ $0 < 128 }) { return input }
        let replaced = input.contains("裝置") ? input.replacingOccurrences(of: "裝置", with: "设备") : input
        var changed = false
        for ch in replaced where tradToSimpMap[ch] != nil {
            changed = true
            break
        }
        return changed ? String(replaced.map { tradToSimpMap[$0] ?? $0 }) : replaced
    }

    private static func normalizedText(_ utterance: String) -> String {
        let normalized = toSimplifiedChinese(utterance)
        return String(String.UnicodeScalarView(normalized.unicodeScalars.filter { !ignorable.contains($0) }))
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    static func stateQuery(in utterance: String) -> StateQuery? {
        StateQuery.parse(normalizedText(utterance))
    }

    private static let politePrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:请问一下|请问|请|帮我|麻烦你|麻烦|能不能|能否|可以|谢谢|我想要|那个(?=麻烦))+"#
    )
    private static let politeSuffixRegex = try! NSRegularExpression(pattern: #"谢谢$"#)
    private static let politeQuestionPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:请问(?:一下)?|请)?(?:可以|能不能|能否)"#
    )
    private static let politeActionPrefixRegex = try! NSRegularExpression(
        pattern: #"^(?:把|将|打开|开启|关闭|关掉|关上|开|关|调|设|切)"#
    )

    static func removingPoliteWrappers(_ text: String) -> String {
        let strippedPrefix = politePrefixRegex.stringByReplacingMatches(
            in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: ""
        )
        return politeSuffixRegex.stringByReplacingMatches(
            in: strippedPrefix, range: NSRange(location: 0, length: (strippedPrefix as NSString).length), withTemplate: ""
        )
    }

    static func isPoliteActionQuestion(_ text: String) -> Bool {
        let action = removingPoliteWrappers(text)
        guard action.hasSuffix("吗"),
              politeQuestionPrefixRegex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil else {
            return false
        }
        return politeActionPrefixRegex.firstMatch(in: action, range: NSRange(location: 0, length: (action as NSString).length)) != nil
    }

    // MARK: - Entry Point

    public static func parse(
        _ utterance: String,
        devices: [SmartDevice],
        scenes: [HomeScene],
        panelRoom: BareCategoryCommand.Room? = nil,
        usageOrder: [String] = []
    ) -> IntentPlan? {
        var miss: LocalIntentMissReason = .unrecognizedPhrasing
        return parseCore(utterance, devices: devices, scenes: scenes, panelRoom: panelRoom, usageOrder: usageOrder, syllables: PanelSearch.Pinyin.syllables, miss: &miss)
    }

    public static func parseWithDiagnostic(
        _ utterance: String,
        devices: [SmartDevice],
        scenes: [HomeScene],
        panelRoom: BareCategoryCommand.Room? = nil,
        usageOrder: [String] = [],
        syllables: (String) -> [String]? = PanelSearch.Pinyin.syllables
    ) -> LocalIntentParseOutcome {
        var miss: LocalIntentMissReason = .unrecognizedPhrasing
        if let plan = parseCore(utterance, devices: devices, scenes: scenes, panelRoom: panelRoom, usageOrder: usageOrder, syllables: syllables, miss: &miss) {
            return .matched(plan)
        }
        return .missed(miss)
    }

    private static func parseCore(
        _ utterance: String,
        devices: [SmartDevice],
        scenes: [HomeScene],
        panelRoom: BareCategoryCommand.Room?,
        usageOrder: [String],
        syllables: (String) -> [String]?,
        miss: inout LocalIntentMissReason
    ) -> IntentPlan? {
        let text = normalizedText(utterance)
        guard !text.isEmpty else { return nil }
        if let query = StateQuery.parse(text) {
            if let plan = query.answer(devices: devices) { return plan }
            recordMiss(&miss, .unknownDevice); return nil
        }
        let politeAction = removingPoliteWrappers(text)
        let deviceText = isPoliteActionQuestion(text) ? String(politeAction.dropLast()) : politeAction

        if !scenes.isEmpty {
            let rawSceneCore = strippedRawSceneText(utterance)
            let sceneCore = strippedSceneText(text)
            let rawExactScenes = scenes.filter { !$0.name.isEmpty && strippedRawSceneText($0.name) == rawSceneCore }
            if rawExactScenes.count == 1, let scene = rawExactScenes.first {
                return scenePlan(scene)
            }
            if rawExactScenes.isEmpty {
                let exactScenes = scenes.filter { !$0.name.isEmpty && strippedSceneText($0.name) == sceneCore }
                if exactScenes.count == 1, let scene = exactScenes.first {
                    return scenePlan(scene)
                }
            }
        }
        if let plan = parseDeviceCommand(
            text,
            rawUtterance: utterance,
            devices: devices,
            scenes: scenes,
            panelRoom: panelRoom,
            usageOrder: usageOrder,
            syllables: syllables,
            miss: &miss
        ) {
            return plan
        }
        if deviceText != text,
           let plan = parseDeviceCommand(
               deviceText, rawUtterance: utterance, devices: devices, scenes: scenes,
               panelRoom: panelRoom, usageOrder: usageOrder, syllables: syllables, miss: &miss
           ) {
            return plan
        }
        if !scenes.isEmpty {
            let sceneCore = strippedSceneText(text)
            if sceneCore.count >= 2 {
                let rawSceneCore = strippedRawSceneText(utterance)
                let rawContaining = scenes.filter { !$0.name.isEmpty && strippedRawSceneText($0.name).contains(rawSceneCore) }
                if rawContaining.count == 1, let scene = rawContaining.first {
                    return sceneConfirmationPlan(scene)
                }
                if rawContaining.isEmpty {
                    let containing = scenes.filter { !$0.name.isEmpty && strippedSceneText($0.name).contains(sceneCore) }
                    if containing.count == 1, let scene = containing.first {
                        return sceneConfirmationPlan(scene)
                    }
                }
            }
        }
        if utterance.unicodeScalars.contains(where: { $0.isASCII && CharacterSet.letters.contains($0) }) {
            return parseEnglishCommand(
                utterance,
                devices: devices,
                scenes: scenes,
                panelRoom: panelRoom,
                usageOrder: usageOrder,
                syllables: syllables,
                miss: &miss
            )
        }
        return nil
    }

    private static func recordMiss(_ current: inout LocalIntentMissReason, _ next: LocalIntentMissReason) {
        let rank: (LocalIntentMissReason) -> Int = { $0 == .unsupportedAction ? 2 : ($0 == .unknownDevice ? 1 : 0) }
        if rank(next) > rank(current) { current = next }
    }

    private static func scenePlan(_ scene: HomeScene) -> IntentPlan {
        let intents = [DeviceIntent(targetId: scene.id, operation: .activateScene)]
        return IntentPlan(
            intents: intents,
            reply: IntentReply.describe(intents, devices: [], scenes: [scene]),
            source: .local
        )
    }

    private static func sceneConfirmationPlan(_ scene: HomeScene) -> IntentPlan {
        let intents = [DeviceIntent(targetId: scene.id, operation: .activateScene)]
        return IntentPlan(
            intents: [],
            reply: ModelActionPolicy.confirmationReply(ranReply: nil),
            source: .local,
            suggestions: ModelActionPolicy.confirmationChips(
                for: intents,
                probability: nil,
                idPrefix: "confirm",
                devices: [],
                scenes: [scene]
            )
        )
    }

    private static func strippedRawSceneText(_ raw: String) -> String {
        let cleaned = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !ignorable.contains($0) }))
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        var chars = Array(cleaned)
        var normChars = Array(toSimplifiedChinese(cleaned))
        let normJoined = String(normChars)
        for verb in sortedSceneVerbs where normJoined.hasPrefix(verb) {
            chars.removeFirst(verb.count)
            normChars.removeFirst(verb.count)
            break
        }
        let normAfterVerb = String(normChars)
        for suffix in sceneSuffixes where normAfterVerb.hasSuffix(suffix) && chars.count > suffix.count {
            chars.removeLast(suffix.count)
            break
        }
        return String(chars)
    }

    private static func strippedSceneText(_ raw: String) -> String {
        let normalized = toSimplifiedChinese(raw)
        var s = String(String.UnicodeScalarView(normalized.unicodeScalars.filter { !ignorable.contains($0) }))
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        for verb in sortedSceneVerbs where s.hasPrefix(verb) {
            s.removeFirst(verb.count)
            break
        }
        for suffix in sceneSuffixes where s.hasSuffix(suffix) && s.count > suffix.count {
            s.removeLast(suffix.count)
        }
        return s
    }

    // MARK: - Device Commands

    private static func parseDeviceCommand(
        _ text: String,
        rawUtterance: String,
        devices: [SmartDevice],
        scenes: [HomeScene],
        panelRoom: BareCategoryCommand.Room?,
        usageOrder: [String],
        syllables: (String) -> [String]?,
        miss: inout LocalIntentMissReason
    ) -> IntentPlan? {
        var rest = text
        var ops: [IntentOperation] = extractNumericOperations(&rest)

        // 1. Device names (full name such as 书房台灯, or name without room prefix such as 台灯)
        let deviceById = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var matchedEntries: [[DevicePhraseCandidate]] = []
        for (phrase, candidates) in devicePhrases(devices) where consume(phrase, from: &rest) {
            matchedEntries.append(candidates)
        }

        // 2. Rooms, scope, and category words
        let roomWords = Set(devices.map { toSimplifiedChinese($0.roomName) }).union(roomAliases.keys).filter { !$0.isEmpty }
        let matchedRooms = longestFirst(roomWords).filter { consume($0, from: &rest) }
        let hasScope = !sortedScopeWords.filter { consume($0, from: &rest) }.isEmpty
        let categories = Set(sortedCategoryWords.filter { consume($0, from: &rest) }.compactMap { categoryWords[$0] })

        // 3. Operation words (phrases that contain power verbs or 调高/调低 go first)
        for word in sortedOscillationWords where consume(word, from: &rest) {
            ops.append(.oscillation(oscillationWords[word]!))
        }
        for word in sortedFanSpeedWords where consume(word, from: &rest) {
            ops.append(.fanSpeed(fanSpeedWords[word]!))
        }
        for word in sortedCoverPositionWords where consume(word, from: &rest) {
            ops.append(.coverPosition(coverPositionWords[word]!))
        }
        for word in sortedBrightnessStepWords where consume(word, from: &rest) {
            ops.append(.brightnessStep(brightnessStepWords[word]!))
        }
        for word in sortedTemperatureStepWords where consume(word, from: &rest) {
            ops.append(.temperatureStep(temperatureStepWords[word]!))
        }
        for word in sortedLightEffectWords where consume(word, from: &rest) {
            ops.append(.lightEffect(lightEffectWords[word]!))
        }
        for word in sortedBrightnessWords where consume(word, from: &rest) {
            ops.append(.brightness(brightnessWords[word]!))
        }
        for word in sortedColorTemperatureWords where consume(word, from: &rest) {
            ops.append(.colorTemperature(colorTemperatureWords[word]!))
        }
        for word in sortedHvacModeWords where consume(word, from: &rest) {
            ops.append(.hvacMode(hvacModeWords[word]!))
        }
        for word in sortedPowerVerbs where consume(word, from: &rest) {
            ops.append(.power(powerVerbs[word]!))
        }

        // 4. Fillers, then anything left over means we don't understand the utterance
        for word in sortedFillers {
            _ = consume(word, from: &rest)
        }
        var roomDeviceIds: Set<String> = []
        for word in matchedRooms {
            guard let ids = deviceIds(inRoom: word, devices: devices, panelRoom: panelRoom) else {
                return nil
            }
            roomDeviceIds.formUnion(ids)
        }
        let leftover = rest.split(separator: consumed).map(String.init).filter { !$0.isEmpty }
        if !leftover.isEmpty {
            if matchedEntries.isEmpty, !ops.isEmpty, leftover.count == 1,
               let fuzzy = matchPinyinOrHomophone(query: leftover[0], devices: devices, roomDeviceIds: roomDeviceIds, syllables: syllables) {
                matchedEntries.append(fuzzy)
                rest = String(consumed)
            } else {
                if reconcile(ops) != nil, matchedEntries.isEmpty, leftover.count == 1, isLikelyUnknownDevice(leftover[0], english: false) {
                    recordMiss(&miss, .unknownDevice)
                }
                return nil
            }
        }

        guard let ops = reconcile(ops) else { return nil }
        let isTurningOff = ops == [.power(false)]
        var targetIds: [String] = []
        var mustAcceptAll: Set<String> = []

        if !matchedEntries.isEmpty {
            for candidates in matchedEntries {
                let preScript = disambiguateDeviceScriptCollision(candidates, rawUtterance: rawUtterance)
                let initialCandidates = preScript.isEmpty ? candidates : preScript
                let narrowedCandidates = matchedRooms.isEmpty
                    ? initialCandidates
                    : initialCandidates.filter { roomDeviceIds.contains($0.id) }
                guard !narrowedCandidates.isEmpty else { recordMiss(&miss, .unknownDevice); return nil }
                let roomResolvedIds = Set(disambiguateRoomDevices(
                    narrowedCandidates.compactMap { deviceById[$0.id] },
                    panelRoom: panelRoom
                ))
                let roomResolvedCandidates = narrowedCandidates.filter { roomResolvedIds.contains($0.id) }
                guard !roomResolvedCandidates.isEmpty else { return nil }
                let finalCandidates = disambiguateDeviceScriptCollision(roomResolvedCandidates, rawUtterance: rawUtterance)
                guard !finalCandidates.isEmpty else { return nil }
                let isFullMatch = finalCandidates.contains { $0.isFull }
                if !isFullMatch && finalCandidates.count != 1 && !hasScope { return nil }
                for c in finalCandidates {
                    if !targetIds.contains(c.id) { targetIds.append(c.id) }
                    if isFullMatch { mustAcceptAll.insert(c.id) }
                }
                if !isFullMatch, finalCandidates.count == 1, let only = finalCandidates.first {
                    mustAcceptAll.insert(only.id)
                }
            }
        } else {
            let implied = impliedCategories(for: ops)
            let wanted = categories.isEmpty ? implied : categories
            if wanted == nil && !isTurningOff { return nil }
            guard hasScope || !matchedRooms.isEmpty || wanted != nil else { return nil }

            if let bare = bareCategoryOutcome(
                ops: ops,
                wanted: wanted,
                hasScope: hasScope,
                hasRoomWord: !matchedRooms.isEmpty,
                devices: devices,
                scenes: scenes,
                panelRoom: panelRoom,
                usageOrder: usageOrder
            ) {
                switch bare {
                case .plan(let plan): return plan
                case .targets(let ids): targetIds = ids
                }
            } else {
                // "再暗一点" with no target means "the light that is on", never a dark one.
                let onlyActive = ops.allSatisfy(\.isRelative)
                let candidates = devices.filter { dev in
                    let category = IntentDeviceCategory(dev)
                    guard dev.isOnline, category.isAssistantControllable, dev.kind.acceptsControlWrites else { return false }
                    if category == .valve && !(wanted?.contains(.valve) ?? false) { return false }
                    if category == .cover && !(wanted?.contains(.cover) ?? false) { return false }
                    if onlyActive && !dev.isActiveOn { return false }
                    if !matchedRooms.isEmpty && !roomDeviceIds.contains(dev.id) { return false }
                    if let wanted, !wanted.contains(category) { return false }
                    return true
                }
                if candidates.isEmpty { recordMiss(&miss, .unknownDevice); return nil }
                // A bare category ("打开空调") is only unambiguous when the home has exactly one such device;
                // relative adjustments ("再暗一点") intentionally apply to all currently-on matching devices.
                if !onlyActive && !hasScope && matchedRooms.isEmpty && candidates.count != 1 { return nil }
                targetIds = candidates.map(\.id)
            }
        }

        var intents: [DeviceIntent] = []
        for id in targetIds {
            guard let device = deviceById[id] else { return nil }
            let normalized = ops.compactMap { IntentValidator.normalize($0, for: device) }
            guard normalized.count == ops.count else {
                if mustAcceptAll.contains(id) { recordMiss(&miss, .unsupportedAction); return nil }
                continue
            }
            intents.append(contentsOf: normalized.map { DeviceIntent(targetId: id, operation: $0) })
        }
        guard !intents.isEmpty else { recordMiss(&miss, .unsupportedAction); return nil }

        return IntentPlan(
            intents: intents,
            reply: IntentReply.describe(intents, devices: devices, scenes: scenes),
            source: .local
        )
    }

    // MARK: - Helpers

    private enum BareCategoryOutcome {
        case plan(IntentPlan)
        case targets([String])
    }

    /// GLOSSARY `BareCategoryCommand`: a command that names only a category. Closing looks at the
    /// devices that are on right now and opening at the ones that are off, so "关灯" never touches a
    /// lamp that is already off and "开灯" never offers one that is already lit. Nil means the
    /// utterance is not a bare-category command this rule can answer.
    private static func bareCategoryOutcome(
        ops: [IntentOperation],
        wanted: Set<IntentDeviceCategory>?,
        hasScope: Bool,
        hasRoomWord: Bool,
        devices: [SmartDevice],
        scenes: [HomeScene],
        panelRoom: BareCategoryCommand.Room?,
        usageOrder: [String]
    ) -> BareCategoryOutcome? {
        guard ops.count == 1,
              let operation = ops.first,
              !hasScope,
              !hasRoomWord,
              let wanted,
              wanted.count == 1,
              let category = wanted.first else { return nil }
        let direction: BareCategoryCommand.Direction
        switch operation {
        case .power(false): direction = .close
        case .power(true): direction = .open
        default: return nil
        }
        let allControllable = devices.filter { dev in
            let deviceCategory = IntentDeviceCategory(dev)
            return deviceCategory.isAssistantControllable && wanted.contains(deviceCategory)
        }
        let sameCategory = allControllable.filter(\.isOnline)
        if let panelRoom, !panelRoom.id.isEmpty {
            let roomControllable = allControllable.filter { $0.roomId == panelRoom.id }
            if !roomControllable.isEmpty, roomControllable.allSatisfy({ !$0.isOnline }) {
                return .plan(IntentPlan(
                    intents: [],
                    reply: offlineBareCategoryReply(category: category, room: panelRoom.name),
                    source: .local
                ))
            }
        }
        if !allControllable.isEmpty, sameCategory.isEmpty {
            return .plan(IntentPlan(
                intents: [],
                reply: offlineBareCategoryReply(category: category, room: nil),
                source: .local
            ))
        }
        // The open rule starts when the home has more than one device of the category: a single one
        // stays unambiguous and keeps the existing direct behavior.
        if direction == .open, sameCategory.count <= 1 { return nil }
        // What is on answers a close and what is off answers an open, even when the device cannot
        // perform the operation (#273 review).
        let affected = sameCategory.filter {
            direction == .close ? $0.isActiveOn : !$0.isActiveOn
        }
        let switchable = affected.filter { IntentValidator.normalize(operation, for: $0) != nil }
        if !affected.isEmpty, switchable.isEmpty {
            return .plan(IntentPlan(
                intents: [],
                reply: BareCategoryCommand.blockedReply(direction: direction, category: category),
                source: .local
            ))
        }
        switch BareCategoryCommand.resolve(candidates: switchable, panelRoom: panelRoom, usageOrder: usageOrder) {
        case .none(let room):
            return .plan(IntentPlan(
                intents: [],
                reply: BareCategoryCommand.answerReply(
                    direction: direction,
                    category: category,
                    room: room
                ),
                source: .local
            ))
        case .candidates(let candidates):
            return .plan(IntentPlan(
                intents: [],
                reply: BareCategoryCommand.choiceReply(direction: direction, candidates),
                source: .local,
                suggestions: BareCategoryCommand.suggestions(
                    direction: direction,
                    candidates: candidates,
                    devices: devices,
                    scenes: scenes
                )
            ))
        case .run(let targets):
            return .targets(targets.map(\.id))
        }
    }

    private static func offlineBareCategoryReply(category: IntentDeviceCategory, room: String?) -> String {
        let noun = category.spokenNoun
        guard let room, !room.isEmpty else {
            return L10n.format("%@当前离线", "The %@ are offline", noun)
        }
        return L10n.format(
            "%@的%@当前离线",
            "The %@ %@ are offline",
            L10n.displayRoomName(room),
            noun
        )
    }

    private struct DevicePhraseCandidate {
        let id: String
        let rawPhrase: String
        let isFull: Bool
    }

    private static func cleanRawText(_ raw: String) -> String {
        String(String.UnicodeScalarView(raw.unicodeScalars.filter { !ignorable.contains($0) }))
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private static func devicePhrases(_ devices: [SmartDevice]) -> [(String, [DevicePhraseCandidate])] {
        var full: [String: [DevicePhraseCandidate]] = [:]
        var base: [String: [DevicePhraseCandidate]] = [:]
        for dev in devices where !dev.name.isEmpty {
            let rawName = cleanRawText(dev.name)
            let rawRoom = cleanRawText(dev.roomName)
            let devName = toSimplifiedChinese(rawName)
            let roomName = toSimplifiedChinese(rawRoom)
            guard !devName.isEmpty else { continue }
            full[devName, default: []].append(DevicePhraseCandidate(id: dev.id, rawPhrase: rawName, isFull: true))
            if !roomName.isEmpty, devName.hasPrefix(roomName) {
                let stripped = String(devName.dropFirst(roomName.count))
                let rawStripped = String(rawName.dropFirst(roomName.count))
                // 「关空调」 is a category command even when a device is literally named 客厅空调 (#273).
                if stripped.count >= 2, categoryWords[stripped] == nil {
                    base[stripped, default: []].append(DevicePhraseCandidate(id: dev.id, rawPhrase: rawStripped, isFull: false))
                }
            }
        }
        var phrases: [(String, [DevicePhraseCandidate])] = []
        for (phrase, fullCandidates) in full {
            let fullRawSet = Set(fullCandidates.map(\.rawPhrase))
            let extraBase = (base[phrase] ?? []).filter { !fullRawSet.contains($0.rawPhrase) }
            phrases.append((phrase, fullCandidates + extraBase))
        }
        for (phrase, baseCandidates) in base where full[phrase] == nil {
            phrases.append((phrase, baseCandidates))
        }
        return phrases.sorted { $0.0.count > $1.0.count }
    }

    private static func disambiguateDeviceScriptCollision(
        _ candidates: [DevicePhraseCandidate],
        rawUtterance: String
    ) -> [DevicePhraseCandidate] {
        let distinctRaw = Set(candidates.map(\.rawPhrase))
        guard distinctRaw.count > 1 else { return candidates }
        let rawCleaned = cleanRawText(rawUtterance)
        let rawMatched = candidates.filter { !$0.rawPhrase.isEmpty && rawCleaned.contains($0.rawPhrase) }
        let matchedRaw = Set(rawMatched.map(\.rawPhrase))
        guard matchedRaw.count == 1 else { return [] }
        return rawMatched
    }

    /// When two homes/accounts share a display room name (e.g. two 客厅 with distinct roomIds),
    /// narrow to the panel's selected roomId or refuse ambiguous cross-home execution (ADR-0010).
    private static func disambiguateRoomDevices(
        _ matched: [SmartDevice],
        panelRoom: BareCategoryCommand.Room?
    ) -> [String] {
        var roomIdsByName: [String: Set<String>] = [:]
        for dev in matched where !dev.roomName.isEmpty && !dev.roomId.isEmpty {
            roomIdsByName[toSimplifiedChinese(dev.roomName), default: []].insert(dev.roomId)
        }
        let hasCollision = roomIdsByName.values.contains { $0.count > 1 }
        guard hasCollision else { return matched.map(\.id) }
        if let panelRoom, !panelRoom.id.isEmpty,
           matched.contains(where: { $0.roomId == panelRoom.id }) {
            return matched.filter { $0.roomId == panelRoom.id }.map(\.id)
        }
        return []
    }

    /// Returns `nil` when `word` matched at least one device whose room name collides across
    /// distinct `roomId`s without a matching `panelRoom` (refuses partial cross-account execution).
    private static func deviceIds(
        inRoom word: String,
        devices: [SmartDevice],
        panelRoom: BareCategoryCommand.Room?
    ) -> [String]? {
        let normWord = toSimplifiedChinese(word)
        let exact = devices.filter { toSimplifiedChinese($0.roomName) == normWord }
        if !exact.isEmpty {
            let resolved = disambiguateRoomDevices(exact, panelRoom: panelRoom)
            return resolved.isEmpty ? nil : resolved
        }
        let aliases = roomAliases[normWord] ?? [normWord]
        let matched = devices.filter { dev in
            let room = toSimplifiedChinese(dev.roomName)
            return aliases.contains { alias in
                alias == normWord || !wholeNameRoomAliases.contains(alias) ? room.contains(alias) : room == alias
            }
        }
        guard !matched.isEmpty else { return [] }
        let resolved = disambiguateRoomDevices(matched, panelRoom: panelRoom)
        return resolved.isEmpty ? nil : resolved
    }

    private static func impliedCategories(for ops: [IntentOperation]) -> Set<IntentDeviceCategory>? {
        for op in ops {
            switch op {
            case .brightness, .brightnessStep, .colorTemperature, .lightEffect: return [.light]
            case .hvacMode, .targetTemperature, .temperatureStep: return [.climate, .heater]
            case .fanSpeed: return [.fan, .airPurifier, .climate]
            case .fanPercentage, .oscillation: return [.fan]
            case .coverPosition: return [.cover]
            case .power, .activateScene: continue
            }
        }
        return nil
    }

    /// Orders operations for dispatch and rejects contradictory combinations.
    private static func reconcile(_ ops: [IntentOperation]) -> [IntentOperation]? {
        guard !ops.isEmpty else { return nil }
        var byRank: [Int: IntentOperation] = [:]
        for op in ops {
            let rank = dispatchRank(op)
            if let existing = byRank[rank], existing != op { return nil }
            byRank[rank] = op
        }
        if byRank[0] == .power(false), byRank.count > 1 { return nil }
        // HVAC mode, light effect, brightness, and color temperature already switch the device on.
        if byRank[0] == .power(true), byRank.keys.contains(where: { $0 == 1 || $0 == 3 || $0 == 4 || $0 == 5 || $0 == 9 }) {
            byRank[0] = nil
        }
        return byRank.keys.sorted().compactMap { byRank[$0] }
    }

    private static func dispatchRank(_ op: IntentOperation) -> Int {
        switch op {
        case .power: return 0
        case .hvacMode: return 1
        case .targetTemperature, .temperatureStep: return 2
        case .lightEffect: return 3
        case .brightness, .brightnessStep: return 4
        case .colorTemperature: return 5
        case .activateScene: return 6
        case .fanSpeed, .fanPercentage: return 7
        case .oscillation: return 8
        case .coverPosition: return 9
        }
    }

    private static func spokenNumber(_ s: String) -> Int? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let n = Int(trimmed) { return n }
        if trimmed == "一百" || trimmed == "百" { return 100 }
        let digits: [Character: Int] = ["零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        let chars = Array(trimmed)
        if chars.count == 2, chars[0] == "零", let ones = digits[chars[1]] {
            return ones
        }
        if let tenIndex = chars.firstIndex(of: "十") {
            guard tenIndex <= 1, chars.count - tenIndex <= 2 else { return nil }
            let tens = tenIndex == 0 ? 1 : digits[chars[0]]
            let ones = tenIndex == chars.count - 1 ? 0 : digits[chars[tenIndex + 1]]
            guard let tens, tens > 0, let ones else { return nil }
            return tens * 10 + ones
        }
        guard chars.count == 1 else { return nil }
        return digits[chars[0]]
    }

    private static func longestFirst(_ words: Set<String>) -> [String] {
        words.sorted { $0.count != $1.count ? $0.count > $1.count : $0 < $1 }
    }

    /// Replaces every occurrence with a marker (not the empty string) so fragments on either side
    /// can't join into a phrase that was never said.
    private static func consume(_ phrase: String, from text: inout String) -> Bool {
        guard !phrase.isEmpty, text.contains(phrase) else { return false }
        text = text.replacingOccurrences(of: phrase, with: String(consumed))
        return true
    }

    private static let cnStepRegex = try! NSRegularExpression(
        pattern: #"(调高|调低|升高|降低|升|降|高|低)(\d{1,2}|[零一二两三四五六七八九十]+)(?:度|℃|°C|°)"#
    )
    private static let cnFanRegex = try! NSRegularExpression(
        pattern: #"(?:风速|(?<=风扇))(?:调到|调至|调为|设为|设置为|到|为)?(?:百分之([0-9]{1,3}|[零一二两三四五六七八九十百]+)(?![0-9%％])|([0-9]{1,3}|[零一二两三四五六七八九十百]+)[%％])"#
    )
    private static let cnCoverRegex = try! NSRegularExpression(
        pattern: #"(?:(?<=窗帘|布帘|纱帘|卷帘|百叶窗|开窗器|车库门|晾衣架)(?:打开|开启|开到|开至|拉开到|拉开|拉到|拉至|关到|关至|合到|调到|调至|调为|设为|设置为|到|为)?|(?:开到|开至|拉开到|拉到|拉至|关到|关至|合到))(?:百分之([0-9]{1,3}|[零一二两三四五六七八九十百]+)(?![0-9%％])|([0-9]{1,3}|[零一二两三四五六七八九十百]+)[%％])"#
    )
    private static let cnNumericRules: [(NSRegularExpression, @Sendable (Double) -> IntentOperation)] = [
        (try! NSRegularExpression(pattern: #"(\d{4})[kK]"#), { .colorTemperature(Int($0)) }),
        (try! NSRegularExpression(pattern: #"亮度(?:调到|调至|调为|设为|设置为|到|为)?(\d{1,3})(?:%|％)?"#), { .brightness(Int($0)) }),
        (try! NSRegularExpression(pattern: #"(\d{1,3})(?:%|％)"#), { .brightness(Int($0)) }),
        (try! NSRegularExpression(pattern: #"(\d{1,2}(?:\.\d)?)(?:度|℃|°C|°)"#), { .targetTemperature($0) })
    ]

    private static func applyNumericRules(
        _ rules: [(NSRegularExpression, @Sendable (Double) -> IntentOperation)],
        to text: inout String,
        into ops: inout [IntentOperation],
        replacement: String
    ) {
        for (regex, make) in rules {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            for match in matches {
                if let value = Double(ns.substring(with: match.range(at: 1))) {
                    ops.append(make(value))
                }
            }
            text = regex.stringByReplacingMatches(
                in: text,
                range: NSRange(location: 0, length: ns.length),
                withTemplate: replacement
            )
        }
    }

    private static func extractSpokenPercent(
        using regex: NSRegularExpression,
        from text: inout String,
        into ops: inout [IntentOperation],
        make: (Int) -> IntentOperation
    ) {
        let source = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: source.length))
        for match in matches.reversed() {
            let numberRange = match.range(at: match.range(at: 1).location == NSNotFound ? 2 : 1)
            guard let percent = spokenNumber(source.substring(with: numberRange)),
                  let range = Range(match.range, in: text) else { continue }
            ops.append(make(percent))
            text.replaceSubrange(range, with: String(consumed))
        }
    }

    private static func extractNumericOperations(_ text: inout String) -> [IntentOperation] {
        // Relative degrees first, otherwise "调高2度" would read as an absolute 2°C.
        var ops: [IntentOperation] = []
        do {
            let ns = text as NSString
            let matches = cnStepRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            var stepMatched = false
            for match in matches {
                let direction = ns.substring(with: match.range(at: 1))
                guard let amount = spokenNumber(ns.substring(with: match.range(at: 2))),
                      amount > 0, amount <= 99 else { continue }
                let sign: Double = (direction.contains("高") || direction.contains("升")) ? 1 : -1
                ops.append(.temperatureStep(sign * Double(amount)))
                stepMatched = true
            }
            if stepMatched {
                text = cnStepRegex.stringByReplacingMatches(
                    in: text, range: NSRange(location: 0, length: ns.length), withTemplate: String(consumed)
                )
            }
        }
        // Leave the fan name intact and consume its percentage before bare percentages become brightness.
        extractSpokenPercent(using: cnFanRegex, from: &text, into: &ops, make: IntentOperation.fanPercentage)
        extractSpokenPercent(using: cnCoverRegex, from: &text, into: &ops, make: IntentOperation.coverPosition)
        applyNumericRules(cnNumericRules, to: &text, into: &ops, replacement: String(consumed))
        return ops
    }

    // MARK: - English Command Parser (Word-Boundary Tokenized)

    private struct EnglishRoomAlias {
        let substring: [String]
        let exact: [String]
    }

    private static let englishRoomAliases: [String: EnglishRoomAlias] = [
        "master bedroom": EnglishRoomAlias(substring: ["主卧", "master bedroom"], exact: ["卧室", "master"]),
        "second bedroom": EnglishRoomAlias(substring: ["次卧", "小卧室", "second bedroom"], exact: ["guest"]),
        "guest room": EnglishRoomAlias(substring: ["次卧", "小卧室", "guest room"], exact: []),
        "living room": EnglishRoomAlias(substring: ["客厅", "living room"], exact: ["living"]),
        "dining room": EnglishRoomAlias(substring: ["餐厅", "dining room"], exact: ["dining"]),
        "study room": EnglishRoomAlias(substring: ["书房", "study room", "study"], exact: []),
        "study": EnglishRoomAlias(substring: ["书房", "study"], exact: []),
        "bedroom": EnglishRoomAlias(substring: ["卧室", "bedroom"], exact: ["主卧"]),
        "kitchen": EnglishRoomAlias(substring: ["厨房", "kitchen"], exact: []),
        "balcony": EnglishRoomAlias(substring: ["阳台", "balcony"], exact: []),
        "bathroom": EnglishRoomAlias(substring: ["卫生间", "浴室", "bathroom"], exact: ["bath"]),
        "entryway": EnglishRoomAlias(substring: ["玄关", "entryway"], exact: ["entry"])
    ]

    private static let englishScopeWords: [String] = [
        "whole home", "entire home", "whole house", "everywhere", "everything", "all", "every"
    ]

    private static let englishCategoryWords: [(String, IntentDeviceCategory)] = [
        ("air conditioner", .climate), ("air conditioning", .climate),
        ("ceiling lights", .light), ("ceiling light", .light),
        ("bedside lamp", .light), ("desk lamp", .light), ("table lamp", .light),
        ("screen bar", .light), ("light strip", .light),
        ("robot vacuum", .vacuum), ("smart plug", .plug), ("space heater", .heater),
        ("standing fan", .fan), ("air purifiers", .airPurifier), ("air purifier", .airPurifier),
        ("purifiers", .airPurifier), ("purifier", .airPurifier),
        ("fresh air", .airPurifier), ("humidifiers", .airPurifier), ("humidifier", .airPurifier),
        ("lights", .light), ("light", .light), ("lamps", .light), ("lamp", .light),
        ("climate", .climate), ("ac", .climate),
        ("heater", .heater), ("dehumidifier", .dehumidifier), ("diffuser", .diffuser),
        ("fans", .fan), ("fan", .fan),
        ("plugs", .plug), ("plug", .plug), ("socket", .plug), ("outlet", .plug),
        ("vacuum", .vacuum),
        ("television", .tv), ("tv", .tv),
        ("cameras", .camera), ("camera", .camera),
        ("water valves", .valve), ("water valve", .valve),
        ("gas valves", .valve), ("gas valve", .valve),
        ("valves", .valve), ("valve", .valve),
        ("garage door", .cover), ("window opener", .cover),
        ("curtains", .cover), ("curtain", .cover), ("blinds", .cover), ("blind", .cover),
        ("shades", .cover), ("shade", .cover), ("drapes", .cover), ("drape", .cover), ("covers", .cover), ("cover", .cover)
    ]

    private static let englishFillers: [String] = [
        "please", "can", "could", "would", "you", "help", "me",
        "the", "my", "a", "an", "in", "at", "to", "by", "for", "into", "of",
        "set", "change", "switch", "adjust", "make", "it", "bit", "little",
        "mode", "room", "temperature", "temp", "brightness", "level", "speed"
    ]

    private static let enPunctRegex = try! NSRegularExpression(pattern: #"[,!?;:'"“”‘’。，！？、]+"#)
    private static let enSpaceRegex = try! NSRegularExpression(pattern: #"\s+"#)

    private static func parseEnglishCommand(
        _ utterance: String,
        devices: [SmartDevice],
        scenes: [HomeScene],
        panelRoom: BareCategoryCommand.Room?,
        usageOrder: [String],
        syllables: (String) -> [String]?,
        miss: inout LocalIntentMissReason
    ) -> IntentPlan? {
        let lowerRaw = utterance.lowercased()
        let noPunct = enPunctRegex.stringByReplacingMatches(
            in: lowerRaw, range: NSRange(location: 0, length: (lowerRaw as NSString).length), withTemplate: " "
        )
        let lower = enSpaceRegex.stringByReplacingMatches(
            in: noPunct, range: NSRange(location: 0, length: (noPunct as NSString).length), withTemplate: " "
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return nil }

        // Check scene activation ("activate sleep mode", "run focus scene")
        for scene in scenes where !scene.name.isEmpty {
            let sName = IntentValidator.normalizedSceneName(scene.name).lowercased()
            guard !sName.isEmpty else { continue }
            if lower == "activate \(sName)" || lower == "run \(sName)" || lower == "start \(sName)" || lower == "\(sName) scene" {
                return scenePlan(scene)
            }
        }

        var rest = " " + lower + " "
        var ops: [IntentOperation] = extractEnglishNumericOperations(&rest)

        // 1. Explicit device names (supports both English and Chinese names inside an English sentence)
        var explicitGroups: [[SmartDevice]] = []
        var byLowerName: [String: [SmartDevice]] = [:]
        var lowerNameOrder: [String] = []
        for dev in devices where !dev.name.isEmpty {
            let devLower = dev.name.lowercased()
            if byLowerName[devLower] == nil { lowerNameOrder.append(devLower) }
            byLowerName[devLower, default: []].append(dev)
        }
        for devLower in lowerNameOrder.sorted(by: { $0.count > $1.count }) {
            if consumeEnglishPhrase(devLower, from: &rest),
               let matched = byLowerName[devLower], !matched.isEmpty {
                explicitGroups.append(matched)
            }
        }

        // 2. Rooms, scope, and category words
        var matchedRoomKeys: [String] = []
        let allRoomKeys = Array(Set(englishRoomAliases.keys).union(devices.map { $0.roomName.lowercased() }.filter { !$0.isEmpty }))
            .sorted { $0.count > $1.count }
        for roomKey in allRoomKeys where consumeEnglishPhrase(roomKey, from: &rest) {
            matchedRoomKeys.append(roomKey)
        }

        var hasScope = false
        for scopeWord in englishScopeWords where consumeEnglishPhrase(scopeWord, from: &rest) {
            hasScope = true
        }

        // 3. Operations (ordered from specific multi-word phrases to shorter verbs, before bare category words
        // like "light" or "fan" so phrases such as "warm light", "night light", and "fan mode" stay intact)
        let oscPhrases: [(String, Bool)] = [
            ("stop oscillating", false), ("stop oscillation", false), ("stop swing", false),
            ("oscillation off", false), ("swing off", false),
            ("start oscillating", true), ("oscillation on", true), ("swing on", true),
            ("oscillate", true), ("oscillation", true), ("swing", true)
        ]
        for (p, val) in oscPhrases where consumeEnglishPhrase(p, from: &rest) {
            ops.append(.oscillation(val))
        }

        let fanPhrases: [(String, String)] = [
            ("fan speed high", "high"), ("high fan speed", "high"), ("high speed", "high"), ("max speed", "high"),
            ("fan speed medium", "medium"), ("medium fan speed", "medium"), ("medium speed", "medium"),
            ("fan speed low", "low"), ("low fan speed", "low"), ("low speed", "low"), ("min speed", "low"),
            ("fan speed auto", "auto"), ("auto fan speed", "auto"), ("auto speed", "auto"),
            ("sleep mode", "sleep"), ("favorite mode", "favorite")
        ]
        for (p, val) in fanPhrases where consumeEnglishPhrase(p, from: &rest) {
            ops.append(.fanSpeed(val))
        }

        let briStepPhrases: [(String, Int)] = [
            ("a bit darker", -20), ("a little darker", -20), ("a bit dimmer", -20), ("a little dimmer", -20),
            ("dimmer", -20), ("darker", -20),
            ("a bit brighter", 20), ("a little brighter", 20), ("brighter", 20)
        ]
        for (p, val) in briStepPhrases where consumeEnglishPhrase(p, from: &rest) {
            ops.append(.brightnessStep(val))
        }

        let tempStepPhrases: [(String, Double)] = [
            ("a bit warmer", 1), ("a little warmer", 1), ("warmer", 1), ("hotter", 1),
            ("a bit cooler", -1), ("a little cooler", -1), ("cooler", -1), ("colder", -1)
        ]
        for (p, val) in tempStepPhrases where consumeEnglishPhrase(p, from: &rest) {
            ops.append(.temperatureStep(val))
        }

        let effectPhrases: [(String, String)] = [
            ("moonlight mode", "Night"), ("moonlight", "Night"),
            ("night light mode", "Night"), ("night light", "Night"), ("night mode", "Night"),
            ("daylight mode", "Day"), ("daylight", "Day"), ("day mode", "Day")
        ]
        for (p, val) in effectPhrases where consumeEnglishPhrase(p, from: &rest) {
            ops.append(.lightEffect(val))
        }

        let briPhrases: [(String, Int)] = [
            ("minimum brightness", 1), ("dimmest", 1), ("dim", 20),
            ("maximum brightness", 100), ("max brightness", 100), ("full brightness", 100), ("brightest", 100)
        ]
        for (p, val) in briPhrases where consumeEnglishPhrase(p, from: &rest) {
            ops.append(.brightness(val))
        }

        let ctPhrases: [(String, Int)] = [
            ("warm light", 2700), ("warm white", 2700), ("yellow light", 2700),
            ("natural light", 4000), ("neutral white", 4000),
            ("white light", 6500), ("cool white", 4000), ("cold light", 4000)
        ]
        for (p, val) in ctPhrases where consumeEnglishPhrase(p, from: &rest) {
            ops.append(.colorTemperature(val))
        }

        let hvacPhrases: [(String, String)] = [
            ("cooling mode", "cool"), ("cool mode", "cool"), ("cooling", "cool"), ("cool", "cool"),
            ("heating mode", "heat"), ("heat mode", "heat"), ("heating", "heat"), ("heat", "heat"),
            ("dry mode", "dry"), ("dehumidify", "dry"),
            ("fan only mode", "fan_only"), ("fan only", "fan_only"), ("fan mode", "fan_only"),
            ("auto mode", "auto")
        ]
        for (p, val) in hvacPhrases where consumeEnglishPhrase(p, from: &rest) {
            ops.append(.hvacMode(val))
        }

        for (p, val) in [("halfway open", 50), ("half open", 50), ("halfway", 50)] where consumeEnglishPhrase(p, from: &rest) {
            ops.append(.coverPosition(val))
        }

        let powerPhrases: [(String, Bool)] = [
            ("turn on", true), ("switch on", true), ("power on", true), ("enable", true), ("open", true),
            ("turn off", false), ("switch off", false), ("power off", false), ("shut off", false), ("disable", false), ("close", false),
            ("off", false), ("on", true)
        ]
        for (p, val) in powerPhrases where consumeEnglishPhrase(p, from: &rest) {
            ops.append(.power(val))
        }

        var categories: Set<IntentDeviceCategory> = []
        for (phrase, cat) in englishCategoryWords where consumeEnglishPhrase(phrase, from: &rest) {
            categories.insert(cat)
        }

        // 4. Fillers
        for filler in sortedEnglishFillers {
            _ = consumeEnglishPhrase(filler, from: &rest)
        }

        var roomDeviceIds: Set<String> = []
        for key in matchedRoomKeys {
            let normKey = toSimplifiedChinese(key).lowercased()
            let alias = englishRoomAliases[key] ?? EnglishRoomAlias(substring: [normKey], exact: [])
            let exact = devices.filter { dev in
                let rNorm = toSimplifiedChinese(dev.roomName).lowercased()
                return alias.substring.contains { rNorm == $0 }
            }
            let matched = !exact.isEmpty ? exact : devices.filter { dev in
                let rNorm = toSimplifiedChinese(dev.roomName).lowercased()
                return alias.substring.contains { rNorm.contains($0) }
                    || alias.exact.contains { rNorm == $0 }
            }
            if !matched.isEmpty {
                let resolved = disambiguateRoomDevices(matched, panelRoom: panelRoom)
                guard !resolved.isEmpty else { return nil }
                roomDeviceIds.formUnion(resolved)
            }
        }
        let leftoverTokens = rest.replacingOccurrences(of: String(consumed), with: " ").split(whereSeparator: \.isWhitespace).map(String.init)
        if !leftoverTokens.isEmpty {
            let devMap = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if explicitGroups.isEmpty, !ops.isEmpty,
               let fuzzy = matchPinyinOrHomophone(query: leftoverTokens.joined(), devices: devices, roomDeviceIds: roomDeviceIds, syllables: syllables) {
                let resolved = fuzzy.compactMap { devMap[$0.id] }
                if !resolved.isEmpty { explicitGroups.append(resolved); rest = String(consumed) }
            }
            guard rest.allSatisfy({ $0 == consumed || $0.isWhitespace }) else {
                if reconcile(ops) != nil, explicitGroups.isEmpty, leftoverTokens.count <= 2,
                   leftoverTokens.allSatisfy({ isLikelyUnknownDevice($0, english: true) }) {
                    recordMiss(&miss, .unknownDevice)
                }
                return nil
            }
        }
        guard let ops = reconcile(ops) else { return nil }

        var explicitIds: [String] = []
        for group in explicitGroups {
            let narrowed = matchedRoomKeys.isEmpty
                ? group
                : group.filter { roomDeviceIds.contains($0.id) }
            guard !narrowed.isEmpty else { recordMiss(&miss, .unknownDevice); return nil }
            let resolved = disambiguateRoomDevices(narrowed, panelRoom: panelRoom)
            guard !resolved.isEmpty else { return nil }
            explicitIds.append(contentsOf: resolved.filter { !explicitIds.contains($0) })
        }

        let isTurningOff = ops == [.power(false)]
        var targetIds: [String]
        let mustAcceptAll: Set<String> = Set(explicitIds)

        if !explicitIds.isEmpty {
            targetIds = explicitIds
        } else {
            let implied = impliedCategories(for: ops)
            let wanted = categories.isEmpty ? implied : categories
            if wanted == nil && !isTurningOff { return nil }
            guard hasScope || !matchedRoomKeys.isEmpty || wanted != nil else { return nil }

            if let bare = bareCategoryOutcome(
                ops: ops,
                wanted: wanted,
                hasScope: hasScope,
                hasRoomWord: !matchedRoomKeys.isEmpty,
                devices: devices,
                scenes: scenes,
                panelRoom: panelRoom,
                usageOrder: usageOrder
            ) {
                switch bare {
                case .plan(let plan): return plan
                case .targets(let ids): targetIds = ids
                }
            } else {
                let onlyActive = ops.allSatisfy(\.isRelative)
                let candidates = devices.filter { dev in
                    let category = IntentDeviceCategory(dev)
                    guard dev.isOnline, category.isAssistantControllable, dev.kind.acceptsControlWrites else { return false }
                    if category == .valve && !(wanted?.contains(.valve) ?? false) { return false }
                    if category == .cover && !(wanted?.contains(.cover) ?? false) { return false }
                    if onlyActive && !dev.isActiveOn { return false }
                    if !matchedRoomKeys.isEmpty && !roomDeviceIds.contains(dev.id) { return false }
                    if let wanted, !wanted.contains(category) { return false }
                    return true
                }
                if candidates.isEmpty { recordMiss(&miss, .unknownDevice); return nil }
                if !onlyActive && !hasScope && matchedRoomKeys.isEmpty && candidates.count != 1 { return nil }
                targetIds = candidates.map(\.id)
            }
        }

        let deviceById = Dictionary(devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var intents: [DeviceIntent] = []
        for id in targetIds {
            guard let device = deviceById[id] else { return nil }
            let normalized = ops.compactMap { IntentValidator.normalize($0, for: device) }
            guard normalized.count == ops.count else {
                if mustAcceptAll.contains(id) { recordMiss(&miss, .unsupportedAction); return nil }
                continue
            }
            intents.append(contentsOf: normalized.map { DeviceIntent(targetId: id, operation: $0) })
        }
        guard !intents.isEmpty else { recordMiss(&miss, .unsupportedAction); return nil }

        return IntentPlan(
            intents: intents,
            reply: IntentReply.describe(intents, devices: devices, scenes: scenes),
            source: .local
        )
    }

    private static func isLowerASCIIAlnum(_ scalar: Unicode.Scalar) -> Bool {
        let v = scalar.value
        return (v >= 97 && v <= 122) || (v >= 48 && v <= 57)
    }

    private static func consumeEnglishPhrase(_ phrase: String, from text: inout String) -> Bool {
        guard !phrase.isEmpty else { return false }
        let isASCIIWord = phrase.unicodeScalars.allSatisfy(\.isASCII)
        let replacement = " \(consumed) "
        if !isASCIIWord {
            guard text.contains(phrase) else { return false }
            text = text.replacingOccurrences(of: phrase, with: replacement)
            return true
        }
        var searchStart = text.startIndex
        var matchRanges: [Range<String.Index>] = []
        while let range = text.range(of: phrase, range: searchStart..<text.endIndex) {
            let beforeOK: Bool
            if range.lowerBound == text.startIndex {
                beforeOK = true
            } else {
                let prevIdx = text.unicodeScalars.index(before: range.lowerBound)
                beforeOK = !isLowerASCIIAlnum(text.unicodeScalars[prevIdx])
            }
            let afterOK: Bool
            if range.upperBound == text.endIndex {
                afterOK = true
            } else {
                afterOK = !isLowerASCIIAlnum(text.unicodeScalars[range.upperBound])
            }
            if beforeOK && afterOK {
                matchRanges.append(range)
                searchStart = range.upperBound
            } else {
                searchStart = text.index(after: range.lowerBound)
            }
        }
        guard !matchRanges.isEmpty else { return false }
        for range in matchRanges.reversed() {
            text.replaceSubrange(range, with: replacement)
        }
        return true
    }

    private static let enStepRegex = try! NSRegularExpression(
        pattern: #"(?<![a-z])(increase|raise|up|decrease|lower|down)(?:\s+by)?\s+(\d{1,2})\s*(?:degrees?|deg|℃|°c|°)(?![a-z])"#
    )
    private static let enTrailingStepRegex = try! NSRegularExpression(
        pattern: #"(?<![a-z0-9])(\d{1,2})\s*(?:degrees?|deg|℃|°c|°)\s+(warmer|hotter|higher|cooler|colder|lower)(?![a-z])"#
    )
    private static let enNumericRules: [(NSRegularExpression, @Sendable (Double) -> IntentOperation)] = [
        (try! NSRegularExpression(pattern: #"(?<=\bfan)\s+(?:speed\s+)?(?:to\s+)?([0-9]{1,3})\s*(?:%|percent)(?![a-z0-9])"#), { .fanPercentage(Int($0)) }),
        (try! NSRegularExpression(pattern: #"(?<=\b(?:curtains?|blinds?|shades?|drapes?|covers?|garage door|window opener))\s+(?:position\s+)?(?:to\s+)?([0-9]{1,3})\s*(?:%|percent)(?![a-z0-9])"#), { .coverPosition(Int($0)) }),
        (try! NSRegularExpression(pattern: #"(?<![a-z0-9])(\d{4})\s*k(?![a-z0-9])"#), { .colorTemperature(Int($0)) }),
        (try! NSRegularExpression(pattern: #"(?<![a-z0-9])(\d{1,3})\s*(?:%|percent)(?![a-z0-9])"#), { .brightness(Int($0)) }),
        (try! NSRegularExpression(pattern: #"(?<![a-z0-9])(\d{1,2}(?:\.\d)?)\s*(?:degrees?\s*celsius|degrees?|deg|℃|°c|°)(?![a-z0-9])"#), { .targetTemperature($0) })
    ]

    private static func extractEnglishNumericOperations(_ text: inout String) -> [IntentOperation] {
        var ops: [IntentOperation] = []
        let replacement = " \(consumed) "
        do {
            let ns = text as NSString
            let matches = enStepRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches {
                let dir = ns.substring(with: match.range(at: 1))
                if let amount = Double(ns.substring(with: match.range(at: 2))) {
                    let sign: Double = (dir == "increase" || dir == "raise" || dir == "up") ? 1 : -1
                    ops.append(.temperatureStep(sign * amount))
                }
            }
            if !matches.isEmpty {
                text = enStepRegex.stringByReplacingMatches(
                    in: text, range: NSRange(location: 0, length: ns.length), withTemplate: replacement
                )
            }
        }
        do {
            let ns = text as NSString
            let matches = enTrailingStepRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches {
                if let amount = Double(ns.substring(with: match.range(at: 1))) {
                    let dir = ns.substring(with: match.range(at: 2))
                    let sign: Double = (dir == "warmer" || dir == "hotter" || dir == "higher") ? 1 : -1
                    ops.append(.temperatureStep(sign * amount))
                }
            }
            if !matches.isEmpty {
                text = enTrailingStepRegex.stringByReplacingMatches(
                    in: text, range: NSRange(location: 0, length: ns.length), withTemplate: replacement
                )
            }
        }
        applyNumericRules(enNumericRules, to: &text, into: &ops, replacement: replacement)
        return ops
    }

    private static func matchPinyinOrHomophone(
        query: String, devices: [SmartDevice], roomDeviceIds: Set<String>, syllables: (String) -> [String]?
    ) -> [DevicePhraseCandidate]? {
        let q = PanelSearch.normalize(toSimplifiedChinese(query))
        guard q.count >= 2 else { return nil }
        let isASCII = q.unicodeScalars.allSatisfy(\.isASCII)
        let qSyms = isASCII ? nil : syllables(q)
        guard isASCII || (qSyms?.count ?? 0) >= 2 else { return nil }
        let qFull = qSyms?.joined() ?? ""
        func hit(_ raw: String) -> Bool {
            let norm = PanelSearch.normalize(toSimplifiedChinese(raw))
            guard norm.count >= 2 else { return false }
            if isASCII {
                if norm == q { return true }
                guard let s = syllables(norm), !s.isEmpty else { return false }
                return s.joined() == q || PanelSearch.Pinyin.initials(of: s) == q
            }
            guard let s = syllables(norm), s.count == qSyms?.count else { return false }
            return s.joined() == qFull
        }
        var full: [DevicePhraseCandidate] = [], base: [DevicePhraseCandidate] = []
        for dev in (roomDeviceIds.isEmpty ? devices : devices.filter { roomDeviceIds.contains($0.id) }) where !dev.name.isEmpty {
            let raw = cleanRawText(dev.name)
            if hit(raw) { full.append(DevicePhraseCandidate(id: dev.id, rawPhrase: raw, isFull: true)); continue }
            let nName = toSimplifiedChinese(raw), nRoom = toSimplifiedChinese(cleanRawText(dev.roomName))
            if !nRoom.isEmpty, nName.hasPrefix(nRoom) {
                let stripped = String(nName.dropFirst(nRoom.count))
                if stripped.count >= 2, hit(stripped) { base.append(DevicePhraseCandidate(id: dev.id, rawPhrase: stripped, isFull: false)) }
            }
        }
        return !full.isEmpty ? full : (base.isEmpty ? nil : base)
    }

    private static func isLikelyUnknownDevice(_ raw: String, english: Bool) -> Bool {
        let norm = PanelSearch.normalize(raw)
        guard norm.count >= 2, norm.count <= (english ? 16 : 10) else { return false }
        if english {
            return !["i", "me", "my", "we", "want", "feel", "sleep", "movie", "work", "ready", "home", "break", "prepare", "because", "and", "or", "but", "something", "cozy"].contains(norm)
        }
        return !["我", "你", "他", "她", "想", "要", "觉得", "有点", "感觉", "怎么", "为什么", "准备", "因为", "所以", "但是", "还是", "或者", "适合", "帮", "心情", "睡觉", "起床", "出门", "回家", "看电影", "写代码", "休息", "舒服", "冷", "热"].contains { norm.contains($0) }
    }
}
