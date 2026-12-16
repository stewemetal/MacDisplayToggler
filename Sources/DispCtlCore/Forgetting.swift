import CoreGraphics
import Foundation

/// The saved record a target names, for `forget`. It matches records rather
/// than displays, because the monitor a record is for may be gone and its
/// saved ID may now belong to another monitor. A display ID also finds the
/// record `list` shows on that display's row.
package func recordToForget(_ query: TargetQuery, state: StateFile, config: ConfigFile,
                            snapshot: Snapshot) throws -> DisabledRecord {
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
    case .id(let id), .display(let id, _):
        let placed = placeRecords(state, in: snapshot).byDisplay[id]
        found = state.disabled.filter { $0.displayID == id || $0 == placed }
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
        throw ToolError("\(what) matches more than one record: \(list). Pass a UUID or saved display ID instead.",
                        code: ExitCode.usage)
    }
    return record
}

/// Refuses when a connected display that is off may be the one the record is
/// for: without the record nothing would restore its arrangement, and the app
/// would no longer turn it back on at quit. `dispctl on` brings it back and
/// clears the record itself.
package func checkForgettable(_ record: DisabledRecord, in snapshot: Snapshot) throws {
    let connectedOff = snapshot.displays.first { display in
        guard !display.isBuiltin, !display.isPlaceholder, !display.isActive else { return false }
        return record.identity.isUsable ? record.identity.accepts(display) : display.id == record.displayID
    }
    guard let display = connectedOff else { return }
    throw ToolError(
        "\(display.name ?? record.name ?? "display \(display.id)") (ID \(display.id)) is connected and off, and "
            + "the record may be for it. Run `dispctl on id:\(display.id)` to turn it back on, which also "
            + "clears the record.", code: ExitCode.refused)
}

private func dropRecord(_ record: DisabledRecord, snapshot: Snapshot, dryRun: Bool, report: Reporter) throws {
    try checkForgettable(record, in: snapshot)
    let by = record.origin == .app ? "Display Toggler" : "dispctl"
    let what = "\(record.name ?? "the display") (saved as ID \(record.displayID), turned off by \(by))"
    if dryRun {
        report.info("Dry run: would forget the record for \(what).")
        return
    }
    try Store.removeRecord(record)
    report.info("Forgot the record for \(what).")
    if snapshot.display(record.displayID)?.isPlaceholder == true {
        report.info("If it is still connected and dark, `dispctl on id:\(record.displayID)` turns it on.")
    }
}

/// `dispctl forget`: drops the saved record of a display that is gone for
/// good, so `on`, `list` and the app's quit stop looking for it.
package func forget(_ query: TargetQuery, dryRun: Bool, report: Reporter) throws {
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        let record = try recordToForget(query, state: state, config: try Store.loadConfig(), snapshot: snapshot)
        try dropRecord(record, snapshot: snapshot, dryRun: dryRun, report: report)
    }
}

/// The app's Forget: drops the record its row showed. A record that has
/// changed or gone since the list was loaded is left alone.
package func forgetRecord(_ record: DisabledRecord, report: Reporter) throws {
    try Store.withLock {
        let state = try Store.loadState()
        guard state.disabled.contains(record) else { return }
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        try dropRecord(record, snapshot: snapshot, dryRun: false, report: report)
    }
}
