import CoreGraphics
import Foundation
import Testing
@testable import DispCtlCore

@Suite struct IdentityTests {
    @Test func uuidsDecideAndIgnoreCase() {
        let identity = Identity(uuid: monitorUUID.lowercased(), vendor: 1, model: 2, serial: 0)
        #expect(identity.accepts(monitor()))
    }

    @Test func conflictingUUIDRejectsEvenWithSameHardware() {
        let identity = Identity(uuid: "00000000-0000-0000-0000-000000000001", vendor: 4321, model: 8765, serial: 0)
        #expect(!identity.accepts(monitor()))
    }

    @Test func hardwareDecidesWhenTheDisplayReportsNoUUID() {
        let identity = Identity(uuid: monitorUUID, vendor: 4321, model: 8765, serial: 0)
        #expect(identity.accepts(monitor(on: false)))
    }

    @Test func zeroSerialMatchesAnySerial() {
        let saved = Identity(uuid: nil, vendor: 10, model: 20, serial: 0)
        #expect(saved.accepts(display(9010, vendor: 10, model: 20, serial: 777)))
        let specific = Identity(uuid: nil, vendor: 10, model: 20, serial: 5)
        #expect(!specific.accepts(display(9010, vendor: 10, model: 20, serial: 6)))
        #expect(specific.accepts(display(9010, vendor: 10, model: 20, serial: 0)))
    }

    @Test func anIdentityWithNothingToMatchMatchesNothing() {
        let empty = Identity(uuid: nil, vendor: 0, model: 0, serial: 0)
        #expect(!empty.isUsable)
        #expect(!empty.accepts(placeholder(9002)))
    }

    @Test func exactUUIDMatchesWinOverHardwareMatches() {
        let twin = display(9005, vendor: 4321, model: 8765, active: false)
        let identity = Identity(uuid: monitorUUID, vendor: 4321, model: 8765, serial: 0)
        #expect(identity.candidates(in: [twin, monitor()]).map(\.id) == [9004])
        #expect(identity.candidates(in: [twin]).map(\.id) == [9005])
    }
}

@Suite struct TargetQueryTests {
    @Test(arguments: [
        ("", TargetQuery.configured),
        ("4", .id(4)),
        ("ID:4", .id(4)),
        ("uuid:\(monitorUUID)", .uuid(monitorUUID)),
        (monitorUUID, .uuid(monitorUUID)),
        ("name:WIDE34", .name("WIDE34")),
        ("WIDE34", .name("WIDE34")),
        ("4321:8765", .hardware(vendor: 4321, model: 8765, serial: 0)),
        ("4321/8765/7", .hardware(vendor: 4321, model: 8765, serial: 7)),
        ("4321:abc", .name("4321:abc")),
        ("4321::8765", .name("4321::8765")),
        ("AC/DC", .name("AC/DC")),
    ])
    func parses(text: String, expected: TargetQuery) throws {
        #expect(try TargetQuery(text) == expected)
    }

    @Test func rejectsABadID() {
        #expect(throws: ToolError.self) { try TargetQuery("id:x") }
    }
}

@Suite struct PreferredNameTests {
    let names = ["en_US": "Color LCD", "de_AT": "Farb-LCD (AT)", "de_DE": "Farb-LCD", "hu": "Színes LCD", "ar": ""]

    @Test func exactLocaleFirst() {
        #expect(preferredName(in: names, languages: ["de-DE", "en-US"]) == "Farb-LCD")
    }

    @Test func sameLanguageWhenTheRegionDiffers() {
        #expect(preferredName(in: names, languages: ["hu-GB"]) == "Színes LCD")
        #expect(preferredName(in: names, languages: ["de-CH"]) == "Farb-LCD (AT)")
    }

    @Test func fallsBackToUSEnglish() {
        #expect(preferredName(in: names, languages: ["ja-JP"]) == "Color LCD")
    }

    @Test func emptyNamesCountAsMissing() {
        #expect(preferredName(in: names, languages: ["ar"]) == "Color LCD")
        #expect(preferredName(in: ["en_US": ""], languages: ["en-US"]) == nil)
    }
}

@Suite struct UnknownDisplayTests {
    /// What CoreGraphics returned for IDs 9001 and 12345 on macOS 27.0.1.
    @Test func recognisesWhatCoreGraphicsReturnsForAnUnknownID() {
        #expect(isUnknownToCoreGraphics(vendor: .max, model: .max))
        #expect(!isUnknownToCoreGraphics(vendor: 4321, model: 8765))
        #expect(!isUnknownToCoreGraphics(vendor: 0, model: 0))
    }
}

@Suite struct LocateAndResolveTests {
    @Test func aDisabledDisplayIsFoundUnderItsSavedID() throws {
        let saved = record(for: monitor())
        let target = try locate(saved.identity, record: saved, snapshot: snapshot(builtin(main: true), monitor(on: false)),
                                describing: "test")
        #expect(target.display?.id == 9004)
    }

    @Test func refusesWhenTheSavedIDNowBelongsToAnotherMonitor() {
        let saved = record(for: monitor())
        let other = display(9004, uuid: "00000000-0000-0000-0000-000000000002", vendor: 4, model: 5, name: "Other")
        #expect {
            try locate(saved.identity, record: saved, snapshot: snapshot(builtin(main: true), other), describing: "test")
        } throws: { ($0 as? ToolError)?.code == ExitCode.refused }
    }

    @Test func usesAnUnidentifiedEntryUnderTheSavedID() throws {
        let saved = record(for: monitor())
        let target = try locate(saved.identity, record: saved, snapshot: snapshot(builtin(main: true), placeholder(9004)),
                                describing: "test")
        #expect(target.display?.id == 9004)
    }

    @Test func idTargetFollowsTheRecordWhenTheIDChanged() throws {
        let saved = record(for: monitor(9004))
        let state = StateFile(disabled: [saved])
        let target = try resolve(.id(9006), snapshot: snapshot(builtin(main: true), monitor(9006, on: false)),
                                 state: state, config: ConfigFile())
        #expect(target.display?.id == 9006)
        #expect(target.record == saved)
    }

    @Test func bareTargetUsesTheOnlyRecordWithoutADefault() throws {
        let saved = record(for: monitor())
        let target = try resolve(.configured, snapshot: snapshot(builtin(main: true), monitor(on: false)),
                                 state: StateFile(disabled: [saved]), config: ConfigFile())
        #expect(target.record == saved)
    }

    @Test func nameMatchingALiveAndASavedDisplayIsAmbiguous() {
        let other = display(9007, uuid: "00000000-0000-0000-0000-000000000003", vendor: 4, model: 5, name: "WIDE34 spare")
        let state = StateFile(disabled: [record(for: monitor())])
        #expect {
            try resolve(.name("WIDE34"), snapshot: snapshot(builtin(main: true), other), state: state, config: ConfigFile())
        } throws: { ($0 as? ToolError)?.code == ExitCode.usage }
    }
}

@Suite struct EnabledDisplayTests {
    /// Identical monitors: A (9004) stays on while B (9005) is turned on. Both
    /// report the same hardware numbers and, here, no UUID.
    func twin(_ id: CGDirectDisplayID, uuid: String? = nil, active: Bool = true) -> Display {
        display(id, uuid: uuid, vendor: 4321, model: 8765, active: active, name: "WIDE34MON")
    }

    func found(_ target: Target, enabled id: CGDirectDisplayID = 9005, before: Set<CGDirectDisplayID>,
               _ active: Display...) -> CGDirectDisplayID? {
        enabledDisplay(target, enabledID: id, activeBefore: before, active: active)?.id
    }

    @Test func theTwinThatWasAlreadyOnDoesNotCount() {
        let target = Target(display: twin(9005, active: false), record: record(for: twin(9005, active: false)))
        #expect(found(target, before: [9001, 9004], builtin(), twin(9004)) == nil)
        #expect(found(target, before: [9001, 9004], builtin(), twin(9004), twin(9005)) == 9005)
    }

    /// Only the wait: when the off twin reports no UUID, `locate` resolves
    /// the target to the twin that is on (an exact UUID match wins), so `on`
    /// does not get this far.
    @Test func twinsWithTheSameUUIDAreToldApartTheSameWay() {
        let target = Target(display: twin(9005, active: false), record: record(for: twin(9005, uuid: monitorUUID)))
        #expect(found(target, before: [9001, 9004], builtin(), twin(9004, uuid: monitorUUID)) == nil)
        #expect(found(target, before: [9001, 9004], builtin(), twin(9004, uuid: monitorUUID),
                      twin(9005, uuid: monitorUUID)) == 9005)
    }

    @Test func aTwinThatComesBackUnderANewIDIsFound() {
        let target = Target(display: twin(9005, active: false), record: record(for: twin(9005, active: false)))
        #expect(found(target, before: [9001, 9004], builtin(), twin(9004), twin(9007)) == 9007)
    }

    @Test func theEnabledIDBreaksATieBetweenNewTwins() {
        let target = Target(display: twin(9005, active: false), record: record(for: twin(9005, active: false)))
        #expect(found(target, before: [9001], builtin(), twin(9005), twin(9007)) == 9005)
        #expect(found(target, before: [9001], builtin(), twin(9006), twin(9007)) == nil)
    }

    @Test func anUnrelatedDisplayUnderTheEnabledIDDoesNotCount() {
        let target = Target(display: monitor(on: false), record: record(for: monitor()))
        let other = display(9004, uuid: "00000000-0000-0000-0000-000000000004", vendor: 1, model: 2)
        #expect(found(target, enabled: 9004, before: [9001], builtin(), other) == nil)
        #expect(found(target, enabled: 9004, before: [9001], builtin(), monitor()) == 9004)
    }

    @Test func withoutAnIdentityTheEnabledIDDecides() {
        let target = Target(display: placeholder(9006), record: nil)
        #expect(found(target, enabled: 9006, before: [9001], builtin(), display(9006)) == 9006)
    }
}
