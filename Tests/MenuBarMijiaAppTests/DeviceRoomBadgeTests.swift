import Testing
@testable import MijiaCore
@testable import MenuBarMijiaApp

@Suite("DeviceRoomBadge Deduplication")
struct DeviceRoomBadgeTests {
    @Test("DeviceRoomBadge suppresses empty or already-mentioned room names while keeping distinct rooms")
    func roomBadgeDeduplication() {
        L10n.$overrideLanguage.withValue(.zhHans) {
            #expect(DeviceRoomBadge.label(roomName: "", title: "智能插座", showRoomBadge: true) == nil)
            #expect(DeviceRoomBadge.label(roomName: "   ", title: "智能插座", showRoomBadge: true) == nil)
            #expect(DeviceRoomBadge.label(roomName: "客厅", title: "扫地机器人", showRoomBadge: false) == nil)

            // Distinct room names stay visible.
            #expect(DeviceRoomBadge.label(roomName: "客厅", title: "扫地机器人", showRoomBadge: true) == "客厅")
            #expect(DeviceRoomBadge.label(roomName: "厨房", title: "对开门冰箱", showRoomBadge: true) == "厨房")
            #expect(DeviceRoomBadge.label(roomName: "书房", title: "踢脚线电暖器", showRoomBadge: true) == "书房")
            #expect(DeviceRoomBadge.label(roomName: "书房", title: "政治面貌帅的 REDMI G Pro 27U", showRoomBadge: true) == "书房")

            // Titles that already include the room drop the duplicate badge.
            #expect(DeviceRoomBadge.label(roomName: "客厅", title: "客厅温湿度计", showRoomBadge: true) == nil)
            #expect(DeviceRoomBadge.label(roomName: "客厅", title: "客厅电视", showRoomBadge: true) == nil)
            #expect(DeviceRoomBadge.label(roomName: "书房", title: "书房吸顶灯", showRoomBadge: true) == nil)
            #expect(DeviceRoomBadge.label(roomName: "客厅", title: "新风机 客厅", showRoomBadge: true) == nil)

            // Short ASCII room names respect word boundaries so "Den" or "2" never false-match substrings.
            #expect(DeviceRoomBadge.label(roomName: "Den", title: "Garden Lamp", showRoomBadge: true) == "Den")
            #expect(DeviceRoomBadge.label(roomName: "Den", title: "Den Lamp", showRoomBadge: true) == nil)
            #expect(DeviceRoomBadge.label(roomName: "2", title: "REDMI G Pro 27U", showRoomBadge: true) == "2")
        }

        L10n.$overrideLanguage.withValue(.en) {
            #expect(DeviceRoomBadge.label(roomName: "客厅", title: "Living Room AC", showRoomBadge: true) == nil)
            #expect(DeviceRoomBadge.label(roomName: "客厅", title: "Robot Vacuum", showRoomBadge: true) == "Living Room")
        }
    }
}
