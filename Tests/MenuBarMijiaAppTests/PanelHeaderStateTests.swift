import Foundation
import Testing
import MijiaCore
@testable import MenuBarMijiaApp

/// The header subtitle is a pure value over store state, so it is tested without rendering the panel.
struct PanelHeaderStateTests {
    private let study = EnvironmentReading(id: "env", label: "书房温湿度计", roomName: "书房", temperature: 25.4, humidity: 56)

    private func candidates(_ line: PanelStatusLine) throws -> [String] {
        guard case .sensor(let candidates) = try #require(line.trailing) else {
            Issue.record("expected a sensor reading")
            return []
        }
        return candidates
    }

    @Test("The subtitle carries the primary sensor reading, shedding detail for narrow headers")
    func subtitleFoldsInTheReading() throws {
        let line = PanelStatusLine.make(activeDeviceCount: 4, reading: study, valuesAreStale: false)
        #expect(line.summary.contains("4"))
        let temperature = L10n.temperatureValue(25.4, fractionDigits: 1) + "°"
        let all = try candidates(line)
        #expect(all.count == 3)
        #expect(all[0].contains(L10n.displayRoomName("书房")))
        #expect(!all[0].contains("温湿度计"))
        #expect(all[0].contains(temperature) && all[0].contains("56%"))
        #expect(all[1].contains(L10n.displayRoomName("书房")) && all[1].contains(temperature) && !all[1].contains("56%"))
        #expect(all[2] == temperature)
        #expect(line.candidateCount == 3)
    }

    @Test("Humidity alone still counts as a reading, a label alone does not")
    func readingNeedsAValue() throws {
        let humidityOnly = EnvironmentReading(id: "h", label: "卧室", roomName: "卧室", temperature: nil, humidity: 61)
        let withHumidity = PanelStatusLine.make(activeDeviceCount: 0, reading: humidityOnly, valuesAreStale: false)
        let all = try candidates(withHumidity)
        #expect(all.allSatisfy { $0.contains("61%") })
        #expect(all.last == "61%")

        let empty = EnvironmentReading(id: "e", label: "卧室", roomName: "卧室", temperature: nil, humidity: nil)
        #expect(PanelStatusLine.make(activeDeviceCount: 0, reading: empty, valuesAreStale: false).trailing == nil)
        #expect(PanelStatusLine.make(activeDeviceCount: 0, reading: nil, valuesAreStale: false).trailing == nil)
    }

    @Test("Stale values replace the reading instead of showing an old number")
    func staleHidesTheReading() {
        let line = PanelStatusLine.make(activeDeviceCount: 2, reading: study, valuesAreStale: true)
        #expect(line.trailing == .stale)
    }

    @Test("Zero active devices reads as standby")
    func standbyWording() {
        let idle = PanelStatusLine.make(activeDeviceCount: 0, reading: nil, valuesAreStale: false)
        let busy = PanelStatusLine.make(activeDeviceCount: 3, reading: nil, valuesAreStale: false)
        #expect(idle.summary != busy.summary)
        #expect(!idle.summary.contains("0"))
    }

    @Test("Active filter summary accessibility and empty-state strings localize across zh-Hans, zh-Hant, and en")
    func activeFilterStringsLocalize() {
        let zhHans = L10n.$overrideLanguage.withValue(.zhHans) {
            [
                L10n.format("筛选开启中的设备（%@）", "Filter active devices (%@)", "3 台开启"),
                L10n.tr("点击只看当前开启中的设备", "Click to show only active devices"),
                L10n.tr("再次点击恢复显示全部设备", "Click again to show all devices"),
                L10n.tr("当前没有开启中的设备", "No active devices"),
                L10n.tr("再点一下顶部状态或切换「全部」查看所有设备", "Click the top status again or switch to All to see all devices"),
                L10n.tr("显示全部设备", "Show All Devices"),
            ]
        }
        #expect(zhHans == [
            "筛选开启中的设备（3 台开启）",
            "点击只看当前开启中的设备",
            "再次点击恢复显示全部设备",
            "当前没有开启中的设备",
            "再点一下顶部状态或切换「全部」查看所有设备",
            "显示全部设备",
        ])

        let zhHant = L10n.$overrideLanguage.withValue(.zhHant) {
            [
                L10n.format("筛选开启中的设备（%@）", "Filter active devices (%@)", "3 台開啟"),
                L10n.tr("点击只看当前开启中的设备", "Click to show only active devices"),
                L10n.tr("再次点击恢复显示全部设备", "Click again to show all devices"),
                L10n.tr("当前没有开启中的设备", "No active devices"),
                L10n.tr("再点一下顶部状态或切换「全部」查看所有设备", "Click the top status again or switch to All to see all devices"),
                L10n.tr("显示全部设备", "Show All Devices"),
            ]
        }
        #expect(zhHant == [
            "篩選開啟中的裝置（3 台開啟）",
            "點擊只看目前開啟中的裝置",
            "再次點擊恢復顯示全部裝置",
            "目前沒有開啟中的裝置",
            "再點一下頂部狀態或切換「全部」查看所有裝置",
            "顯示全部裝置",
        ])

        let en = L10n.$overrideLanguage.withValue(.en) {
            [
                L10n.format("筛选开启中的设备（%@）", "Filter active devices (%@)", "3 on"),
                L10n.tr("点击只看当前开启中的设备", "Click to show only active devices"),
                L10n.tr("再次点击恢复显示全部设备", "Click again to show all devices"),
                L10n.tr("当前没有开启中的设备", "No active devices"),
                L10n.tr("再点一下顶部状态或切换「全部」查看所有设备", "Click the top status again or switch to All to see all devices"),
                L10n.tr("显示全部设备", "Show All Devices"),
            ]
        }
        #expect(en == [
            "Filter active devices (3 on)",
            "Click to show only active devices",
            "Click again to show all devices",
            "No active devices",
            "Click the top status again or switch to All to see all devices",
            "Show All Devices",
        ])
    }

    @Test("Active cut suppresses kind-chip row and skips long-tail overview truncation")
    func activeCutLayoutPolicies() {
        #expect(ClassicKindChipRowPolicy.isShown(listCut: .active, revealed: true) == false)
        #expect(ClassicKindChipRowPolicy.isShown(listCut: .active, revealed: false) == false)
        let devices = (1...10).map { i in
            SmartDevice(
                id: "light_\(i)", name: "灯 \(i)", roomId: "living", roomName: "客厅",
                model: "yeelink.light", isOnline: true,
                kind: .light(LightSpec(entityId: "light.\(i)", isOn: true))
            )
        }
        let slice = PanelDeviceOrganizer.overviewSlice(
            orderedOnline: devices,
            listCut: .active,
            isExpanded: false,
            keepingVisibleIds: []
        )
        #expect(slice.visible.count == 10)
        #expect(slice.hiddenCount == 0)
        #expect(slice.showsLongTailControl == false)
    }
}
