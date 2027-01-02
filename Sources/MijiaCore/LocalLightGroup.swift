import Foundation

/// A user-made local virtual light group stored only on this machine.
///
/// Keyed by stable canonical device IDs (`ADR-0008`) so membership survives Mi Cloud / Home
/// Assistant source switches. Never synced back to Xiaomi Cloud or Home Assistant, and never
/// injected into `HomeStore.devices`, `allOffTargets`, quick actions, scenes, or intent targets.
public struct LocalLightGroup: Identifiable, Codable, Equatable, Hashable, Sendable {
    public static let idPrefix = "localgroup:"
    public static let minMembers = 2
    public static let maxMembers = 12
    public static let cardModel = "menubarhome.local.lightgroup"

    public let id: String
    public var name: String
    public var memberIds: [String]
    /// Per-group toggle (default on): hides resolved members from the grid while this group card is visible.
    public var hideMembers: Bool

    public init(
        id: String = LocalLightGroup.makeId(),
        name: String,
        memberIds: [String],
        hideMembers: Bool = true
    ) {
        self.id = Self.normalizedId(id)
        self.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.memberIds = Self.deduplicatedMemberIds(memberIds)
        self.hideMembers = hideMembers
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case memberIds
        case hideMembers
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawId = try container.decode(String.self, forKey: .id)
        let rawName = try container.decode(String.self, forKey: .name)
        let rawMembers = try container.decode([String].self, forKey: .memberIds)
        let rawHide = try container.decodeIfPresent(Bool.self, forKey: .hideMembers) ?? true
        self.init(id: rawId, name: rawName, memberIds: rawMembers, hideMembers: rawHide)
    }

    public static func makeId(uuid: UUID = UUID()) -> String {
        "\(idPrefix)\(uuid.uuidString.lowercased())"
    }

    public static func isGroupId(_ id: String) -> Bool {
        id.hasPrefix(idPrefix)
    }

    static func normalizedId(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(idPrefix), trimmed.count > idPrefix.count {
            return trimmed
        }
        return makeId()
    }

    static func deduplicatedMemberIds(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        result.reserveCapacity(raw.count)
        for id in raw {
            let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// Eligible members are `.light` devices and wall switches marked as lights (`SwitchLightMarks`).
    /// Fans, unmarked plugs/switches, covers, locks, sensors, and other local groups are rejected.
    public static func isEligibleMember(
        _ device: SmartDevice,
        markedLightIds: Set<String>
    ) -> Bool {
        guard !isGroupId(device.id) else { return false }
        switch device.kind {
        case .light(let spec):
            return spec.powerWritable || spec.brightnessWritable || spec.colorWritable
        case .plug(let spec):
            guard spec.powerWritable, !spec.switchEntityId.hasPrefix("button.") else { return false }
            if ManualControlPolicy.isMarkedSwitchLight(device, markedLightIds: markedLightIds) {
                return true
            }
            // A wall switch whose name already says it drives a light ("客厅灯") counts as a light
            // everywhere else and cannot be marked by hand, so it is eligible without a mark.
            let lowerModel = device.model.lowercased()
            return lowerModel.contains(".switch.") && !lowerModel.contains(".plug.") && device.isSwitchedLight
        default:
            return false
        }
    }
}

public enum LocalLightGroupValidationError: Error, Equatable, Sendable {
    case emptyName
    case tooFewMembers(min: Int)
    case tooManyMembers(max: Int)
    case ineligibleMember(deviceId: String)
    case unknownMember(deviceId: String)
    case groupNotFound(id: String)
}

/// Pure aggregated runtime state for one `LocalLightGroup` against the current live device snapshot.
public struct LocalLightGroupState: Equatable, Sendable {
    public let group: LocalLightGroup
    /// Present, eligible member devices in `group.memberIds` order.
    public let members: [SmartDevice]
    /// Member IDs absent from the current snapshot (ignored for aggregation, never auto-deleted).
    public let missingMemberIds: [String]
    /// Present members whose device is no longer eligible (e.g. switch light mark was revoked).
    public let ineligibleMemberIds: [String]
    public let onlineMembers: [SmartDevice]
    public let onMembers: [SmartDevice]
    /// True if at least one online member supports brightness control.
    public let supportsBrightness: Bool
    /// Average brightness of currently-on brightness-supporting members (or fallback across online dimmable members).
    public let brightnessPercent: Int?
    /// Intersection of Kelvin ranges across all online CT-supporting members; nil if none or intersection is empty.
    public let colorTempRange: ClosedRange<Int>?
    /// Average Kelvin of currently-on CT-supporting members clamped to `colorTempRange`.
    public let colorTempKelvin: Int?
    /// Non-nil when every present member belongs to the same non-empty room.
    public let sharedRoomId: String?
    public let sharedRoomName: String?

    public var onCount: Int { onMembers.count }
    public var onlineCount: Int { onlineMembers.count }
    public var totalPresentCount: Int { members.count }
    public var missingMemberCount: Int { missingMemberIds.count }
    /// Unavailable when all present members are offline (or all members are missing).
    public var isAvailable: Bool { !onlineMembers.isEmpty }
    /// On if any online member is on.
    public var isOn: Bool { !onMembers.isEmpty }
    public var supportsColorTemp: Bool { colorTempRange != nil }

    /// Standard card subtitle: `x/y 开启` when available, unavailable text when all members are offline.
    public var subtitle: String {
        guard isAvailable else {
            return L10n.tr("全部离线 · 不可用", "All offline · Unavailable")
        }
        return L10n.tr("\(onCount)/\(totalPresentCount) 开启", "\(onCount)/\(totalPresentCount) On")
    }

    public static func resolve(
        group: LocalLightGroup,
        devices: [SmartDevice],
        markedLightIds: Set<String>
    ) -> LocalLightGroupState {
        Resolver(devices: devices, markedLightIds: markedLightIds).resolve(group)
    }

    struct Resolver {
        let devices: [SmartDevice]
        let markedLightIds: Set<String>
        private let indices: [String: Int]

        init(devices: [SmartDevice], markedLightIds: Set<String>) {
            self.devices = devices
            self.markedLightIds = markedLightIds
            var indices = [String: Int](minimumCapacity: devices.count)
            for index in devices.indices.reversed() { indices[devices[index].id] = index }
            self.indices = indices
        }

        func resolve(_ group: LocalLightGroup) -> LocalLightGroupState {
            LocalLightGroupState.resolve(group: group, markedLightIds: markedLightIds) { id in
                indices[id].map { devices[$0] }
            }
        }
    }

    private static func resolve(
        group: LocalLightGroup,
        markedLightIds: Set<String>,
        lookup: (String) -> SmartDevice?
    ) -> LocalLightGroupState {
        var members: [SmartDevice] = []
        var missingMemberIds: [String] = []
        var ineligibleMemberIds: [String] = []

        for memberId in group.memberIds {
            guard let device = lookup(memberId) else {
                missingMemberIds.append(memberId)
                continue
            }
            guard LocalLightGroup.isEligibleMember(device, markedLightIds: markedLightIds) else {
                ineligibleMemberIds.append(memberId)
                continue
            }
            members.append(device)
        }

        let onlineMembers = members.filter(\.isOnline)
        let onMembers = onlineMembers.filter(\.isActiveOn)

        var dimmableOnline: [LightSpec] = []
        var dimmableOn: [LightSpec] = []
        var ctOnline: [LightSpec] = []
        var ctOn: [LightSpec] = []

        for member in onlineMembers {
            guard case .light(let spec) = member.kind else { continue }
            if spec.brightnessWritable {
                dimmableOnline.append(spec)
                if spec.isOn { dimmableOn.append(spec) }
            }
            if spec.colorWritable, spec.minKelvin < spec.maxKelvin {
                ctOnline.append(spec)
                if spec.isOn { ctOn.append(spec) }
            }
        }

        let supportsBrightness = !dimmableOnline.isEmpty
        let brightnessPercent: Int? = {
            guard supportsBrightness else { return nil }
            let onValues = dimmableOn.compactMap(\.brightnessPercent)
            if !onValues.isEmpty {
                return Self.boundedAverage(onValues, clampedTo: 0...100)
            }
            if !dimmableOn.isEmpty {
                return 80
            }
            let onlineValues = dimmableOnline.compactMap(\.brightnessPercent)
            if !onlineValues.isEmpty {
                return Self.boundedAverage(onlineValues, clampedTo: 0...100)
            }
            return 0
        }()

        let colorTempRange: ClosedRange<Int>? = {
            guard !ctOnline.isEmpty else { return nil }
            let lower = ctOnline.map(\.minKelvin).max() ?? 0
            let upper = ctOnline.map(\.maxKelvin).min() ?? 0
            guard lower < upper else { return nil }
            return lower...upper
        }()

        let colorTempKelvin: Int? = {
            guard let range = colorTempRange else { return nil }
            let onValues = ctOn.compactMap(\.colorTempKelvin)
            if !onValues.isEmpty {
                return Self.boundedAverage(onValues, clampedTo: range)
            }
            let onlineValues = ctOnline.compactMap(\.colorTempKelvin)
            if !onlineValues.isEmpty {
                return Self.boundedAverage(onlineValues, clampedTo: range)
            }
            // Halve each bound first: provider ranges are not magnitude-checked, so a plain
            // `upper - lower` can overflow and crash.
            return range.lowerBound + (range.upperBound / 2 - range.lowerBound / 2)
        }()

        let roomIds = Set(members.map(\.roomId).filter { !$0.isEmpty })
        let sharedRoomId: String? = (roomIds.count == 1 && members.allSatisfy { !$0.roomId.isEmpty })
            ? roomIds.first
            : nil
        let sharedRoomName: String? = sharedRoomId.flatMap { roomId in
            members.first(where: { $0.roomId == roomId })?.roomName
        }

        return LocalLightGroupState(
            group: group,
            members: members,
            missingMemberIds: missingMemberIds,
            ineligibleMemberIds: ineligibleMemberIds,
            onlineMembers: onlineMembers,
            onMembers: onMembers,
            supportsBrightness: supportsBrightness,
            brightnessPercent: brightnessPercent,
            colorTempRange: colorTempRange,
            colorTempKelvin: colorTempKelvin,
            sharedRoomId: sharedRoomId,
            sharedRoomName: sharedRoomName
        )
    }

    /// Clamps each reading to `range` and accumulates in `Double` so malformed telemetry cannot overflow `Int`.
    private static func boundedAverage(_ values: [Int], clampedTo range: ClosedRange<Int>) -> Int {
        guard !values.isEmpty else { return range.lowerBound }
        var total = 0.0
        for value in values {
            let clamped = min(max(value, range.lowerBound), range.upperBound)
            total += Double(clamped)
        }
        let average = (total / Double(values.count)).rounded()
        guard average.isFinite else { return range.lowerBound }
        let bounded = min(max(average, Double(range.lowerBound)), Double(range.upperBound))
        return Int(bounded)
    }

    /// Display-only `SmartDevice` card projection for panel grid layout, sizing, and rendering.
    /// Never stored in `HomeStore.devices` or fed into `allOffTargets` / quick actions / intent parsing.
    public func makeCardDevice() -> SmartDevice {
        SmartDevice(
            id: group.id,
            name: group.name,
            roomId: sharedRoomId ?? "",
            roomName: sharedRoomName ?? "",
            model: LocalLightGroup.cardModel,
            isOnline: isAvailable,
            kind: .light(LightSpec(
                entityId: group.id,
                isOn: isOn,
                brightnessPercent: brightnessPercent,
                colorTempKelvin: colorTempKelvin,
                minKelvin: colorTempRange?.lowerBound ?? 2700,
                maxKelvin: colorTempRange?.upperBound ?? 6500,
                powerWritable: isAvailable,
                brightnessWritable: supportsBrightness,
                colorWritable: supportsColorTemp
            ))
        )
    }
}

/// Persists `LocalLightGroup` entries under `ViewPreferenceKeys.localLightGroups` as a JSON string.
public enum LocalLightGroupStorage {
    public static let storageKey = ViewPreferenceKeys.localLightGroups

    public static func load(defaults: UserDefaults = .standard) -> [LocalLightGroup] {
        decode(data(defaults: defaults))
    }

    static func data(defaults: UserDefaults) -> Data? {
        if let raw = defaults.string(forKey: storageKey) {
            return raw.data(using: .utf8)
        }
        return defaults.data(forKey: storageKey)
    }

    static func decode(_ data: Data?) -> [LocalLightGroup] {
        guard let data,
              let decoded = try? JSONDecoder().decode([LocalLightGroup].self, from: data) else {
            return []
        }
        var seenIds: Set<String> = []
        var result: [LocalLightGroup] = []
        result.reserveCapacity(decoded.count)
        for group in decoded {
            guard !group.name.isEmpty,
                  LocalLightGroup.isGroupId(group.id),
                  seenIds.insert(group.id).inserted else { continue }
            result.append(group)
        }
        return result
    }

    public static func save(_ groups: [LocalLightGroup], defaults: UserDefaults = .standard) {
        if groups.isEmpty {
            defaults.removeObject(forKey: storageKey)
            return
        }
        guard let data = try? JSONEncoder().encode(groups),
              let raw = String(data: data, encoding: .utf8) else { return }
        defaults.set(raw, forKey: storageKey)
    }
}

extension SmartDevice {
    /// True only for display-only cards projected from `LocalLightGroup`.
    public var isLocalLightGroup: Bool {
        LocalLightGroup.isGroupId(id)
    }
}
