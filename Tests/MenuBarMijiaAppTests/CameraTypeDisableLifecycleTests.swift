import AppKit
import Foundation
import PreferencesTestSupport
import StateTestSupport
import Testing
@testable import MijiaCore
@testable import MenuBarMijiaApp

private actor CameraTypeRecorder {
    private(set) var events: [String] = []
    func record(_ event: String) { events.append(event) }
}

private actor CameraTypeProvider: HomeProvider {
    let recorder: CameraTypeRecorder
    var stopGate: ShutdownGate?

    init(recorder: CameraTypeRecorder, stopGate: ShutdownGate? = nil) {
        self.recorder = recorder
        self.stopGate = stopGate
    }

    nonisolated func events() -> AsyncStream<HomeProviderEvent> {
        AsyncStream { $0.finish() }
    }

    func execute(_ command: DeviceCommand) async throws {
        await recorder.record("execute")
    }

    func refreshNow() async {}

    func resolveCameraStream(for device: SmartDevice) async throws -> CameraStreamSource {
        await recorder.record("resolve:\(device.id)")
        return .demo(deviceId: device.id)
    }

    func stopCameraStream(for device: SmartDevice) async {
        await recorder.record("stop:\(device.id)")
        if let stopGate {
            await stopGate.park()
        }
    }
}

/// Parks stream stop until the test opens it.
private final class ShutdownGate: Sendable {
    private let entered: AsyncStream<Void>
    private let enteredContinuation: AsyncStream<Void>.Continuation
    private let released: AsyncStream<Void>
    private let releasedContinuation: AsyncStream<Void>.Continuation

    init() {
        (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
        (released, releasedContinuation) = AsyncStream<Void>.makeStream()
    }

    func park() async {
        enteredContinuation.yield()
        enteredContinuation.finish()
        for await _ in released { break }
    }

    func waitUntilParked() async {
        for await _ in entered { break }
    }

    func open() {
        releasedContinuation.yield()
        releasedContinuation.finish()
    }
}

/// P3c-CM in the panel: closing the camera type clears frames and lets the active session stop;
/// a reopen waits for that and starts one stream on demand.
@Suite("Camera type disable lifecycle", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct CameraTypeDisableLifecycleTests {
    private static func camera(_ id: String) -> SmartDevice {
        SmartDevice(
            id: id, name: "摄像机 \(id)", roomId: "living", roomName: "客厅",
            model: "chuangmi.camera.061a01", isOnline: true,
            kind: .camera(CameraSpec(entityId: "camera.\(id)", isOn: true, streamEntityId: "camera.\(id)"))
        )
    }

    private static func setCamera(_ enabled: Bool, in store: HomeStore) {
        var selection = store.capabilitySelection
        if enabled { selection.enabledCategories.insert(.camera) } else { selection.enabledCategories.remove(.camera) }
        store.capabilitySelection = selection
    }

    private static func makeRig(stopGate: ShutdownGate? = nil) -> (CameraLivePanelController, HomeStore, CameraTypeRecorder, InMemoryUserDefaults) {
        // One instance for the controller's frames and for the store: a second
        // `UserDefaults(suiteName:)` reads through cfprefsd and can serve a stale cache (#309).
        let defaults = InMemoryUserDefaults()
        let recorder = CameraTypeRecorder()
        let store = HomeStore(provider: CameraTypeProvider(recorder: recorder, stopGate: stopGate), defaults: defaults)
        store.devices = [camera("cam-a"), camera("cam-b")]
        let controller = CameraLivePanelController()
        controller.presentsActively = false
        controller.frameDefaults = defaults
        controller.install(with: store)
        return (controller, store, recorder, defaults)
    }

    @Test("Closing the camera type clears frames and stops active sessions in order")
    func closingReleasesEverythingInOrder() async throws {
        let (controller, store, recorder, _) = Self.makeRig()
        defer { controller.closePanel() }

        controller.present(device: Self.camera("cam-a"))
        try await awaitState { controller.streamSource != nil }
        controller.present(device: Self.camera("cam-b"))
        #expect(controller.activeDeviceId == "cam-b")

        Self.setCamera(false, in: store)
        #expect(controller.activeDeviceId == nil)
        #expect(controller.streamSource == nil)
        #expect(controller.snapshotImage == nil)
        #expect(!controller.isLoadingStream)
        #expect(controller.errorMessage == nil)
        #expect(controller.panelWindow?.isVisible != true)

        try await #require(controller.cameraTypeShutdownTask).value
        let released = await recorder.events
        #expect(released == ["resolve:cam-a", "stop:cam-a", "stop:cam-b"])
        #expect(controller.cameraTypeShutdownTask == nil)
        #expect(controller.pendingStopCount == 0)
    }

    @Test("A quick close and reopen waits for the stream stop and starts one stream")
    func reopenWaitsForTheRelease() async throws {
        let gate = ShutdownGate()
        let (controller, store, recorder, _) = Self.makeRig(stopGate: gate)
        defer { controller.closePanel() }

        controller.present(device: Self.camera("cam-a"))
        try await awaitState { controller.streamSource != nil }

        Self.setCamera(false, in: store)
        Self.setCamera(true, in: store)
        controller.present(device: Self.camera("cam-a"))
        #expect(controller.isLoadingStream)

        await gate.waitUntilParked()
        gate.open()
        try await awaitState { controller.streamSource != nil }

        #expect(await recorder.events == [
            "resolve:cam-a", "stop:cam-a", "resolve:cam-a"
        ])
        #expect(controller.activeDeviceId == "cam-a")
        #expect(!(await recorder.events.contains("execute")))
    }
}
