import CoreGraphics
import Foundation
import Testing
@testable import DispCtlCore

@Suite struct PlacementTests {
    let layout = [monitor(), builtin()]

    /// Pairs for the test monitor (9004) coming back. The test IDs name no real
    /// display, for which CoreGraphics reports an error that reads as
    /// mirrored, so mirroring is answered here.
    func pairs(
        _ saved: DisabledRecord, active: [Display], modeRestored: Bool = false, mirrored: Set<CGDirectDisplayID> = []
    ) -> Result<[(display: Display, placement: SavedPlacement)], ToolError> {
        placementsToRestore(saved, active: active, target: 9004, modeRestored: modeRestored,
                            isMirrored: { mirrored.contains($0) })
    }

    @Test func pairsEachSavedPlacementWithOneActiveDisplay() throws {
        let found = try pairs(record(for: monitor(), layout: layout), active: [builtin(), monitor()]).get()
        #expect(found.map(\.display.id).sorted() == [9001, 9004])
    }

    @Test func refusesWhenAnotherDisplayIsActive() {
        let extra = display(9008, uuid: "00000000-0000-0000-0000-000000000004")
        let result = pairs(record(for: monitor(), layout: layout), active: [builtin(), monitor(), extra])
        #expect(throws: ToolError.self) { try result.get() }
    }

    @Test func refusesTwoPlacementsForOneDisplay() {
        var saved = record(for: monitor(), layout: layout)
        saved.layout[1].uuid = monitorUUID
        #expect(throws: ToolError.self) { try pairs(saved, active: [builtin(), monitor()]).get() }
    }

    @Test func aSizeChangeOnlyPassesWhenTheSavedModeIsComingBack() throws {
        let saved = record(for: monitor(), layout: layout)
        let smaller = display(9004, uuid: monitorUUID, vendor: 4321, model: 8765,
                              bounds: CGRect(x: 0, y: 0, width: 2560, height: 1080))
        #expect(throws: ToolError.self) { try pairs(saved, active: [builtin(), smaller]).get() }
        _ = try pairs(saved, active: [builtin(), smaller], modeRestored: true).get()
    }

    @Test func refusesWhileMirroring() {
        let result = pairs(record(for: monitor(), layout: layout), active: [builtin(), monitor()], mirrored: [9001])
        #expect(throws: ToolError.self) { try result.get() }
    }

    @Test func refusesOutOfRangeCoordinates() {
        var saved = record(for: monitor(), layout: layout)
        saved.layout[0].x = .infinity
        #expect(throws: ToolError.self) { try pairs(saved, active: [builtin(), monitor()]).get() }
    }
}

@Suite struct StateFileTests {
    /// A record as dispctl 0.2.0 wrote it, before the origin field existed.
    let written020 = """
        {"disabled":[{"disabledAt":"2026-11-15T08:47:04Z","displayID":4,"layout":[],"model":8765,\
        "name":"WIDE34MON","restorePending":false,"serial":0,"uuid":"\(monitorUUID)","vendor":4321}]}
        """

    @Test func readsStateWrittenBeforeOriginExisted() throws {
        let state = try Store.decoder().decode(StateFile.self, from: Data(written020.utf8))
        #expect(state.disabled.count == 1)
        #expect(state.disabled[0].origin == nil)
        #expect(state.disabled[0].query == .uuid(monitorUUID))
    }

    @Test func keepsTheOriginAcrossARoundTrip() throws {
        let state = StateFile(disabled: [record(for: monitor(), origin: .app)])
        let decoded = try Store.decoder().decode(StateFile.self, from: Store.encoder().encode(state))
        #expect(decoded.disabled == state.disabled)
    }

    @Test func aRecordWithoutUUIDIsAddressedByID() {
        let saved = record(for: display(9009, vendor: 3, model: 4, name: "No UUID"))
        #expect(saved.query == .id(9009))
        #expect(saved.undoCommand == "dispctl on id:9009")
    }
}

@Suite struct ExternalDisplayListTests {
    @Test func listsExternalsOnlyAndKeepsTheIDWhileOff() {
        let on = externalDisplays(snapshot: snapshot(builtin(), monitor(), placeholder(9002)), state: StateFile())
        #expect(on.map(\.name) == ["WIDE34MON"])
        #expect(on[0].isOn && on[0].isMain && on[0].canTurnOff)
        #expect(on[0].query == .uuid(monitorUUID))

        let saved = record(for: monitor(), origin: .app)
        let off = externalDisplays(snapshot: snapshot(builtin(main: true), monitor(on: false), placeholder(9002)),
                                   state: StateFile(disabled: [saved]))
        #expect(off.map(\.id) == on.map(\.id))
        #expect(!off[0].isOn && !off[0].canTurnOff)
        #expect(off[0].record?.origin == .app)
        #expect(off[0].query == .uuid(monitorUUID))
        #expect(off[0].size == .zero)
    }

    @Test func theOnlyActiveDisplayCannotBeTurnedOff() {
        let list = externalDisplays(snapshot: snapshot(builtin(active: false), monitor()), state: StateFile())
        #expect(list.count == 1)
        #expect(!list[0].canTurnOff)
    }

    @Test func anExternalTurnedOffElsewhereIsListedByHardware() {
        let list = externalDisplays(snapshot: snapshot(builtin(main: true), monitor(on: false)), state: StateFile())
        #expect(list.count == 1)
        #expect(list[0].record == nil)
        #expect(list[0].query == .hardware(vendor: 4321, model: 8765, serial: 0))
    }

    @Test func leavesOutRecordsForDisconnectedDisplays() {
        let saved = record(for: monitor())
        let list = externalDisplays(snapshot: snapshot(builtin(main: true)), state: StateFile(disabled: [saved]))
        #expect(list.isEmpty)
    }
}
