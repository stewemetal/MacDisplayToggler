import CoreGraphics
import Foundation

/// The saved record a target names, for `forget`. It matches records rather
/// than displays, because the monitor a record is for may be gone and its
/// saved ID may now belong to another monitor. A display ID also finds the
/// record `list` shows on that display's row.
package func recordToForget(_ query: TargetQuery, state: StateFile, config: ConfigFile,
                            snapshot: Snapshot) throws -> DisabledRecord {
    func records(at id: CGDirectDisplayID) -> [DisabledRecord] {
        let placed = placeRecords(state, in: snapshot).byDisplay[id]
        return state.disabled.filter { $0.displayID == id || $0 == placed }
    }
    let found: [DisabledRecord]
    let what: String
    switch query {
    case .configured:
        if let target = config.defaultTarget {
            found = state.disabled.filter(target.identity.matches)
            what = "the default display (\(target.name ?? target.identity.uuid ?? "?"))"
        } else if state.disabled.count == 1 {
            found = state.disabled
            what = "the display dispctl disabled"
        } else {
            throw ToolError("no default display is set; pass a target from `dispctl list`.", code: ExitCode.usage)
        }
    case .id(let id):
        found = records(at: id)
        what = "ID \(id)"
    case .display(let id, let expected):
        found = records(at: id).filter { !expected.isUsable || expected.matches($0) }
        what = "ID \(id)"
    case .uuid(let uuid):
        found = state.disabled.filter { $0.uuid?.caseInsensitiveCompare(uuid) == .orderedSame }
        what = "UUID \(uuid)"
    case .hardware(let vendor, let model, let serial):
        found = state.disabled.filter(Identity(uuid: nil, vendor: vendor, model: model, serial: serial).matches)
        what = "\(vendor):\(model):\(serial)"
    case .name(let text):
        found = state.disabled.filter { $0.name?.localizedCaseInsensitiveContains(text) == true }
        what = "'\(text)'"
    }
    guard let record = found.first else {
        throw ToolError("no saved record matches \(what); `dispctl list` shows the saved ones.",
                        code: ExitCode.notFound)
    }
    guard found.count == 1 else {
        let list = found.map { "\($0.name ?? "?") saved as ID \($0.displayID)" }.joined(separator: ", ")
        throw ToolError("\(what) matches more than one record: \(list). Pass a target that matches only one, "
                            + "such as its UUID or name.", code: ExitCode.usage)
    }
    return record
}

/// Refuses when a connected display that is off may be the one the record is
/// for: without the record nothing would restore its arrangement, and the app
/// would no longer turn it back on at quit.
package func checkForgettable(_ record: DisabledRecord, in snapshot: Snapshot) throws {
    // The record's monitor is on, so no display that is off can be it.
    if let uuid = record.uuid,
       snapshot.active.contains(where: { $0.uuid?.caseInsensitiveCompare(uuid) == .orderedSame }) {
        return
    }
    // Without SkyLight's list, a display that is off can be missing from the snapshot.
    guard snapshot.skyLightListAvailable else {
        throw ToolError("cannot tell whether the monitor is connected and off: SLSGetDisplayList is unavailable.",
                        code: ExitCode.refused)
    }
    let connectedOff = snapshot.displays.first { display in
        guard !display.isBuiltin, !display.isPlaceholder, !display.isActive else { return false }
        if record.identity.accepts(display) { return true }
        // An entry under the saved ID that cannot be told apart from the record's monitor may be it.
        return display.id == record.displayID && !canTellApart(display, from: record)
    }
    guard let display = connectedOff else { return }
    throw ToolError(
        "\(display.name ?? record.name ?? "display \(display.id)") (ID \(display.id)) is connected and off, and "
            + "the record may be for it. Turn it on with `dispctl on id:\(display.id)`, then run `forget` again "
            + "if `dispctl list` still shows the record.", code: ExitCode.refused)
}

/// True when both sides carry something to compare: UUIDs, or vendor and
/// model numbers. A display that is off may report neither.
private func canTellApart(_ display: Display, from record: DisabledRecord) -> Bool {
    let bothHaveUUIDs = record.uuid != nil && display.uuid != nil
    let bothHaveNumbers = (record.vendor != 0 || record.model != 0) && (display.vendor != 0 || display.model != 0)
    return bothHaveUUIDs || bothHaveNumbers
}

func dropRecord(_ record: DisabledRecord, snapshot: Snapshot, dryRun: Bool, report: Reporter) throws {
    try checkForgettable(record, in: snapshot)
    let by = record.origin == .app ? "Display Toggler" : "dispctl"
    let what = "\(record.name ?? "the display") (saved as ID \(record.displayID), turned off by \(by))"
    if dryRun {
        report.info("Dry run: would forget the record for \(what).")
        return
    }
    try Store.removeExactRecord(record)
    report.info("Forgot the record for \(what).")
    if snapshot.display(record.displayID)?.isPlaceholder == true {
        report.info("If it is still connected and dark, try `dispctl on id:\(record.displayID)`.")
    }
}

/// `dispctl forget`: drops the saved record of a display that is gone for
/// good, and the arrangement saved with it.
package func forget(_ query: TargetQuery, dryRun: Bool, report: Reporter) throws {
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        let record = try recordToForget(query, state: state, config: try Store.loadConfig(), snapshot: snapshot)
        try dropRecord(record, snapshot: snapshot, dryRun: dryRun, report: report)
    }
}

/// The app's Forget: drops the record its row showed. A record that has
/// changed or gone since the list was loaded is left alone, with an error so
/// the menu says why nothing happened.
package func forgetRecord(_ record: DisabledRecord, report: Reporter) throws {
    try Store.withLock {
        let state = try Store.loadState()
        guard state.disabled.contains(record) else {
            throw ToolError("the saved record changed or was removed after the list was loaded, so nothing was "
                                + "forgotten.", code: ExitCode.refused)
        }
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        try dropRecord(record, snapshot: snapshot, dryRun: false, report: report)
    }
}
