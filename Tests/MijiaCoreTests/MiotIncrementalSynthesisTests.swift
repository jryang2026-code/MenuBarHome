import Foundation
import Testing
@testable import MijiaCore

struct MiotIncrementalSynthesisTests {
    @Test("A physical read refreshes split keys, drawer rows and ambient readings exactly as a fresh build")
    func incrementalRead() {
        let panel = MiDeviceRecord(did: "panel", name: "开关", model: "lemesh.switch.sw2f12", isOnline: true)
        let records = [panel, MiotFixtures.lightRecord,
                       MiDeviceRecord(did: "ac", name: "空调", model: "xiaomi.aircondition.mt0", isOnline: true),
                       MiDeviceRecord(did: "plug", name: "插座", model: "cuco.plug.v3", isOnline: true)]
            + [2, 3].map { (siid: Int) in
                MiDeviceRecord(did: "panel.s\(siid)", name: "键\(siid)", model: panel.model,
                               isOnline: true, splitParentDid: panel.did, splitSiid: siid)
            }
        let rooms = [MiRoom(id: "a", name: "客厅", dids: ["panel", "ac"]),
                     MiRoom(id: "b", name: "客厅", dids: ["123", "plug"])]
        let key = MiotFixtures.key
        var values = MiotFixtures.lightValues
        values[key("ac", 4, 7)] = .number(20)
        let specs = MiotFixtures.specs
        func build() -> MiotSynthesizer.Synthesis {
            .init(devices: records, rooms: rooms, specs: specs, values: values)
        }
        var state = build()
        for fresh: [MiotPropKey: JSONValue] in [
            [key("panel", 2, 1): .bool(true), key("panel", 3, 1): .bool(true)],
            [key("123", 2, 2): .number(35), key("123", 2, 1): .bool(false)],
            [key("plug", 13, 1): .bool(true)], [key("plug", 13, 1): .bool(true)],
            [key("ac", 4, 7): .number(22)], [key("ac", 4, 7): .null], [key("ac", 4, 7): .number(18)]
        ] {
            let old = state.home
            let changed = MiCloudProvider.applyPropRead(&values, fresh: fresh, requestedLockKeys: [])
            let indices = state.update(changed: changed, specs: specs, values: values)
            let expected = MiotSynthesizer.synthesize(devices: records, rooms: rooms, specs: specs, values: values)
            if let indices {
                #expect(indices.sorted() == old.devices.indices.filter { old.devices[$0] != expected.devices[$0] })
            } else {
                #expect(old.environmentReadings.count != expected.environmentReadings.count)
                state = build()
            }
            #expect(state.home == expected)
        }
    }

    @Test("Only changed values and removed lock claims invalidate a physical device")
    func changedReads() {
        var values = MiotFixtures.lightValues
        let door = MiotFixtures.key("lock", 2, 1)
        values[door] = .number(1)
        let changed = MiCloudProvider.applyPropRead(&values, fresh: MiotFixtures.lightValues, requestedLockKeys: [door])
        #expect(changed == ["lock"])
        #expect(values[door] == nil)
    }
}
