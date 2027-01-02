import Foundation
import Testing
@testable import MijiaCore

@Suite("DualSourceHomeProvider LAN Retry (MBH-17)", .timeLimit(.minutes(1)))
struct DualSourceRetryLANTests {
    private actor RecordingRetryLANProvider: HomeProvider {
        private var continuation: AsyncStream<HomeProviderEvent>.Continuation?
        private var pendingEvents: [HomeProviderEvent] = []
        private(set) var retriedDeviceIDs: [String?] = []

        nonisolated func events() -> AsyncStream<HomeProviderEvent> {
            AsyncStream { continuation in
                Task { await self.attach(continuation) }
            }
        }

        private func attach(_ continuation: AsyncStream<HomeProviderEvent>.Continuation) {
            self.continuation = continuation
            for event in pendingEvents {
                continuation.yield(event)
            }
            pendingEvents.removeAll()
        }

        func emit(_ event: HomeProviderEvent) {
            if let continuation {
                continuation.yield(event)
            } else {
                pendingEvents.append(event)
            }
        }

        func execute(_ command: DeviceCommand) async throws {}
        func refreshNow() async {}

        func retryLAN(deviceId: String?) async {
            retriedDeviceIDs.append(deviceId)
        }

        func clearRetries() {
            retriedDeviceIDs.removeAll()
        }

        func shutdown() async {
            continuation?.finish()
            continuation = nil
        }
    }

    private static func makeLight(id: String, entityId: String, name: String = "Desk Lamp") -> SmartDevice {
        SmartDevice(
            id: id,
            name: name,
            roomId: "study",
            roomName: "Study",
            model: "yeelink.light.color4",
            isOnline: true,
            kind: .light(LightSpec(entityId: entityId, isOn: true, brightnessPercent: 60))
        )
    }

    private static func makeSnapshot(
        devices: [SmartDevice],
        identities: [String: DeviceSourceIdentity]
    ) -> SynthesizedHome {
        var home = SynthesizedHome(devices: devices, scenes: [])
        home.deviceIdentities = identities
        return home
    }

    private static func identity(mac: String, uniqueId: String, name: String = "Desk Lamp") -> DeviceSourceIdentity {
        DeviceSourceIdentity(
            dids: [],
            macAddresses: [mac],
            uniqueIds: [uniqueId],
            model: "yeelink.light.color4",
            name: name,
            roomName: "Study",
            kindTag: .light
        )
    }

    private static func nextSnapshot(
        from iterator: inout AsyncStream<HomeProviderEvent>.AsyncIterator,
        matching predicate: (SynthesizedHome) -> Bool
    ) async -> SynthesizedHome? {
        while let event = await iterator.next() {
            if case .snapshotUpdated(let home) = event, predicate(home) {
                return home
            }
        }
        return nil
    }

    @Test("HA-routed card probes only Mi source ids present in the latest merge result and keeps remembered ids")
    func haRoutedCardProbesOnlyCurrentMiSourceIDs() async throws {
        let ha = RecordingRetryLANProvider()
        let mi = RecordingRetryLANProvider()
        let dual = DualSourceHomeProvider(homeAssistant: ha, xiaomiCloud: mi)
        let stream = dual.events()
        var iterator = stream.makeAsyncIterator()

        let mac = "AA:BB:CC:DD:EE:01"
        let haDev = Self.makeLight(id: "ha-lamp", entityId: "light.desk_lamp")
        let haSnap = Self.makeSnapshot(
            devices: [haDev],
            identities: ["ha-lamp": Self.identity(mac: mac, uniqueId: "ha-lamp")]
        )

        let miOld = Self.makeLight(id: "mi-old", entityId: "miot:mi-old:2.1")
        let miSnap1 = Self.makeSnapshot(
            devices: [miOld],
            identities: ["mi-old": Self.identity(mac: mac, uniqueId: "mi-old")]
        )

        await ha.emit(.statusChanged(.connected))
        await mi.emit(.statusChanged(.connected))
        await ha.emit(.snapshotUpdated(haSnap))
        await mi.emit(.snapshotUpdated(miSnap1))

        let firstMerged = try #require(await Self.nextSnapshot(from: &iterator) { home in
            home.deviceBackends["ha-lamp"] == .homeAssistant
                && dual.miSourceIDs(forCanonicalIDs: ["ha-lamp"]).contains("mi-old")
        })
        #expect(firstMerged.devices.map(\.id) == ["ha-lamp"])

        // Snapshot 2 replaces `mi-old` with `mi-current` for the same physical device.
        let miCurrent = Self.makeLight(id: "mi-current", entityId: "miot:mi-current:2.1")
        let miSnap2 = Self.makeSnapshot(
            devices: [miCurrent],
            identities: ["mi-current": Self.identity(mac: mac, uniqueId: "mi-current")]
        )
        await mi.emit(.snapshotUpdated(miSnap2))

        let secondMerged = try #require(await Self.nextSnapshot(from: &iterator) { home in
            home.deviceBackends["ha-lamp"] == .homeAssistant
                && dual.miSourceIDs(forCanonicalIDs: ["ha-lamp"]) == Set(["mi-old", "mi-current"])
        })
        #expect(secondMerged.devices.map(\.id) == ["ha-lamp"])

        // The first merge after a replacement may still settle the canonical registry.
        // Subsequent brightness changes reuse the layout, including its source IDs.
        for brightness in [70, 80] {
            var updated = haSnap
            updated.devices[0].kind = .light(LightSpec(
                entityId: "light.desk_lamp", isOn: true, brightnessPercent: brightness
            ))
            await ha.emit(.snapshotUpdated(updated))
            _ = try #require(await Self.nextSnapshot(from: &iterator) { home in
                guard case .light(let light) = home.devices.first?.kind else { return false }
                return light.brightnessPercent == brightness
            })
            #expect(dual.canonicalID(forSourceID: "mi-current", backend: .xiaomiCloud) == "ha-lamp")
            #expect(dual.canonicalID(forSourceID: "mi-old", backend: .xiaomiCloud) == "ha-lamp")
        }

        await dual.retryLAN(deviceId: "ha-lamp")

        #expect(await mi.retriedDeviceIDs == ["mi-current"])
        #expect(await ha.retriedDeviceIDs == ["ha-lamp"])
        // Remembered historical ids in CanonicalSourceIDBox must remain intact.
        #expect(dual.miSourceIDs(forCanonicalIDs: ["ha-lamp"]) == Set(["mi-old", "mi-current"]))

        // Snapshot 3 drops Mi's copy completely; HA still routes `ha-lamp` with no current Mi id.
        await ha.clearRetries()
        await mi.clearRetries()
        await mi.emit(.snapshotUpdated(SynthesizedHome(devices: [], scenes: [])))

        _ = try #require(await Self.nextSnapshot(from: &iterator) { home in
            home.devices.map(\.id) == ["ha-lamp"]
                && home.deviceBackends["ha-lamp"] == .homeAssistant
        })

        await dual.retryLAN(deviceId: "ha-lamp")

        #expect(await mi.retriedDeviceIDs.isEmpty)
        #expect(await ha.retriedDeviceIDs == ["ha-lamp"])
        #expect(dual.miSourceIDs(forCanonicalIDs: ["ha-lamp"]) == Set(["mi-old", "mi-current"]))

        await dual.shutdown()
    }

    @Test("Mi-routed card retryLAN behaviour stays unchanged")
    func miRoutedCardProbesActiveRouteDirectly() async throws {
        let ha = RecordingRetryLANProvider()
        let mi = RecordingRetryLANProvider()
        let dual = DualSourceHomeProvider(
            homeAssistant: ha,
            xiaomiCloud: mi,
            initialCanonicalIDs: [
                "ha:ha-mi-card": "ha-mi-card",
                "mi:mi-historical": "ha-mi-card",
            ],
            pinnedBackends: { ["ha-mi-card": .xiaomiCloud] }
        )
        let stream = dual.events()
        var iterator = stream.makeAsyncIterator()

        let mac = "AA:BB:CC:DD:EE:02"
        let haDev = Self.makeLight(id: "ha-mi-card", entityId: "light.pinned_lamp", name: "Pinned Lamp")
        let miActive = Self.makeLight(id: "mi-active", entityId: "miot:mi-active:2.1", name: "Pinned Lamp")

        await ha.emit(.statusChanged(.connected))
        await mi.emit(.statusChanged(.connected))
        await ha.emit(.snapshotUpdated(Self.makeSnapshot(
            devices: [haDev],
            identities: ["ha-mi-card": Self.identity(mac: mac, uniqueId: "ha-mi-card", name: "Pinned Lamp")]
        )))
        await mi.emit(.snapshotUpdated(Self.makeSnapshot(
            devices: [miActive],
            identities: ["mi-active": Self.identity(mac: mac, uniqueId: "mi-active", name: "Pinned Lamp")]
        )))

        _ = try #require(await Self.nextSnapshot(from: &iterator) { home in
            home.deviceBackends["ha-mi-card"] == .xiaomiCloud
        })

        await dual.retryLAN(deviceId: "ha-mi-card")

        #expect(await mi.retriedDeviceIDs == ["mi-active"])
        #expect(await ha.retriedDeviceIDs.isEmpty)
        #expect(dual.miSourceIDs(forCanonicalIDs: ["ha-mi-card"]) == Set(["mi-historical", "mi-active"]))

        await dual.shutdown()
    }
}
