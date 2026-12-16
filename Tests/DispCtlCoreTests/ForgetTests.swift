import CoreGraphics
import Foundation
import Testing
@testable import DispCtlCore

@Suite struct ForgetTargetTests {
    func find(_ query: TargetQuery, in state: StateFile, config: ConfigFile = ConfigFile(),
              shown: Snapshot = snapshot(builtin(main: true), placeholder(9004))) throws -> DisabledRecord {
        try recordToForget(query, state: state, config: config, snapshot: shown)
    }

    /// The saved ID is not in the snapshot, so no row shows the record.
    @Test func anIDFindsTheRecordSavedUnderIt() throws {
        let saved = record(for: monitor(), origin: .app)
        #expect(try find(.id(9004), in: StateFile(disabled: [saved]), shown: snapshot(builtin(main: true))) == saved)
    }

    /// Seen on 2026-12-16: the test monitor was saved as ID 4 and came back as ID 5,
    /// where `list` shows its record.
    @Test func anIDFindsTheRecordListShowsOnThatDisplay() throws {
        let saved = record(for: monitor(9004), origin: .app)
        let shown = snapshot(builtin(), monitor(9005), placeholder(9004))
        #expect(try find(.id(9005), in: StateFile(disabled: [saved]), shown: shown) == saved)
    }

    @Test func uuidNameHardwareAndDefaultFindTheRecord() throws {
        let monitorRecord = record(for: monitor())
        let otherUUID = "0D3F9A52-5C1E-4B7A-9F64-2E8C1B7D4A10"
        let other = record(for: display(9007, uuid: otherUUID, vendor: 3, model: 4, name: "Other"))
        let state = StateFile(disabled: [other, monitorRecord])
        #expect(try find(.uuid(monitorUUID.lowercased()), in: state) == monitorRecord)
        #expect(try find(.uuid(otherUUID), in: state) == other)
        #expect(try find(.name("wide34"), in: state) == monitorRecord)
        #expect(try find(.name("other"), in: state) == other)
        #expect(try find(.hardware(vendor: 4321, model: 8765, serial: 0), in: state) == monitorRecord)
        #expect(try find(.hardware(vendor: 3, model: 4, serial: 0), in: state) == other)
        let config = ConfigFile(defaultTarget: DefaultTarget(identity: monitor().identity, name: "WIDE34MON"))
        #expect(try find(.configured, in: state, config: config) == monitorRecord)
    }

    @Test func withoutADefaultOnlyASingleRecordIsFound() throws {
        let saved = record(for: monitor())
        #expect(try find(.configured, in: StateFile(disabled: [saved])) == saved)
        let two = StateFile(disabled: [saved, record(for: display(9007, vendor: 3, model: 4))])
        #expect { try find(.configured, in: two) } throws: { ($0 as? ToolError)?.code == ExitCode.usage }
        #expect { try find(.configured, in: StateFile()) } throws: { ($0 as? ToolError)?.code == ExitCode.usage }
    }

    @Test func aTargetWithNoRecordIsNotFound() {
        let unrelated = StateFile(disabled: [record(for: display(9007, vendor: 3, model: 4, name: "Other"))])
        for state in [StateFile(), unrelated] {
            #expect {
                try find(.id(9004), in: state)
            } throws: { ($0 as? ToolError)?.code == ExitCode.notFound }
        }
    }

    @Test func aTargetMatchingTwoRecordsIsRefused() {
        let first = record(for: display(9004, vendor: 4321, model: 8765, name: "WIDE34MON"))
        let second = record(for: display(9006, vendor: 4321, model: 8765, name: "WIDE34MON"))
        #expect {
            try find(.name("WIDE34"), in: StateFile(disabled: [first, second]))
        } throws: { ($0 as? ToolError)?.code == ExitCode.usage }
    }

    /// The test monitor was saved as 9004 and now shows as 9005, while another
    /// monitor's record was saved as 9005.
    @Test func anIDThatIsOneRecordsSavedIDAndAnothersRowIsRefused() {
        let moved = record(for: monitor(9004))
        let gone = record(for: display(9005, vendor: 3, model: 4, name: "Other"))
        let shown = snapshot(builtin(), monitor(9005), placeholder(9004))
        #expect {
            try find(.id(9005), in: StateFile(disabled: [moved, gone]), shown: shown)
        } throws: { ($0 as? ToolError)?.code == ExitCode.usage }
    }

    @Test func aDisplayQueryFindsOnlyTheRecordForItsMonitor() throws {
        let saved = record(for: monitor())
        let state = StateFile(disabled: [saved])
        #expect(try find(.display(9004, expected: monitor().identity), in: state) == saved)
        let other = Identity(uuid: nil, vendor: 3, model: 4, serial: 0)
        #expect {
            try find(.display(9004, expected: other), in: state)
        } throws: { ($0 as? ToolError)?.code == ExitCode.notFound }
    }
}

@Suite struct ForgettableTests {
    func isForgettable(_ saved: DisabledRecord, among displays: Display...) -> Bool {
        (try? checkForgettable(saved, in: Snapshot(displays: displays, skyLightListAvailable: true))) != nil
    }

    func isRefused(_ saved: DisabledRecord, in shown: Snapshot) -> Bool {
        do {
            try checkForgettable(saved, in: shown)
            return false
        } catch {
            return (error as? ToolError)?.code == ExitCode.refused
        }
    }

    @Test func aRecordAtAnEmptyOutputCanBeForgotten() {
        #expect(isForgettable(record(for: monitor()), among: builtin(main: true), placeholder(9004)))
    }

    @Test func aRecordWhoseDisplayIDIsGoneCanBeForgotten() {
        #expect(isForgettable(record(for: monitor()), among: builtin(main: true)))
    }

    @Test func aRecordForADisplayThatIsOnCanBeForgotten() {
        #expect(isForgettable(record(for: monitor(9004)), among: builtin(), monitor(9005), placeholder(9004)))
    }

    @Test func aRecordForAConnectedDisplayThatIsOffIsKept() {
        #expect(isRefused(record(for: monitor()), in: snapshot(builtin(main: true), monitor(on: false))))
    }

    /// The record's own ID is empty, but an identical monitor that reports
    /// no UUID is connected and off under another ID; it may be the same one.
    @Test func aRecordMatchingAnIdenticalMonitorThatIsOffIsKept() {
        let twin = display(9006, vendor: 4321, model: 8765, active: false, name: "WIDE34MON")
        #expect(isRefused(record(for: monitor()), in: snapshot(builtin(main: true), placeholder(9004), twin)))
    }

    /// The UUID shows the record's monitor is the one that is on, so the
    /// identical monitor that is off is another one.
    @Test func aRecordForAMonitorThatIsOnIsNotKeptByAnIdenticalOneThatIsOff() {
        let twin = display(9006, vendor: 4321, model: 8765, active: false, name: "WIDE34MON")
        #expect(isForgettable(record(for: monitor(9004)), among: builtin(), monitor(9005), placeholder(9004), twin))
    }

    @Test func anEntryAtTheSavedIDThatCannotBeToldApartIsKept() {
        let unidentified = Display(id: 9004, uuid: nil, vendor: 0, model: 0, serial: 0, isBuiltin: false,
                                   isOnline: true, isActive: false, isMain: false, isListedBySkyLight: true,
                                   bounds: .zero, name: nil)
        #expect(isRefused(record(for: monitor()), in: snapshot(builtin(main: true), unidentified)))
    }

    @Test func anotherMonitorAtTheSavedIDDoesNotKeepIt() {
        let other = display(9004, vendor: 3, model: 4, active: false, name: "Other")
        #expect(isForgettable(record(for: monitor()), among: builtin(main: true), other))
        let otherByUUID = display(9004, uuid: "0D3F9A52-5C1E-4B7A-9F64-2E8C1B7D4A10", active: false)
        #expect(isForgettable(record(for: monitor()), among: builtin(main: true), otherByUUID))
    }

    @Test func aRecordWithoutIdentityIsJudgedByItsDisplayID() {
        let anonymous = record(for: display(9010))
        #expect(isForgettable(anonymous, among: builtin(main: true), placeholder(9010)))
        #expect(isForgettable(anonymous, among: builtin(main: true), monitor(on: false)))
        #expect(isRefused(anonymous, in: snapshot(builtin(main: true), monitor(9010, on: false))))
    }

    /// Without SkyLight's list a display that is off may be missing.
    @Test func withoutSkyLightsListOnlyARecordForAMonitorThatIsOnCanBeForgotten() {
        let blind = Snapshot(displays: [builtin(main: true), placeholder(9004)], skyLightListAvailable: false)
        #expect(isRefused(record(for: monitor()), in: blind))
        let on = Snapshot(displays: [builtin(), monitor(9005)], skyLightListAvailable: false)
        #expect((try? checkForgettable(record(for: monitor(9004)), in: on)) != nil)
    }
}

/// These read and write a state file in a folder of their own.
@Suite struct ForgetStateTests {
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var all: [String] { lock.withLock { stored } }
        func add(_ line: String) { lock.withLock { stored.append(line) } }
    }

    /// Saves `records` as the state, runs `body`, and returns the records left.
    func remaining(after records: [DisabledRecord], _ body: () throws -> Void) throws -> [DisabledRecord] {
        let folder = FileManager.default.temporaryDirectory.appending(path: "dispctl-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        return try Store.$testDirectory.withValue(folder) {
            try Store.saveState(StateFile(disabled: records))
            try body()
            return try Store.loadState().disabled
        }
    }

    /// Two records under one ID that `removeRecord` takes as one display, as
    /// in a state file edited by hand.
    let left = record(for: display(9004, vendor: 4321, model: 8765, name: "Left"))
    let right = record(for: display(9004, vendor: 4321, model: 8765, name: "Right"))
    let shown = snapshot(builtin(main: true))

    @Test func aDryRunLeavesTheStateAlone() throws {
        let lines = Lines()
        let kept = try remaining(after: [left, right]) {
            try dropRecord(left, snapshot: shown, dryRun: true, report: Reporter(info: lines.add, warning: lines.add))
        }
        #expect(kept == [left, right])
        #expect(lines.all.first?.hasPrefix("Dry run: would forget") == true)
    }

    @Test func forgettingRemovesThatRecordAndNoOther() throws {
        let kept = try remaining(after: [left, right]) {
            try dropRecord(left, snapshot: shown, dryRun: false, report: Reporter(info: { _ in }, warning: { _ in }))
        }
        #expect(kept == [right])
    }

    @Test func theAppLeavesARecordThatChangedAndSaysSo() throws {
        var shownInMenu = left
        shownInMenu.disabledAt = left.disabledAt.addingTimeInterval(-60)
        let kept = try remaining(after: [left]) {
            #expect {
                try forgetRecord(shownInMenu, report: Reporter(info: { _ in }, warning: { _ in }))
            } throws: { ($0 as? ToolError)?.code == ExitCode.refused }
        }
        #expect(kept == [left])
    }
}
