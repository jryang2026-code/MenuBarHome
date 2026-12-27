import Testing
@testable import MijiaCore

struct HomeAdapterTests {
    @Test func haAdapterClassifiesFailureAndLegacyExecutionPreservesTheError() async {
        let adapter = HAHomeAdapter(provider: HAWebSocketProvider(
            baseURLString: "http://192.0.2.10:8123", token: "test-token",
            allowsToken: { _ in false }
        ))
        let command = DeviceCommand.setSwitch(entityId: "switch.test", isOn: true)
        #expect(await adapter.execute(command: command) == .failed(.unreachable))
        #expect(await adapter.execute(command: .setMiotProperty(entityId: "miot:test:2", piid: 1, value: .bool(true))) == .failed(.unsupported))
        await #expect(throws: HomeProviderError.self) {
            try await (adapter as any HomeProvider).execute(command)
        }
        await adapter.shutdown()
    }
}
