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
        #expect {
            try pairs(saved, active: [builtin(), monitor()]).get()
        } throws: { ($0 as? ToolError)?.message == "two saved positions belong to the same display" }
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
    /// The state file dispctl 0.2.0 wrote during the first live test, before
    /// the origin field existed.
    let written020 = """
        {
          "disabled" : [
            {
              "disabledAt" : "2026-11-15T07:42:21Z",
              "displayID" : 4,
              "layout" : [
                {
                  "displayID" : 4,
                  "height" : 1440,
                  "name" : "WIDE34MON",
                  "uuid" : "AAAAAAAA-0000-4000-8000-000000000001",
                  "width" : 2560,
                  "x" : 0,
                  "y" : 0
                },
                {
                  "displayID" : 1,
                  "height" : 982,
                  "name" : "Built-in Retina Display",
                  "uuid" : "BBBBBBBB-0000-4000-8000-000000000002",
                  "width" : 1512,
                  "x" : 524,
                  "y" : 1440
                }
              ],
              "mode" : {
                "height" : 1440,
                "ioDisplayModeID" : 12,
                "pixelHeight" : 1440,
                "pixelWidth" : 2560,
                "refreshRate" : 60,
                "width" : 2560
              },
              "model" : 8765,
              "name" : "WIDE34MON",
              "restorePending" : false,
              "serial" : 0,
              "uuid" : "AAAAAAAA-0000-4000-8000-000000000001",
              "vendor" : 4321
            }
          ]
        }
        """

    @Test func readsStateWrittenBeforeOriginExisted() throws {
        let state = try Store.decoder().decode(StateFile.self, from: Data(written020.utf8))
        #expect(state.disabled.count == 1)
        let saved = try #require(state.disabled.first)
        #expect(saved.origin == nil)
        #expect(saved.query == .uuid(monitorUUID))
        #expect(saved.mode?.summary == "2560x1440 @ 60 Hz")
        #expect(saved.layout.map(\.displayID) == [4, 1])
        #expect(saved.layout[1].x == 524 && saved.layout[1].y == 1440)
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

    @Test func removalFindsARecordEvenWithoutAnIdentity() {
        let anonymous = record(for: display(9010))
        #expect(anonymous.isSameDisplay(as: anonymous))
        var pending = anonymous
        pending.restorePending = true
        #expect(anonymous.isSameDisplay(as: pending))
        #expect(!anonymous.isSameDisplay(as: record(for: display(9011))))
        #expect(!anonymous.isSameDisplay(as: record(for: monitor(9010))))
    }

    @Test func removalTellsMonitorsApartByIdentity() {
        let saved = record(for: monitor())
        var pending = saved
        pending.restorePending = true
        #expect(saved.isSameDisplay(as: pending))
        #expect(!saved.isSameDisplay(as: record(for: display(9004, vendor: 4, model: 5))))
        #expect(!saved.isSameDisplay(as: record(for: display(9004, uuid: "00000000-0000-0000-0000-000000000005"))))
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

    @Test func anExternalTurnedOffElsewhereIsPinnedByID() {
        let list = externalDisplays(snapshot: snapshot(builtin(main: true), monitor(on: false)), state: StateFile())
        #expect(list.count == 1)
        #expect(list[0].record == nil)
        #expect(list[0].query == .display(9004, expected: monitor(on: false).identity))
    }

    @Test func namesAnOffDisplayFromItsRecordWhenMacOSHasNoName() {
        let nameless = display(9004, vendor: 4321, model: 8765, active: false)
        let list = externalDisplays(snapshot: snapshot(builtin(main: true), nameless),
                                    state: StateFile(disabled: [record(for: monitor())]))
        #expect(list.map(\.name) == ["WIDE34MON"])
    }

    /// `Snapshot.take` adds every saved ID. An empty output there may be an
    /// unplugged monitor or one that reports nothing while off, so it stays
    /// listed, marked as not detected.
    @Test func aRecordAtAnEmptyOutputIsListedAsNotDetected() throws {
        let state = StateFile(disabled: [record(for: monitor(), origin: .app)])
        let list = externalDisplays(snapshot: snapshot(builtin(main: true), placeholder(9004)), state: state)
        #expect(list.map(\.name) == ["WIDE34MON"])
        let row = try #require(list.first)
        #expect(!row.isDetected && !row.isOn)
        #expect(row.query == .uuid(monitorUUID))
        let empty = externalDisplays(snapshot: snapshot(builtin(main: true), placeholder(9004)), state: StateFile())
        #expect(empty.isEmpty)
    }

    /// A saved ID CoreGraphics no longer knows is not in the snapshot at all.
    @Test func leavesOutRecordsWhoseDisplayIsGone() {
        let state = StateFile(disabled: [record(for: monitor(), origin: .app)])
        #expect(externalDisplays(snapshot: snapshot(builtin(main: true)), state: state).isEmpty)
    }

    /// Monitor A (9004) is off with a CLI record; its twin C, saved as 9006 by
    /// the app, is unplugged. C's record also matches A on vendor and model.
    @Test(arguments: [false, true])
    func theRecordSavedUnderADisplaysIDKeepsIt(appRecordFirst: Bool) {
        let a = display(9004, vendor: 4321, model: 8765, active: false, name: "WIDE34MON")
        let cliRecord = record(for: a, origin: .cli)
        var appRecord = record(for: display(9006, vendor: 4321, model: 8765), origin: .app)
        appRecord.uuid = "00000000-0000-0000-0000-000000000008"
        let state = StateFile(disabled: appRecordFirst ? [appRecord, cliRecord] : [cliRecord, appRecord])
        let placed = placeRecords(state, in: snapshot(builtin(main: true), a))
        #expect(placed.byDisplay[9004] == cliRecord)
        #expect(placed.unplaced == [appRecord])
    }

    /// Two identical monitors that report no UUID while off: each switch must
    /// act on its own display and carry only its own record.
    @Test func identicalMonitorsKeepTheirOwnSwitches() throws {
        let first = display(9004, vendor: 4321, model: 8765, active: false, name: "WIDE34MON")
        let second = display(9005, vendor: 4321, model: 8765, active: false, name: "WIDE34MON")
        var secondRecord = record(for: second)
        secondRecord.uuid = "00000000-0000-0000-0000-000000000006"
        let state = StateFile(disabled: [secondRecord])
        let shown = snapshot(builtin(main: true), first, second)
        let rows = externalDisplays(snapshot: shown, state: state)
        #expect(rows.map(\.displayID) == [9004, 9005])
        let targets = try rows.map { try resolve($0.query, snapshot: shown, state: state, config: ConfigFile()) }
        #expect(targets.map(\.display?.id) == [9004, 9005])
        #expect(targets[0].record == nil)
        #expect(targets[1].record == secondRecord)
    }

    /// A record without a UUID at an empty output: the row has no identity
    /// to pin, so it uses the record's own target, which reaches that output.
    @Test func aNotDetectedRowWithoutUUIDUsesItsRecordsTarget() throws {
        let saved = record(for: display(9009, vendor: 3, model: 4, name: "No UUID"), origin: .app)
        let state = StateFile(disabled: [saved])
        let shown = snapshot(builtin(main: true), placeholder(9009))
        let row = try #require(externalDisplays(snapshot: shown, state: state).first)
        #expect(row.query == .id(9009))
        let target = try resolve(row.query, snapshot: shown, state: state, config: ConfigFile(),
                                 allowUnidentifiedID: true)
        #expect(target.display?.id == 9009)
        #expect(target.record == saved)
    }

    /// Identical monitors where neither record was saved under the display's
    /// current ID: no guess, both stay unplaced.
    @Test func aTieWithNoRecordSavedUnderTheIDPlacesNeither() {
        let replugged = display(9010, vendor: 4321, model: 8765, active: false, name: "WIDE34MON")
        let cliRecord = record(for: display(9004, vendor: 4321, model: 8765), origin: .cli)
        let appRecord = record(for: display(9006, vendor: 4321, model: 8765), origin: .app)
        let state = StateFile(disabled: [cliRecord, appRecord])
        let placed = placeRecords(state, in: snapshot(builtin(main: true), replugged))
        #expect(placed.byDisplay.isEmpty)
        #expect(placed.unplaced == [cliRecord, appRecord])
    }

    @Test func aPinnedIDThatNowHoldsAnotherMonitorIsRefused() {
        let query = TargetQuery.display(9004, expected: monitor(on: false).identity)
        let other = display(9004, uuid: "00000000-0000-0000-0000-000000000007", vendor: 4, model: 5)
        #expect {
            try resolve(query, snapshot: snapshot(builtin(main: true), other), state: StateFile(), config: ConfigFile())
        } throws: { ($0 as? ToolError)?.code == ExitCode.refused }
    }
}

@Suite struct TurnOffTests {
    final class Lines: @unchecked Sendable {
        var all: [String] = []
    }

    @Test(arguments: [(Origin.app, "Display Toggler"), (Origin.cli, "dispctl")])
    func anAlreadyOffDisplaySaysWhoTurnedItOff(origin: Origin, by: String) throws {
        let saved = record(for: monitor(), origin: origin)
        let lines = Lines()
        let report = Reporter(info: { lines.all.append($0) }, warning: { _ in })
        let result = try turnOff(Target(display: monitor(on: false), record: saved),
                                 snapshot: snapshot(builtin(main: true), monitor(on: false)),
                                 dryRun: true, origin: .cli, report: report)
        #expect(result == nil)
        #expect(lines.all == ["WIDE34MON is already off (disabled by \(by))."])
    }
}
