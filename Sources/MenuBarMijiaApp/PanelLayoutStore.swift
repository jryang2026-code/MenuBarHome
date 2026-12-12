import Foundation
import Observation
import SwiftUI

/// The panel's saved card order and card sizes, decoded once and written through.
///
/// The panel and every card read these JSON preferences. With `@AppStorage` each view decoded its
/// own copy and the panel kept hand-written `live*` mirrors, because `@AppStorage` republishes a
/// moment after a write and a drag would otherwise flicker back. This module holds the decoded
/// value as the truth, publishes it immediately, and persists it to the same keys, so older builds
/// and tests that read the keys see the same data.
///
/// There is one instance per `UserDefaults` (the store's suite in tests, `.standard` in the app).
@MainActor
@Observable
final class PanelLayoutStore {
    private(set) var order: [String]
    private(set) var sizes: [String: TileSize]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored nonisolated(unsafe) private var observer: NSObjectProtocol?
    @ObservationIgnored private var lastOrderRaw: String
    @ObservationIgnored private var lastSizesRaw: String
    @ObservationIgnored private var isWritingSelf = false
    @ObservationIgnored private(set) var externalDecodeCount = 0

    private static let instances = NSMapTable<UserDefaults, PanelLayoutStore>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .weakMemory
    )

    /// The layout saved in `defaults`, shared by every view that renders from it.
    static func shared(for defaults: UserDefaults) -> PanelLayoutStore {
        if let existing = instances.object(forKey: defaults) { return existing }
        let created = PanelLayoutStore(defaults: defaults)
        instances.setObject(created, forKey: defaults)
        return created
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let initialOrderRaw = defaults.string(forKey: DeviceLayoutPrefs.orderKey) ?? "[]"
        let initialSizesRaw = defaults.string(forKey: DeviceLayoutPrefs.storageKey) ?? "{}"
        lastOrderRaw = initialOrderRaw
        lastSizesRaw = initialSizesRaw
        order = DeviceLayoutPrefs.decodeOrder(initialOrderRaw)
        sizes = DeviceLayoutPrefs.decode(initialSizesRaw)
        // A write that did not come through here (another process, a migration, a test seeding the
        // keys) still reaches the panel.
        observer = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: defaults,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reloadIfChangedElsewhere() }
        }
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: Reads

    /// The saved size of `deviceId` on the page `scope` (room id or "all"), before `.auto` is resolved.
    func size(of deviceId: String, scope: String) -> TileSize {
        DeviceLayoutPrefs.lookup(sizes, id: deviceId, scope: scope)
    }

    // MARK: Writes

    func setOrder(_ next: [String]) {
        guard next != order else { return }
        order = next
        let raw = DeviceLayoutPrefs.encodeOrder(next)
        lastOrderRaw = raw
        isWritingSelf = true
        defer { isWritingSelf = false }
        defaults.set(raw, forKey: DeviceLayoutPrefs.orderKey)
    }

    func setSize(_ size: TileSize, of deviceId: String, scope: String) {
        var next = sizes
        next[DeviceLayoutPrefs.scopedKey(id: deviceId, scope: scope)] = size
        let raw = DeviceLayoutPrefs.encode(next)
        let normalized = DeviceLayoutPrefs.decode(raw)
        guard normalized != sizes else { return }
        sizes = normalized
        lastSizesRaw = raw
        isWritingSelf = true
        defer { isWritingSelf = false }
        defaults.set(raw, forKey: DeviceLayoutPrefs.storageKey)
    }

    private func reloadIfChangedElsewhere() {
        guard !isWritingSelf else { return }
        let orderRaw = defaults.string(forKey: DeviceLayoutPrefs.orderKey) ?? "[]"
        let sizesRaw = defaults.string(forKey: DeviceLayoutPrefs.storageKey) ?? "{}"
        let orderChanged = orderRaw != lastOrderRaw
        let sizesChanged = sizesRaw != lastSizesRaw
        guard orderChanged || sizesChanged else { return }

        lastOrderRaw = orderRaw
        lastSizesRaw = sizesRaw
        externalDecodeCount += 1

        let nextOrder = orderChanged ? DeviceLayoutPrefs.decodeOrder(orderRaw) : order
        let nextSizes = sizesChanged ? DeviceLayoutPrefs.decode(sizesRaw) : sizes
        guard nextOrder != order || nextSizes != sizes else { return }
        withAnimation(AppleMotion.resolve(.surface)) {
            if nextOrder != order { order = nextOrder }
            if nextSizes != sizes { sizes = nextSizes }
        }
    }
}
