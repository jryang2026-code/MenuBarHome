import Foundation

struct UncheckedUserDefaults: @unchecked Sendable {
    let defaults: UserDefaults

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }
}

/// Every defaults key that stores a device id. The canonical-ID chooser reads this index so a
/// Mi-first user keeps the preferences they already saved when Home Assistant joins later.
public enum ViewPreferenceKeys {
    public static let favoriteDeviceIds = "favorite_device_ids"
    public static let favoriteOrder = "favorite_order"
    public static let hiddenDeviceIds = "hidden_device_ids"
    public static let allOffOverrides = "all_off_overrides"
    public static let deviceAliases = "device_aliases"
    public static let tileSizes = "device_tile_sizes"
    public static let customOrder = "device_custom_order"
    public static let groupMap = "device_group_map"
    public static let cameraStreamURLs = "camera_stream_urls_v1"
    public static let lastManualLightId = "last_manual_light_id"
    public static let menuBarTargetId = "menubar_target_id"
    public static let menuBarPinnedReadouts = "menubar_pinned_readouts"
    public static let canonicalDeviceIds = "dual_source_canonical_ids_v1"
    public static let pinnedDeviceSources = "dual_source_pinned_sources_v1"
    /// #104: wall switches the user marked as ordinary lights («这其实是灯»).
    public static let switchesMarkedAsLights = "switches_marked_as_lights"
    /// User-made local virtual light groups keyed by canonical device IDs.
    public static let localLightGroups = "local_light_groups_v1"
    /// Canonical card id → orphaned source ids already merged onto it (#24), stored as flat
    /// `canonical\u{1F}orphan` strings so a relaunch reads exactly what was written. Bookkeeping only:
    /// it is not a preference and stays out of `referencedIDs`.
    public static let adoptedPreferencePairs = "dual_source_adopted_preference_pairs_v1"
}

public enum DevicePreferenceIndex {
    private static let arrays = [
        ViewPreferenceKeys.favoriteDeviceIds, ViewPreferenceKeys.favoriteOrder,
        ViewPreferenceKeys.hiddenDeviceIds, ViewPreferenceKeys.switchesMarkedAsLights,
    ]
    private static let dictionaries = [
        ViewPreferenceKeys.allOffOverrides, ViewPreferenceKeys.cameraStreamURLs, ViewPreferenceKeys.pinnedDeviceSources,
    ]
    private static let jsonCollections = [
        ViewPreferenceKeys.customOrder, ViewPreferenceKeys.deviceAliases, ViewPreferenceKeys.groupMap,
    ]
    fileprivate static let observedKeys = arrays + dictionaries + jsonCollections + [
        ViewPreferenceKeys.tileSizes, ViewPreferenceKeys.lastManualLightId, ViewPreferenceKeys.menuBarTargetId,
        ViewPreferenceKeys.menuBarPinnedReadouts, LocalLightGroupStorage.storageKey,
    ]

    public static func referencedIDs(defaults: UserDefaults = .standard) -> Set<String> {
        referencedIDs(in: Inputs(defaults))
    }

    /// A defaults notification does not identify the edited key. Compare just the values that
    /// contribute IDs before decoding any JSON. For dictionaries only the keys matter.
    struct Inputs: Equatable {
        let lists: [[String]]
        let keys: [Set<String>]
        let collections: [String]
        let tiles: String?
        let lastLight: String?
        let target: String?
        let readouts: [String]
        let groups: Data?

        init(_ defaults: UserDefaults) {
            lists = arrays.compactMap { defaults.stringArray(forKey: $0) }
            keys = dictionaries.compactMap { defaults.dictionary(forKey: $0).map { Set($0.keys) } }
            collections = jsonCollections.compactMap { defaults.string(forKey: $0) }
            tiles = defaults.string(forKey: ViewPreferenceKeys.tileSizes)
            lastLight = defaults.string(forKey: ViewPreferenceKeys.lastManualLightId)
            target = defaults.string(forKey: ViewPreferenceKeys.menuBarTargetId)
            readouts = defaults.stringArray(forKey: ViewPreferenceKeys.menuBarPinnedReadouts) ?? []
            groups = LocalLightGroupStorage.data(defaults: defaults)
        }
    }

    fileprivate static func referencedIDs(in inputs: Inputs) -> Set<String> {
        var ids: Set<String> = []

        func add(_ raw: String?) {
            guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return }
            ids.insert(value)
        }

        func jsonKeys(_ raw: String?) -> [String] {
            guard let data = raw?.data(using: .utf8) else { return [] }
            if let values = try? JSONDecoder().decode([String].self, from: data) {
                return values
            }
            if let values = try? JSONDecoder().decode([String: String].self, from: data) {
                return Array(values.keys)
            }
            return []
        }

        for list in inputs.lists { list.forEach { add($0) } }
        for keys in inputs.keys { keys.forEach { add($0) } }
        for raw in inputs.collections { jsonKeys(raw).forEach { add($0) } }
        for scopedKey in jsonKeys(inputs.tiles) {
            let id = scopedKey.split(separator: "|").last.map(String.init) ?? scopedKey
            add(id)
        }
        add(inputs.lastLight)
        if let target = inputs.target {
            for prefix in ["temp:", "temp_hum:"] where target.hasPrefix(prefix) {
                add(String(target.dropFirst(prefix.count)))
            }
        }
        for token in inputs.readouts {
            add(MenuBarPinnedReadout.extractReferencedID(token))
        }
        for group in LocalLightGroupStorage.decode(inputs.groups) {
            for memberId in group.memberIds {
                add(memberId)
            }
        }
        return ids
    }
}

/// Each composite provider reads the persisted index on its first merge and after a defaults write.
/// The UI can change pins before persistence succeeds, so the in-memory pins are always read live.
final class MergePreferences: NSObject, @unchecked Sendable {
    private let defaults: UserDefaults
    private let pinBox: DeviceSourcePinBox?

    init(defaults: UserDefaults, pinBox: DeviceSourcePinBox?) {
        self.defaults = defaults
        self.pinBox = pinBox
        super.init()
        #if canImport(ObjectiveC)
        guard observesDefaults else { return }
        // Key observation covers edits from outside the process.
        for key in DevicePreferenceIndex.observedKeys {
            defaults.addObserver(self, forKeyPath: key, options: [], context: nil)
        }
        // Replacing a domain via any instance of its suite posts only the general notification.
        NotificationCenter.default.addObserver(
            self, selector: #selector(defaultsChanged(_:)), name: UserDefaults.didChangeNotification, object: nil
        )
        #endif
    }

    #if canImport(ObjectiveC)
    // Custom stores can override the setters without sending Foundation's notifications.
    private var observesDefaults: Bool { type(of: defaults) == UserDefaults.self }
    private let lock = NSLock()
    private var revision: UInt64 = 0
    private final class Index {
        let revision: UInt64
        let inputs: DevicePreferenceIndex.Inputs
        let ids: Set<String>

        init(revision: UInt64, inputs: DevicePreferenceIndex.Inputs, previous: Index?) {
            self.revision = revision
            self.inputs = inputs
            if let previous, previous.inputs == inputs {
                ids = previous.ids
            } else {
                ids = DevicePreferenceIndex.referencedIDs(in: inputs)
            }
        }
    }
    private var index: Index?

    deinit {
        guard observesDefaults else { return }
        NotificationCenter.default.removeObserver(self)
        for key in DevicePreferenceIndex.observedKeys {
            defaults.removeObserver(self, forKeyPath: key)
        }
    }

    override func observeValue(
        forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?
    ) {
        invalidate()
    }

    @objc private func defaultsChanged(_ notification: Notification) {
        invalidate()
    }

    private func invalidate() {
        lock.withLock { revision &+= 1 }
    }
    #endif

    func persistedIDs(
        readInputs: (UserDefaults) -> DevicePreferenceIndex.Inputs = DevicePreferenceIndex.Inputs.init
    ) -> Set<String> {
        #if canImport(ObjectiveC)
        var previousAttempt: Index?
        while observesDefaults {
            let (current, start) = lock.withLock { (index, revision) }
            if let current, current.revision == start { return current.ids }
            // A writer may notify under a defaults lock, so read outside ours. The current
            // merge can persist a canonical ID, so only return a read that survived validation.
            let loaded = Index(revision: start, inputs: readInputs(defaults), previous: previousAttempt ?? current)
            let accepted = lock.withLock {
                guard revision == start else { return false }
                index = loaded
                return true
            }
            if accepted { return loaded.ids }
            // Re-read every input. An unrelated notification can spare us another JSON decode
            // only if the fresh inputs match the previous attempt.
            previousAttempt = loaded
        }
        #endif
        return DevicePreferenceIndex.referencedIDs(in: readInputs(defaults))
    }

    func referencedIDs() -> Set<String> {
        var result = persistedIDs()
        if let pinBox {
            for id in pinBox.get().keys where !result.contains(id) { result.insert(id) }
        }
        return result
    }

    func pinnedBackends() -> [String: HomeBackend] {
        pinBox?.get() ?? DeviceSourcePinStorage.load(defaults: defaults)
    }
}
