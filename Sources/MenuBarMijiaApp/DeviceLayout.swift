import SwiftUI
import AppKit
import MijiaCore
import os

final class RawJSONDecodeCache<Value: Sendable>: Sendable {
    private struct State: Sendable {
        var entries: [String: Value] = [:]
        var order: [String] = []
        var decodeCount: Int = 0
    }

    private let capacity: Int
    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(capacity: Int = 8) {
        self.capacity = max(1, capacity)
    }

    func value(for raw: String, decode: (String) -> Value) -> Value {
        if let cached = lock.withLock({ $0.entries[raw] }) {
            return cached
        }
        let decoded = decode(raw)
        lock.withLock { state in
            if state.entries[raw] != nil { return }
            if state.order.count >= capacity, let evicted = state.order.first {
                state.order.removeFirst()
                state.entries.removeValue(forKey: evicted)
            }
            state.entries[raw] = decoded
            state.order.append(raw)
            state.decodeCount &+= 1
        }
        return decoded
    }

    var decodeCount: Int {
        lock.withLock { $0.decodeCount }
    }

    func reset() {
        lock.withLock { state in
            state.entries.removeAll(keepingCapacity: false)
            state.order.removeAll(keepingCapacity: false)
            state.decodeCount = 0
        }
    }
}

/// Per-device card size picked from the card's context menu.
public enum TileSize: String, CaseIterable, Identifiable, Sendable {
    case auto, small, half, hero, full, panel

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .auto: return L10n.tr("自动", "Auto")
        case .small: return L10n.tr("圆钮 (1×1)", "Round (1×1)")
        case .half: return L10n.tr("胶囊 (2×1)", "Capsule (2×1)")
        case .hero: return L10n.tr("方砖 (2×2)", "Square (2×2)")
        case .full: return L10n.tr("整行 (4×1)", "Full Row (4×1)")
        case .panel: return L10n.tr("常驻展开", "Always Expanded")
        }
    }

    public var symbol: String {
        switch self {
        case .auto: return "wand.and.stars"
        case .small: return "circle.grid.2x2"
        case .half: return "rectangle.split.2x1"
        case .hero: return "square.grid.2x2"
        case .full: return "rectangle"
        case .panel: return "rectangle.expand.vertical"
        }
    }

    public var overviewSlotSize: OverviewSlotSize {
        switch self {
        case .small: .small
        case .auto, .half: .half
        case .hero: .hero
        case .full: .full
        case .panel: .panel
        }
    }
}

/// Stores `[deviceId: TileSize]` as JSON under one defaults key so views can observe it with `@AppStorage`.
public enum DeviceLayoutPrefs {
    public static let storageKey = ViewPreferenceKeys.tileSizes
    static let sizeCache = RawJSONDecodeCache<[String: TileSize]>()
    static let orderCache = RawJSONDecodeCache<[String]>()

    public static func decode(_ raw: String) -> [String: TileSize] {
        guard !raw.isEmpty, raw != "{}" else { return [:] }
        return sizeCache.value(for: raw) { raw in
            guard let data = raw.data(using: .utf8),
                  let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
            return dict.compactMapValues(TileSize.init(rawValue:))
        }
    }

    public static func encode(_ sizes: [String: TileSize]) -> String {
        // A page-scoped "auto" is kept: it overrides a non-auto default set for every page.
        let dict = sizes.filter { $0.value != .auto || $0.key.contains("|") }.mapValues(\.rawValue)
        guard let data = try? JSONEncoder().encode(dict) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func lookup(_ sizes: [String: TileSize], id: String, scope: String) -> TileSize {
        if let exact = sizes[scopedKey(id: id, scope: scope)] {
            return exact
        }
        if let slash = scope.firstIndex(of: "/") {
            let rawRoomId = String(scope[scope.index(after: slash)...])
            if let legacyRoomScoped = sizes[scopedKey(id: id, scope: rawRoomId)] {
                return legacyRoomScoped
            }
        }
        return sizes[id] ?? .auto
    }

    public static func scopedKey(id: String, scope: String) -> String { "\(scope)|\(id)" }

    /// Resolves `.auto` into a concrete size for the current grid mode and climate setting.
    public static func resolved(_ size: TileSize, device: SmartDevice, compactGrid: Bool, climatePanel: Bool) -> TileSize {
        guard size == .auto else { return size }
        if case .climate = device.kind, climatePanel { return .full }
        return compactGrid ? .half : .full
    }
}

// MARK: - Custom Order

extension DeviceLayoutPrefs {
    public static let orderKey = ViewPreferenceKeys.customOrder

    public static func decodeOrder(_ raw: String) -> [String] {
        guard !raw.isEmpty, raw != "[]" else { return [] }
        return orderCache.value(for: raw) { raw in
            guard let data = raw.data(using: .utf8),
                  let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
            return ids
        }
    }

    public static func encodeOrder(_ ids: [String]) -> String {
        guard let data = try? JSONEncoder().encode(ids) else { return "[]" }
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    /// Sorts by the saved order; devices not in it keep their incoming order after the known ones.
    public static func apply(order: [String], to devices: [SmartDevice]) -> [SmartDevice] {
        guard !order.isEmpty else { return devices }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return devices.enumerated().sorted { a, b in
            let ra = rank[a.element.id] ?? (order.count + a.offset)
            let rb = rank[b.element.id] ?? (order.count + b.offset)
            return ra < rb
        }.map(\.element)
    }
}

// MARK: - Edit Mode (drag to reorder; card size via right-click menu)

private struct LayoutEditingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    public var isEditingLayout: Bool {
        get { self[LayoutEditingKey.self] }
        set { self[LayoutEditingKey.self] = newValue }
    }
}

enum TileSpace {
    static let name = "device_tiles"
}

/// Card frames in the tile coordinate space, used to find which card the pointer is over.
struct TileFramesKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

// MARK: - Device Display Aliases & Collapsed Sections

public enum DeviceAliasPrefs {
    /// `[deviceId: display name]`; local to this app, the Mi Home name is untouched.
    public static let aliasesKey = ViewPreferenceKeys.deviceAliases
    public static let collapsedSectionsKey = "device_groups_collapsed"
    static let mapCache = RawJSONDecodeCache<[String: String]>()
    static let setCache = RawJSONDecodeCache<Set<String>>()

    public static func map(_ raw: String) -> [String: String] {
        guard !raw.isEmpty, raw != "{}" else { return [:] }
        return mapCache.value(for: raw) { raw in
            (try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8))) ?? [:]
        }
    }

    public static func encode(_ map: [String: String]) -> String {
        (try? String(data: JSONEncoder().encode(map), encoding: .utf8)) ?? "{}"
    }

    public static func set(_ raw: String) -> Set<String> {
        guard !raw.isEmpty, raw != "[]" else { return [] }
        return setCache.value(for: raw) { raw in
            Set((try? JSONDecoder().decode([String].self, from: Data(raw.utf8))) ?? [])
        }
    }

    public static func encode(_ set: Set<String>) -> String {
        (try? String(data: JSONEncoder().encode(set.sorted()), encoding: .utf8)) ?? "[]"
    }
}

// MARK: - Room Display Preferences (#146)

/// Persisted room display preferences: `[roomId: alias]` plus a custom room order.
///
/// Both are JSON strings so the panel can observe them through `@AppStorage`. Preferences are
/// keyed by room id and never pruned: a room that disappears from a snapshot keeps its alias and
/// slot, and unknown ids are simply ignored when the order is applied.
public enum RoomPrefs {
    public static let aliasesKey = "room_aliases"
    public static let orderKey = "room_custom_order"
    static let aliasesCache = RawJSONDecodeCache<[String: String]>()
    static let orderCache = RawJSONDecodeCache<[String]>()

    public static func decodeAliases(_ raw: String) -> [String: String] {
        guard !raw.isEmpty, raw != "{}" else { return [:] }
        return aliasesCache.value(for: raw) { raw in
            (try? JSONDecoder().decode([String: String].self, from: Data(raw.utf8))) ?? [:]
        }
    }

    public static func encodeAliases(_ aliases: [String: String]) -> String {
        let cleaned = aliases.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
        return (try? String(data: JSONEncoder().encode(cleaned), encoding: .utf8)) ?? "{}"
    }

    public static func decodeOrder(_ raw: String) -> [String] {
        guard !raw.isEmpty, raw != "[]" else { return [] }
        return orderCache.value(for: raw) { raw in
            (try? JSONDecoder().decode([String].self, from: Data(raw.utf8))) ?? []
        }
    }

    public static func encodeOrder(_ ids: [String]) -> String {
        let unique = RoomPrefs.deduped(ids)
        return (try? String(data: JSONEncoder().encode(unique), encoding: .utf8)) ?? "[]"
    }

    /// The user's alias for `roomId`, or `nil` when it is unset or blank.
    public static func alias(for roomId: String, in aliases: [String: String]) -> String? {
        guard let alias = aliases[roomId]?.trimmingCharacters(in: .whitespaces), !alias.isEmpty else { return nil }
        return alias
    }

    /// Sorts rooms by the saved order; rooms not in it keep their incoming order after the known
    /// ones, and ids that no longer match a room are ignored.
    public static func apply(order: [String], to rooms: [RoomArea]) -> [RoomArea] {
        guard !order.isEmpty else { return rooms }
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return rooms.enumerated().sorted { lhs, rhs in
            let left = rank[lhs.element.id] ?? (order.count + lhs.offset)
            let right = rank[rhs.element.id] ?? (order.count + rhs.offset)
            return left < right
        }.map(\.element)
    }

    /// Room ids in display order: the order the strip draws and Tab/Shift-Tab traverse. Rooms the
    /// saved order does not know yet follow the ranked ones.
    public static func displayIds(order: [String], rooms: [RoomArea]) -> [String] {
        apply(order: order, to: rooms).map(\.id)
    }

    /// The saved room order in `defaults`; empty when the user has not reordered.
    public static func storedOrder(from defaults: UserDefaults = .standard) -> [String] {
        decodeOrder(defaults.string(forKey: orderKey) ?? "[]")
    }

    /// Saved order seeded with every currently visible room, so a move never drops an id that
    /// belongs to a room which is temporarily missing from the snapshot.
    public static func seededOrder(_ order: [String], rooms: [RoomArea]) -> [String] {
        var result = order
        let known = Set(result)
        for room in rooms where !known.contains(room.id) {
            result.append(room.id)
        }
        return result
    }

    /// Moves `id` next to `target` (drag reorder). Unknown ids are a no-op.
    public static func move(_ order: [String], id: String, relativeTo target: String, after: Bool) -> [String] {
        guard id != target, order.contains(id), order.contains(target) else { return order }
        var result = order
        result.removeAll { $0 == id }
        guard let index = result.firstIndex(of: target) else { return order }
        result.insert(id, at: after ? index + 1 : index)
        return result
    }

    /// Moves `id` by one visible slot left (`delta < 0`) or right (`delta > 0`). Hidden ids keep
    /// their stored slot and are skipped while walking to the neighbouring visible room; shifting
    /// a hidden id is a no-op.
    public static func shift(_ order: [String], id: String, by delta: Int, visible: Set<String>) -> [String] {
        guard delta != 0, visible.contains(id), let from = order.firstIndex(of: id) else { return order }
        let step = delta > 0 ? 1 : -1
        var to = from + step
        while order.indices.contains(to), !visible.contains(order[to]) {
            to += step
        }
        guard order.indices.contains(to) else { return order }
        var result = order
        result.swapAt(from, to)
        return result
    }
}

enum LocalLightGroupEditorTarget: Identifiable, Equatable {
    case create(preselectedMemberId: String? = nil)
    case edit(String)

    var id: String {
        switch self {
        case .create(let preselected): return "create:\(preselected ?? "")"
        case .edit(let groupId): return "edit:\(groupId)"
        }
    }
}

/// Panel-wide UI requests raised from deep inside cards (context menus cannot host text input).
@MainActor
@Observable
final class LayoutUIState {
    static let shared = LayoutUIState()
    /// Non-nil while renaming that device (local display name only).
    var renamingDeviceId: String?
    /// Non-nil while renaming that room (local display name only).
    var renamingRoomId: String?
    /// Non-nil while creating or editing a user-made local light group.
    var editingLocalLightGroup: LocalLightGroupEditorTarget?
    var isEditingLayoutRequested = false
    var editMode: PanelEditMode = .none
    /// The reorder session's in-memory order and aliases; `nil` outside `roomOrder`. Dragging writes
    /// only here, so `@AppStorage` never republishes mid-drag.
    var roomOrderDraft: RoomOrderDraft?
    /// The same session's kind-chip order; `nil` outside `roomOrder`.
    var kindOrderDraft: RoomOrderDraft?
    /// Which of the two lists the order session shows.
    var orderTarget: OrderListTarget = .rooms
    /// Keyboard / VoiceOver focus inside the order list (a room id, or a kind's raw value).
    var focusedRoomId: String?
}
