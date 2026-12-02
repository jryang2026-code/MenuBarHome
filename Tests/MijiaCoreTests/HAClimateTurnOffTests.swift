import Foundation
import Testing
@testable import MijiaCore

@Suite("Home Assistant climate turn-off service mapping (#648)", .timeLimit(.minutes(1)))
struct HAClimateTurnOffTests {
    @Test("Climate off uses set_hvac_mode: off when supported_features lacks TURN_OFF (128) and hvac_modes contains off")
    func lacksTurnOffWithOffModeUsesSetHvacMode() {
        for features in [0, 1, 127, 256, 257] {
            let caps = HAClimateCapabilities(supportedFeatures: features, hvacModes: ["cool", "heat", "off"])
            let call = HAWebSocketProvider.mapCommandToService(
                .setClimatePower(entityId: "climate.living_ac", isOn: false, fallbackMode: "cool"),
                climateCapabilities: caps
            )
            #expect(call.domain == "climate")
            #expect(call.service == "set_hvac_mode")
            #expect(call.payload["entity_id"] as? String == "climate.living_ac")
            #expect(call.payload["hvac_mode"] as? String == "off")
            #expect(call.payload.count == 2)
        }
    }

    @Test("Climate off keeps climate.turn_off when supported_features includes TURN_OFF (128)")
    func supportsTurnOffKeepsTurnOffService() {
        for features in [128, 129, 385] {
            let caps = HAClimateCapabilities(supportedFeatures: features, hvacModes: ["cool", "heat", "off"])
            let call = HAWebSocketProvider.mapCommandToService(
                .setClimatePower(entityId: "climate.living_ac", isOn: false, fallbackMode: "cool"),
                climateCapabilities: caps
            )
            #expect(call.domain == "climate")
            #expect(call.service == "turn_off")
            #expect(call.payload["entity_id"] as? String == "climate.living_ac")
            #expect(call.payload["hvac_mode"] == nil)
            #expect(call.payload.count == 1)
        }
    }

    @Test("Climate off keeps climate.turn_off when supported_features is unknown or invalid")
    func unknownSupportedFeaturesKeepsTurnOffService() {
        let defaultCall = HAWebSocketProvider.mapCommandToService(
            .setClimatePower(entityId: "climate.living_ac", isOn: false, fallbackMode: "cool")
        )
        #expect(defaultCall.domain == "climate")
        #expect(defaultCall.service == "turn_off")
        #expect(defaultCall.payload["entity_id"] as? String == "climate.living_ac")
        #expect(defaultCall.payload["hvac_mode"] == nil)

        let missingFeatures = HAClimateCapabilities(supportedFeatures: nil, hvacModes: ["cool", "off"])
        let missingCall = HAWebSocketProvider.mapCommandToService(
            .setClimatePower(entityId: "climate.living_ac", isOn: false, fallbackMode: "cool"),
            climateCapabilities: missingFeatures
        )
        #expect(missingCall.domain == "climate")
        #expect(missingCall.service == "turn_off")
        #expect(missingCall.payload["hvac_mode"] == nil)

        let negativeFeatures = HAClimateCapabilities(supportedFeatures: -256, hvacModes: ["cool", "off"])
        let negativeCall = HAWebSocketProvider.mapCommandToService(
            .setClimatePower(entityId: "climate.living_ac", isOn: false, fallbackMode: "cool"),
            climateCapabilities: negativeFeatures
        )
        #expect(negativeCall.domain == "climate")
        #expect(negativeCall.service == "turn_off")
        #expect(negativeCall.payload["hvac_mode"] == nil)
    }

    @Test("Climate off keeps climate.turn_off when supported_features lacks 128 and hvac_modes omits off")
    func lacksOffInHvacModesKeepsTurnOffService() {
        for modes in [["cool", "heat"], []] {
            let caps = HAClimateCapabilities(supportedFeatures: 1, hvacModes: modes)
            let call = HAWebSocketProvider.mapCommandToService(
                .setClimatePower(entityId: "climate.living_ac", isOn: false, fallbackMode: "cool"),
                climateCapabilities: caps
            )
            #expect(call.domain == "climate")
            #expect(call.service == "turn_off")
            #expect(call.payload["entity_id"] as? String == "climate.living_ac")
            #expect(call.payload["hvac_mode"] == nil)
        }
    }

    @Test("Climate power-on path and non-climate entity IDs are unchanged")
    func powerOnAndNonClimateEntitiesUnchanged() {
        let legacyCaps = HAClimateCapabilities(supportedFeatures: 1, hvacModes: ["cool", "heat", "off"])

        let onHeat = HAWebSocketProvider.mapCommandToService(
            .setClimatePower(entityId: "climate.living_ac", isOn: true, fallbackMode: "heat"),
            climateCapabilities: legacyCaps
        )
        #expect(onHeat.domain == "climate")
        #expect(onHeat.service == "set_hvac_mode")
        #expect(onHeat.payload["entity_id"] as? String == "climate.living_ac")
        #expect(onHeat.payload["hvac_mode"] as? String == "heat")

        let onFromOff = HAWebSocketProvider.mapCommandToService(
            .setClimatePower(entityId: "climate.living_ac", isOn: true, fallbackMode: "off"),
            climateCapabilities: legacyCaps
        )
        #expect(onFromOff.domain == "climate")
        #expect(onFromOff.service == "set_hvac_mode")
        #expect(onFromOff.payload["hvac_mode"] as? String == "cool")

        let nonClimatePowerOff = HAWebSocketProvider.mapCommandToService(
            .setClimatePower(entityId: "water_heater.boiler", isOn: false, fallbackMode: "eco"),
            climateCapabilities: legacyCaps
        )
        #expect(nonClimatePowerOff.domain == "climate")
        #expect(nonClimatePowerOff.service == "turn_off")
        #expect(nonClimatePowerOff.payload["entity_id"] as? String == "water_heater.boiler")
        #expect(nonClimatePowerOff.payload["hvac_mode"] == nil)

        let waterHeaterSwitchOff = HAWebSocketProvider.mapCommandToService(
            .setSwitch(entityId: "water_heater.boiler", isOn: false)
        )
        #expect(waterHeaterSwitchOff.domain == "water_heater")
        #expect(waterHeaterSwitchOff.service == "turn_off")
    }

    @Test("HAWebSocketProvider.execute reads climate attributes from its snapshot and routes off calls accordingly")
    func providerExecuteReadsSnapshotClimateAttributes() async throws {
        let initialStates: [String: JSONValue] = [
            "climate.legacy_ac": .object([
                "s": .string("cool"),
                "a": .object([
                    "friendly_name": .string("Legacy AC"),
                    "supported_features": .number(1),
                    "hvac_modes": .array([.string("cool"), .string("heat"), .string("off")]),
                ]),
                "lc": .number(1_730_000_000),
            ]),
            "climate.modern_ac": .object([
                "s": .string("cool"),
                "a": .object([
                    "friendly_name": .string("Modern AC"),
                    "supported_features": .number(385),
                    "hvac_modes": .array([.string("cool"), .string("heat"), .string("off")]),
                ]),
                "lc": .number(1_730_000_000),
            ]),
            "climate.unknown_ac": .object([
                "s": .string("cool"),
                "a": .object([
                    "friendly_name": .string("Unknown AC"),
                    "hvac_modes": .array([.string("cool"), .string("off")]),
                ]),
                "lc": .number(1_730_000_000),
            ]),
            "climate.no_off_ac": .object([
                "s": .string("cool"),
                "a": .object([
                    "friendly_name": .string("No Off AC"),
                    "supported_features": .number(1),
                    "hvac_modes": .array([.string("cool"), .string("heat")]),
                ]),
                "lc": .number(1_730_000_000),
            ]),
            "water_heater.boiler": .object([
                "s": .string("eco"),
                "a": .object([
                    "friendly_name": .string("Boiler"),
                    "supported_features": .number(1),
                    "hvac_modes": .array([.string("off")]),
                ]),
                "lc": .number(1_730_000_000),
            ]),
        ]
        let socket = ClimateServiceTestSocket(compressedAdditions: initialStates)
        let capturedRest = CapturedRestRequest()
        let provider = HAWebSocketProvider(
            baseURLString: "http://192.168.1.20:8123",
            token: "ha-tok",
            rediscover: { _ in [] },
            allowsToken: { _ in true }
        )
        await provider.setTestSeams(
            connectOverride: nil,
            reconnectSleep: { _ in },
            webSocketFactory: { _ in socket },
            transportSleep: { _ in try await Task.sleep(for: .seconds(3600)) },
            restRequestOverride: { request in
                capturedRest.record(request)
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (Data("[]".utf8), response)
            }
        )
        var events = provider.events().makeAsyncIterator()
        var gotSnapshot = false
        while let event = await events.next() {
            if case .snapshotUpdated = event {
                gotSnapshot = true
                break
            }
        }
        #expect(gotSnapshot)

        try await provider.execute(.setClimatePower(entityId: "climate.legacy_ac", isOn: false, fallbackMode: "cool"))
        try await provider.execute(.setClimatePower(entityId: "climate.modern_ac", isOn: false, fallbackMode: "cool"))
        try await provider.execute(.setClimatePower(entityId: "climate.unknown_ac", isOn: false, fallbackMode: "cool"))
        try await provider.execute(.setClimatePower(entityId: "climate.no_off_ac", isOn: false, fallbackMode: "cool"))
        try await provider.execute(.setClimatePower(entityId: "climate.missing_ac", isOn: false, fallbackMode: "cool"))
        try await provider.execute(.setClimatePower(entityId: "climate.legacy_ac", isOn: true, fallbackMode: "heat"))
        try await provider.execute(.setSwitch(entityId: "water_heater.boiler", isOn: false))

        let calls = await socket.serviceCalls
        #expect(calls.count == 7)

        let legacyOff = calls[0]
        #expect(legacyOff["domain"]?.stringValue == "climate")
        #expect(legacyOff["service"]?.stringValue == "set_hvac_mode")
        #expect(legacyOff["service_data"]?["entity_id"]?.stringValue == "climate.legacy_ac")
        #expect(legacyOff["service_data"]?["hvac_mode"]?.stringValue == "off")

        let modernOff = calls[1]
        #expect(modernOff["domain"]?.stringValue == "climate")
        #expect(modernOff["service"]?.stringValue == "turn_off")
        #expect(modernOff["service_data"]?["entity_id"]?.stringValue == "climate.modern_ac")
        #expect(modernOff["service_data"]?["hvac_mode"] == nil)

        let unknownOff = calls[2]
        #expect(unknownOff["domain"]?.stringValue == "climate")
        #expect(unknownOff["service"]?.stringValue == "turn_off")
        #expect(unknownOff["service_data"]?["entity_id"]?.stringValue == "climate.unknown_ac")
        #expect(unknownOff["service_data"]?["hvac_mode"] == nil)

        let noOff = calls[3]
        #expect(noOff["domain"]?.stringValue == "climate")
        #expect(noOff["service"]?.stringValue == "turn_off")
        #expect(noOff["service_data"]?["entity_id"]?.stringValue == "climate.no_off_ac")
        #expect(noOff["service_data"]?["hvac_mode"] == nil)

        let missingOff = calls[4]
        #expect(missingOff["domain"]?.stringValue == "climate")
        #expect(missingOff["service"]?.stringValue == "turn_off")
        #expect(missingOff["service_data"]?["entity_id"]?.stringValue == "climate.missing_ac")
        #expect(missingOff["service_data"]?["hvac_mode"] == nil)

        let legacyOn = calls[5]
        #expect(legacyOn["domain"]?.stringValue == "climate")
        #expect(legacyOn["service"]?.stringValue == "set_hvac_mode")
        #expect(legacyOn["service_data"]?["entity_id"]?.stringValue == "climate.legacy_ac")
        #expect(legacyOn["service_data"]?["hvac_mode"]?.stringValue == "heat")

        let boilerOff = calls[6]
        #expect(boilerOff["domain"]?.stringValue == "water_heater")
        #expect(boilerOff["service"]?.stringValue == "turn_off")
        #expect(boilerOff["service_data"]?["entity_id"]?.stringValue == "water_heater.boiler")

        // Cached snapshot attributes also govern the REST fallback when WebSocket transport is suspended.
        var suspended = PollingContext(panelVisible: false, systemActive: false)
        suspended.haTransportSuspended = true
        await provider.setPollingContext(suspended)
        try await provider.execute(.setClimatePower(entityId: "climate.legacy_ac", isOn: false, fallbackMode: "cool"))
        let restRequest = try #require(capturedRest.lastRequest)
        #expect(restRequest.url?.path == "/api/services/climate/set_hvac_mode")
        let restBodyData = try #require(restRequest.httpBody)
        let restBody = try JSONDecoder().decode([String: JSONValue].self, from: restBodyData)
        #expect(restBody == ["entity_id": .string("climate.legacy_ac"), "hvac_mode": .string("off")])

        await provider.shutdown()
    }
}

private final class CapturedRestRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var request: URLRequest?
    var lastRequest: URLRequest? { lock.withLock { request } }
    func record(_ request: URLRequest) { lock.withLock { self.request = request } }
}

private actor ClimateServiceTestSocket: HAWebSocketConnection {
    private let compressedAdditions: [String: JSONValue]
    private var frames: [Data] = [
        Data(#"{"type":"auth_required"}"#.utf8),
        Data(#"{"type":"auth_ok"}"#.utf8),
    ]
    private var waiter: CheckedContinuation<Data, Error>?
    private var isCancelled = false
    private(set) var serviceCalls: [[String: JSONValue]] = []

    init(compressedAdditions: [String: JSONValue]) {
        self.compressedAdditions = compressedAdditions
    }

    nonisolated func resume() {}

    nonisolated func cancel() {
        Task { await self.finishCancel() }
    }

    func send(_ text: String) async throws {
        guard !isCancelled else { throw CancellationError() }
        let message = try JSONDecoder().decode([String: JSONValue].self, from: Data(text.utf8))
        guard let id = message["id"], let type = message["type"]?.stringValue else { return }
        switch type {
        case "config/area_registry/list", "config/device_registry/list", "config/entity_registry/list":
            try enqueue(["id": id, "type": .string("result"), "success": .bool(true), "result": .array([])])
        case "subscribe_entities":
            try enqueue(["id": id, "type": .string("result"), "success": .bool(true), "result": .null])
            try enqueue([
                "id": id,
                "type": .string("event"),
                "event": .object(["a": .object(compressedAdditions)]),
            ])
        case "call_service":
            serviceCalls.append(message)
            try enqueue(["id": id, "type": .string("result"), "success": .bool(true), "result": .object([:])])
        default:
            break
        }
    }

    func receive() async throws -> Data {
        guard !isCancelled else { throw CancellationError() }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { continuation in
            if isCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                waiter = continuation
            }
        }
    }

    private func enqueue(_ message: [String: JSONValue]) throws {
        let data = try JSONEncoder().encode(message)
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: data)
        } else {
            frames.append(data)
        }
    }

    private func finishCancel() {
        isCancelled = true
        waiter?.resume(throwing: CancellationError())
        waiter = nil
    }
}
