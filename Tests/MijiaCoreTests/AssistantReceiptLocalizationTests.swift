import Foundation
import Testing
@testable import MijiaCore

struct AssistantReceiptLocalizationTests {
    private let device = SmartDevice(
        id: "study", name: "书房灯", roomId: "study", roomName: "书房",
        model: "test.light", isOnline: true,
        kind: .light(LightSpec(entityId: "light.study", isOn: true))
    )

    private func reply(_ operation: IntentOperation) -> String {
        IntentReply.describe([DeviceIntent(targetId: device.id, operation: operation)], devices: [device], scenes: [])
    }

    @Test("Absolute temperatures follow the display unit and temperature differences omit the offset")
    func temperatureReceipts() {
        L10n.$overrideLanguage.withValue(.en) {
            L10n.$overrideTemperatureUnit.withValue(.celsius) {
                #expect(reply(.targetTemperature(24)) == "Set 书房灯 to 24°C")
                #expect(reply(.temperatureStep(-2)) == "Decreased 书房灯 temp by 2°C")
            }
            L10n.$overrideTemperatureUnit.withValue(.fahrenheit) {
                #expect(reply(.targetTemperature(24)) == "Set 书房灯 to 75.2°F")
                #expect(reply(.temperatureStep(-2)) == "Decreased 书房灯 temp by 3.6°F")
            }
        }
        L10n.$overrideLanguage.withValue(.zhHant) {
            L10n.$overrideTemperatureUnit.withValue(.fahrenheit) {
                #expect(reply(.targetTemperature(24)) == "已將书房灯設為 75.2°F")
                #expect(reply(.temperatureStep(2)) == "已將书房灯溫度調高 3.6°F")
            }
        }
    }

    @Test("Scene names retain literal text and operation labels translate")
    func sceneAndModeReceipts() {
        let scene = HomeScene(id: "movie", name: "观影", entityId: "scene.movie")
        L10n.$overrideLanguage.withValue(.en) {
            #expect(IntentReply.describe([DeviceIntent(targetId: scene.id, operation: .activateScene)], devices: [], scenes: [scene]) == "Activated scene \"观影\"")
        }
        L10n.$overrideLanguage.withValue(.zhHant) {
            #expect(IntentReply.describe([DeviceIntent(targetId: scene.id, operation: .activateScene)], devices: [], scenes: [scene]) == "已執行場景「观影」")
            #expect(reply(.colorTemperature(4000)) == "已將书房灯色溫調至 4000K")
            #expect(reply(.brightnessStep(-10)) == "已將书房灯亮度調低 10%")
            #expect(reply(.lightEffect("Night")) == "已將书房灯切換為月光模式")
            #expect(reply(.oscillation(true)) == "已開啟书房灯的搖頭")
            #expect(reply(.fanPercentage(50)) == "已將书房灯風速調為 50%")
            #expect(reply(.coverPosition(40)) == "已將书房灯開至 40%")
        }
    }

    @Test("Mixed Chinese clauses place 将 only before device-led clauses")
    func mixedChineseClauses() {
        let livingLight = SmartDevice(
            id: "living_light", name: "客厅灯", roomId: "living", roomName: "客厅",
            model: "test.light", isOnline: true,
            kind: .light(LightSpec(entityId: "light.living", isOn: false))
        )
        let fan = SmartDevice(
            id: "living_fan", name: "客厅风扇", roomId: "living", roomName: "客厅",
            model: "dmaker.fan.p5", isOnline: true,
            kind: .fan(FanSpec(entityId: "fan.living", isOn: true))
        )
        L10n.$overrideLanguage.withValue(.zhHans) {
            let mixed = IntentReply.describe([
                DeviceIntent(targetId: livingLight.id, operation: .power(true)),
                DeviceIntent(targetId: device.id, operation: .brightness(60)),
            ], devices: [livingLight, device], scenes: [])
            #expect(mixed == "已打开客厅灯，将书房灯亮度调至 60%")
            let oscOff = IntentReply.describe([DeviceIntent(targetId: fan.id, operation: .oscillation(false))], devices: [fan], scenes: [])
            #expect(oscOff == "已关闭客厅风扇的摇头")
        }
    }
}
