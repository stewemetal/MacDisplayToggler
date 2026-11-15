import CoreGraphics
import Foundation

package enum TargetQuery: Equatable, Sendable {
    case configured
    case id(CGDirectDisplayID)
    case uuid(String)
    case hardware(vendor: UInt32, model: UInt32, serial: UInt32)
    case name(String)
    /// A row in the app: this display ID, as long as it still holds the
    /// monitor the row showed. The CLI has no syntax for it.
    case display(CGDirectDisplayID, expected: Identity)

    package init(_ text: String?) throws {
        guard let text, !text.isEmpty else { self = .configured; return }
        let lower = text.lowercased()
        if lower.hasPrefix("id:") || text.allSatisfy(\.isNumber) {
            let digits = lower.hasPrefix("id:") ? String(text.dropFirst(3)) : text
            guard let id = UInt32(digits) else { throw ToolError("invalid display ID '\(text)'.", code: ExitCode.usage) }
            self = .id(id)
        } else if lower.hasPrefix("uuid:") {
            self = .uuid(String(text.dropFirst(5)))
        } else if UUID(uuidString: text) != nil {
            self = .uuid(text)
        } else if lower.hasPrefix("name:") {
            self = .name(String(text.dropFirst(5)))
        } else if let numbers = Self.hardwareNumbers(text) {
            self = .hardware(vendor: numbers[0], model: numbers[1], serial: numbers.count == 3 ? numbers[2] : 0)
        } else {
            self = .name(text)
        }
    }

    /// `vendor:model[:serial]`, with `:` or `/` between the numbers; nil for anything else.
    private static func hardwareNumbers(_ text: String) -> [UInt32]? {
        let parts = text.split(omittingEmptySubsequences: false) { $0 == ":" || $0 == "/" }.compactMap { UInt32($0) }
        let separators = text.filter { $0 == ":" || $0 == "/" }.count
        guard (2...3).contains(parts.count), parts.count == separators + 1 else { return nil }
        return parts
    }
}

package struct Target: Sendable {
    /// The display as macOS lists it now. For a disabled display this may be
    /// an entry without UUID or name.
    package var display: Display?
    /// dispctl's saved record for the display, if it has one (see `DisabledRecord`).
    package var record: DisabledRecord?

    package var name: String {
        display?.name ?? record?.name
            ?? (display?.isBuiltin == true ? "Built-in display" : "display \(id.map(String.init) ?? "?")")
    }
    package var id: CGDirectDisplayID? { display?.id ?? record?.displayID }
    package var identity: Identity? { record?.identity ?? display?.identity }
}

package func notFound(_ what: String) -> ToolError {
    ToolError("no display matches \(what). Run `dispctl list` to see the displays macOS knows about.",
              code: ExitCode.notFound)
}

/// Finds the display for an identity. When several displays match, prefers the
/// ID dispctl disabled. Refuses rather than guess when the saved ID now belongs
/// to a different, identifiable monitor.
package func locate(_ identity: Identity, record: DisabledRecord?, pinnedID: CGDirectDisplayID? = nil,
                    snapshot: Snapshot, describing what: String) throws -> Target
{
    var matches = identity.candidates(in: snapshot.displays.filter { !$0.isPlaceholder })
    if let pinnedID { matches = matches.filter { $0.id == pinnedID } }
    if matches.count > 1, let record {
        let sameID = matches.filter { $0.id == record.displayID }
        if sameID.count == 1 { matches = sameID }
    }
    if matches.count > 1 {
        let list = matches.map { "ID \($0.id)\($0.name.map { " (\($0))" } ?? "")" }.joined(separator: ", ")
        throw ToolError("\(what) matches more than one display: \(list). Pass a display ID or UUID instead.",
                        code: ExitCode.usage)
    }
    var display = matches.first
    if display == nil, let record, let holder = snapshot.display(record.displayID) {
        guard !holder.isIdentifiable else {
            throw ToolError(
                "the display ID dispctl saved for \(record.name ?? "the display") (\(record.displayID)) now belongs to "
                    + "\(holder.name ?? (holder.isBuiltin ? "the built-in display" : "another display")); "
                    + "refusing to act on it. Reconnect the monitor, or pass "
                    + "its current ID from `dispctl list`.", code: ExitCode.refused)
        }
        // A disabled display may report no UUID or EDID numbers under its saved ID.
        display = holder
    }
    if display == nil && record == nil { throw notFound(what) }
    return Target(display: display, record: record)
}

/// `allowUnidentifiedID` lets `on` act on an explicit ID whose entry carries no
/// identity, which a disabled display may look like once its record is gone.
package func resolve(_ query: TargetQuery, snapshot: Snapshot, state: StateFile, config: ConfigFile,
                     allowUnidentifiedID: Bool = false) throws -> Target
{
    switch query {
    case .configured:
        if let target = config.defaultTarget {
            return try locate(target.identity, record: state.record(for: target.identity), snapshot: snapshot,
                              describing: "the default display (\(target.name ?? target.identity.uuid ?? "?"))")
        }
        if state.disabled.count == 1 {
            let record = state.disabled[0]
            return try locate(record.identity, record: record, snapshot: snapshot,
                              describing: record.name ?? "the display dispctl disabled")
        }
        throw ToolError(
            "no default display is set. Pick one from `dispctl list` and run `dispctl set-default <target>`, "
                + "or pass a target.", code: ExitCode.usage)
    case .id(let id):
        let display = snapshot.display(id)
        let record = state.disabled.first { $0.displayID == id }
            ?? display.flatMap { shown in shown.isIdentifiable ? state.disabled.first { $0.identity.accepts(shown) } : nil }
        if let record {
            return try locate(record.identity, record: record, pinnedID: display?.isIdentifiable == true ? id : nil,
                              snapshot: snapshot, describing: "ID \(id)")
        }
        guard let display, !display.isPlaceholder || allowUnidentifiedID else { throw notFound("ID \(id)") }
        return Target(display: display, record: nil)
    case .uuid(let uuid):
        let record = state.disabled.first { $0.uuid?.caseInsensitiveCompare(uuid) == .orderedSame }
        let identity = record?.identity ?? Identity(uuid: uuid, vendor: 0, model: 0, serial: 0)
        return try locate(identity, record: record, snapshot: snapshot, describing: "UUID \(uuid)")
    case .hardware(let vendor, let model, let serial):
        let identity = Identity(uuid: nil, vendor: vendor, model: model, serial: serial)
        return try locate(identity, record: state.record(for: identity), snapshot: snapshot,
                          describing: "\(vendor):\(model):\(serial)")
    case .name(let text):
        let live = snapshot.displays.filter { $0.name?.localizedCaseInsensitiveContains(text) == true }
        let saved = state.disabled.filter { record in
            record.name?.localizedCaseInsensitiveContains(text) == true && !live.contains(where: record.identity.accepts)
        }
        switch (live.count, saved.count) {
        case (1, 0):
            return try locate(live[0].identity, record: state.record(for: live[0].identity), pinnedID: live[0].id,
                              snapshot: snapshot, describing: "'\(text)'")
        case (0, 1):
            return try locate(saved[0].identity, record: saved[0], snapshot: snapshot, describing: "'\(text)'")
        case (0, 0):
            throw notFound("the name '\(text)'")
        default:
            throw ToolError("the name '\(text)' matches more than one display; pass a display ID or UUID instead.",
                            code: ExitCode.usage)
        }
    case .display(let id, let expected):
        guard let display = snapshot.display(id), !display.isPlaceholder else { throw notFound("ID \(id)") }
        guard !expected.isUsable || expected.accepts(display) else {
            throw ToolError("display ID \(id) now belongs to another monitor; the list was out of date. Try again.",
                            code: ExitCode.refused)
        }
        // Only the record placed on this display: an identical monitor's record
        // may also match on vendor and model. The identity check above cannot
        // tell identical serial-0 monitors apart if they swap IDs between the
        // list and the click; that window is a replug.
        return Target(display: display, record: placeRecords(state, in: snapshot).byDisplay[id])
    }
}

/// Which display, if any, each saved record belongs to, using the same lookup
/// as `status` and `on`. Records that match no display, or that lose (or tie
/// for) a display to another record, come back in `unplaced`.
package func placeRecords(_ state: StateFile, in snapshot: Snapshot)
    -> (byDisplay: [CGDirectDisplayID: DisabledRecord], unplaced: [DisabledRecord])
{
    var claims: [CGDirectDisplayID: [DisabledRecord]] = [:]
    var unplaced: [DisabledRecord] = []
    for record in state.disabled {
        if let id = (try? locate(record.identity, record: record, snapshot: snapshot, describing: ""))?.display?.id {
            claims[id, default: []].append(record)
        } else {
            unplaced.append(record)
        }
    }
    var byDisplay: [CGDirectDisplayID: DisabledRecord] = [:]
    for (id, records) in claims {
        // Several records land on one display when identical monitors report
        // no UUID. The one saved under this display ID keeps it; if none or
        // several were, none of them does, rather than guess.
        let savedHere = records.filter { $0.displayID == id }
        let owner = records.count == 1 ? records[0] : savedHere.count == 1 ? savedHere[0] : nil
        if let owner { byDisplay[id] = owner }
        unplaced += records.filter { $0 != owner }
    }
    unplaced.sort { state.disabled.firstIndex(of: $0)! < state.disabled.firstIndex(of: $1)! }
    return (byDisplay, unplaced)
}
