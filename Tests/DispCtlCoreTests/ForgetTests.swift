import CoreGraphics
import Foundation
import Testing
@testable import DispCtlCore

@Suite struct ForgetTargetTests {
    func find(_ query: TargetQuery, in state: StateFile, config: ConfigFile = ConfigFile(),
              shown: Snapshot = snapshot(builtin(main: true), placeholder(9004))) throws -> DisabledRecord {
        try recordToForget(query, state: state, config: config, snapshot: shown)
    }

    @Test func anIDFindsTheRecordSavedUnderIt() throws {
        let saved = record(for: monitor(), origin: .app)
        #expect(try find(.id(9004), in: StateFile(disabled: [saved])) == saved)
    }

    /// Seen on 2026-12-16: the test monitor was saved as ID 4 and came back as ID 5,
    /// where `list` shows its record.
    @Test func anIDFindsTheRecordListShowsOnThatDisplay() throws {
        let saved = record(for: monitor(9004), origin: .app)
        let shown = snapshot(builtin(), monitor(9005), placeholder(9004))
        #expect(try find(.id(9005), in: StateFile(disabled: [saved]), shown: shown) == saved)
    }

    @Test func uuidNameHardwareAndDefaultFindTheRecord() throws {
        let saved = record(for: monitor())
        let state = StateFile(disabled: [saved, record(for: display(9007, vendor: 3, model: 4, name: "Other"))])
        #expect(try find(.uuid(monitorUUID.lowercased()), in: state) == saved)
        #expect(try find(.name("wide34"), in: state) == saved)
        #expect(try find(.hardware(vendor: 4321, model: 8765, serial: 0), in: state) == saved)
        let config = ConfigFile(defaultTarget: DefaultTarget(identity: monitor().identity, name: "WIDE34MON"))
        #expect(try find(.configured, in: state, config: config) == saved)
    }

    @Test func withoutADefaultOnlyASingleRecordIsFound() throws {
        let saved = record(for: monitor())
        #expect(try find(.configured, in: StateFile(disabled: [saved])) == saved)
        let two = StateFile(disabled: [saved, record(for: display(9007, vendor: 3, model: 4))])
        #expect { try find(.configured, in: two) } throws: { ($0 as? ToolError)?.code == ExitCode.usage }
    }

    @Test func aTargetWithNoRecordIsNotFound() {
        #expect {
            try find(.id(9004), in: StateFile())
        } throws: { ($0 as? ToolError)?.code == ExitCode.notFound }
    }

    @Test func aTargetMatchingTwoRecordsIsRefused() {
        let first = record(for: display(9004, vendor: 4321, model: 8765, name: "WIDE34MON"))
        let second = record(for: display(9006, vendor: 4321, model: 8765, name: "WIDE34MON"))
        #expect {
            try find(.name("WIDE34"), in: StateFile(disabled: [first, second]))
        } throws: { ($0 as? ToolError)?.code == ExitCode.usage }
    }
}

@Suite struct ForgettableTests {
    func isForgettable(_ saved: DisabledRecord, among displays: Display...) -> Bool {
        (try? checkForgettable(saved, in: Snapshot(displays: displays, skyLightListAvailable: true))) != nil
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
        let saved = record(for: monitor())
        #expect {
            try checkForgettable(saved, in: snapshot(builtin(main: true), monitor(on: false)))
        } throws: { ($0 as? ToolError)?.code == ExitCode.refused }
    }

    /// The record's own ID is empty, but an identical monitor that reports
    /// no UUID is connected and off under another ID; it may be the same one.
    @Test func aRecordMatchingAnIdenticalMonitorThatIsOffIsKept() {
        let twin = display(9006, vendor: 4321, model: 8765, active: false, name: "WIDE34MON")
        #expect(!isForgettable(record(for: monitor()), among: builtin(main: true), placeholder(9004), twin))
    }

    @Test func aRecordWithoutIdentityIsJudgedByItsDisplayID() {
        let anonymous = record(for: display(9010))
        #expect(isForgettable(anonymous, among: builtin(main: true), placeholder(9010)))
        #expect(isForgettable(anonymous, among: builtin(main: true), monitor(on: false)))
    }
}
