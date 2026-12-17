import CoreGraphics
import Foundation

func otherActiveIDs(than id: CGDirectDisplayID, in active: [CGDirectDisplayID]) -> [CGDirectDisplayID] {
    active.filter { $0 != id && CGDisplayMirrorsDisplay($0) != id }
}

/// Disables the target. Returns the saved record, or nil when nothing was
/// changed (dry run, or the display was already off). `interrupted` is checked
/// just before the change, so a Ctrl-C that came in earlier cancels it.
package func turnOff(_ target: Target, snapshot: Snapshot, dryRun: Bool, origin: Origin, report: Reporter,
                     interrupted: () -> Bool = { false }) throws -> DisabledRecord? {
    if target.display?.isBuiltin == true {
        throw ToolError("refusing to disable the built-in display.", code: ExitCode.refused)
    }
    guard let display = target.display, display.isActive else {
        if let record = target.record {
            let by = record.origin == .app ? "Display Toggler" : "dispctl"
            report.info("\(target.name) is already off (disabled by \(by)).")
            return nil
        }
        throw ToolError("\(target.name) is not active, so there is nothing to turn off.")
    }
    let lastDisplay = ToolError(
        "refusing to disable \(target.name): it is the only active display (is the lid closed?), "
            + "so no screen would remain.", code: ExitCode.refused)
    let remaining = otherActiveIDs(than: display.id, in: snapshot.active.map(\.id))
    if remaining.isEmpty { throw lastDisplay }
    let api = try PrivateAPI.requireConfigureDisplayEnabled()
    if dryRun {
        let names = remaining.compactMap(snapshot.display).map { "\($0.name ?? "display \($0.id)") (ID \($0.id))" }
        report.info("Dry run: would disable \(target.name) (ID \(display.id)) with \(api.symbol).")
        report.info("Displays that would stay active: \(names.joined(separator: ", ")).")
        return nil
    }

    let record = DisabledRecord(display: display, snapshot: snapshot, origin: origin)
    // Saved before the change, so `on` can find the display even if this process dies halfway.
    try Store.replaceRecord(with: record)
    // The lid may have closed, or a display gone, since the snapshot.
    let activeNow: [CGDirectDisplayID]
    do {
        activeNow = try activeDisplayIDs()
    } catch let error as ToolError {
        throw ToolError(error.message + Store.removeRecordNoting(record))
    }
    guard activeNow.contains(display.id) else {
        throw ToolError("\(target.name) went inactive before dispctl changed it; nothing was done."
            + Store.removeRecordNoting(record))
    }
    guard !otherActiveIDs(than: display.id, in: activeNow).isEmpty else {
        throw ToolError(lastDisplay.message + Store.removeRecordNoting(record), code: ExitCode.refused)
    }
    // Let a pending signal handler run, then honour it before anything changes.
    RunLoop.current.run(mode: .default, before: Date())
    guard !interrupted() else {
        throw ToolError("interrupted before the display was changed; nothing was done."
            + Store.removeRecordNoting(record))
    }

    var completionError: String?
    do {
        try setEnabled(display.id, false)
    } catch .notApplied(let message) {
        throw ToolError("could not disable \(target.name): \(message)" + Store.removeRecordNoting(record))
    } catch {
        completionError = error.message
    }
    if waitUntil(timeout: 6, { isInactive(display.id) }) {
        if let completionError { report.warning("\(completionError), but the display did turn off.") }
        return record
    }

    // The request went out but the display is still on. Ask for it back on,
    // and keep the record either way: if the disable lands late after all,
    // `on` can still find the display. A record for an active display is
    // cleared by the next `on`.
    var reason = completionError.map { "could not disable \(target.name): \($0)" }
        ?? "\(api.symbol) reported success, but \(target.name) was still active after 6 s; "
        + "macOS \(macOSVersion) may not honour the call."
    do {
        try setEnabled(display.id, true)
        reason += " dispctl asked for it to stay on."
    } catch {
        reason += " Asking for it to stay on also failed: \(error.message)."
    }
    throw ToolError(reason + " If it goes dark, run `\(record.undoCommand)`.")
}

func isValidCoordinate(_ value: Double) -> Bool {
    value.isFinite && Double(Int32.min) <= value.rounded() && value.rounded() <= Double(Int32.max)
}

/// The saved display mode to re-apply, if the display is not in it now.
func modeToRestore(_ record: DisabledRecord, on id: CGDirectDisplayID) -> (mode: CGDisplayMode?, notes: [String]) {
    guard let saved = record.mode else { return (nil, []) }
    guard let current = CGDisplayCopyDisplayMode(id) else {
        return (nil, ["Could not read the current mode, so the saved mode was not checked."])
    }
    if saved.matches(current) { return (nil, ["Resolution matches what was saved."]) }
    let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
    let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
    guard let mode = modes.first(where: saved.matches) else {
        return (nil, ["Saved mode \(saved.summary) is not offered now; left at \(SavedMode(current).summary)."])
    }
    return (mode, [])
}

/// The saved placements paired one to one with the active displays, or the
/// reason the saved arrangement cannot be put back. `modeRestored` says the
/// target is about to get its saved mode, and so its saved size, back.
/// `isMirrored` treats a failed query (-1) as mirrored, which leaves the
/// arrangement alone.
func placementsToRestore(
    _ record: DisabledRecord, active: [Display], target: CGDirectDisplayID, modeRestored: Bool,
    isMirrored: (CGDirectDisplayID) -> Bool = { CGDisplayIsInMirrorSet($0) != 0 }
) -> Result<[(display: Display, placement: SavedPlacement)], ToolError> {
    var pairs: [(display: Display, placement: SavedPlacement)] = []
    for placement in record.layout {
        let match = active.first { display in
            if let saved = placement.uuid, let current = display.uuid {
                return saved.caseInsensitiveCompare(current) == .orderedSame
            }
            return display.id == placement.displayID
        }
        guard let match else { return .failure(ToolError("the active displays are not the ones saved with it")) }
        guard !pairs.contains(where: { $0.display.id == match.id }) else {
            return .failure(ToolError("two saved positions belong to the same display"))
        }
        pairs.append((match, placement))
    }
    guard Set(pairs.map(\.display.id)) == Set(active.map(\.id)) else {
        return .failure(ToolError("other displays are active than when it was saved"))
    }
    guard !active.contains(where: { isMirrored($0.id) }) else {
        return .failure(ToolError("mirroring is on, and moving a mirrored display would end the mirroring"))
    }
    guard pairs.allSatisfy({ isValidCoordinate($0.placement.x) && isValidCoordinate($0.placement.y) }) else {
        return .failure(ToolError("the saved positions are out of range"))
    }
    let sizesFit = pairs.allSatisfy { pair in
        if pair.display.id == target && modeRestored { return true }
        return abs(pair.display.bounds.width - pair.placement.width) < 0.5
            && abs(pair.display.bounds.height - pair.placement.height) < 0.5
    }
    guard sizesFit else { return .failure(ToolError("a display changed size, so the saved positions no longer fit")) }
    return .success(pairs)
}

/// Re-applies the saved display mode and arrangement where macOS did not
/// restore them. Returns lines describing what happened; throws when reading
/// the displays or a configuration change fails.
func restoreArrangement(_ record: DisabledRecord, enabled: Display) throws -> [String] {
    waitForStableArrangement()
    let active = try Snapshot.take().active
    let (modeToSet, modeNotes) = modeToRestore(record, on: enabled.id)
    var notes = modeNotes
    var pairs: [(display: Display, placement: SavedPlacement)] = []
    switch placementsToRestore(record, active: active, target: enabled.id, modeRestored: modeToSet != nil) {
    case .success(let found):
        pairs = found
    case .failure(let reason):
        notes.append("Arrangement left as macOS set it: \(reason.message).")
    }
    let originsMatch = pairs.allSatisfy {
        abs($0.display.bounds.origin.x - $0.placement.x) < 0.5 && abs($0.display.bounds.origin.y - $0.placement.y) < 0.5
    }
    if !pairs.isEmpty && originsMatch && modeToSet == nil { notes.append("Arrangement matches what was saved.") }
    if modeToSet == nil && (pairs.isEmpty || originsMatch) { return notes }

    do {
        try commitConfiguration { config in
            if let mode = modeToSet {
                let error = CGConfigureDisplayWithDisplayMode(config, enabled.id, mode, nil)
                if error != .success { return ("CGConfigureDisplayWithDisplayMode", error) }
            }
            // Origins go in the same transaction as a mode change, so the arrangement survives it.
            for pair in pairs {
                let error = CGConfigureDisplayOrigin(
                    config, pair.display.id, Int32(pair.placement.x.rounded()), Int32(pair.placement.y.rounded()))
                if error != .success { return ("CGConfigureDisplayOrigin(display \(pair.display.id))", error) }
            }
            return nil
        }
    } catch {
        throw ToolError(error.message)
    }
    if let mode = modeToSet { notes.append("Restored mode \(SavedMode(mode).summary).") }
    if !pairs.isEmpty && !originsMatch { notes.append("Re-applied the saved arrangement, which macOS had changed.") }
    return notes
}

/// Restores the arrangement if asked, then drops the record. When the restore
/// fails, the record stays, marked pending, so a later `on` can retry.
package func finishRestore(_ record: DisabledRecord, display: Display, restore: Bool, report: Reporter) throws {
    if restore {
        do {
            try restoreArrangement(record, enabled: display).forEach(report.info)
        } catch {
            var pending = record
            pending.restorePending = true
            let saved = (try? Store.replaceRecord(with: pending)) != nil
            let reason = (error as? ToolError)?.message ?? "\(error)"
            throw ToolError(
                "\(record.name ?? "the display") is on again, but restoring its arrangement failed: \(reason). "
                    + (saved ? "Run `dispctl on` to retry, or `dispctl on --no-restore` to drop the saved arrangement."
                             : "The saved arrangement could not be kept for a retry."))
        }
    }
    try Store.removeRecord(record)
}

/// The display that enabling `id` turned on, or nil while that is not clear.
/// With a usable identity, the candidates are the identity's candidates
/// (`Identity.candidates`) among the active displays not in `activeBefore`,
/// since an identical monitor that was already on, reporting no UUID or the
/// same one, matches the identity too. The enabled ID breaks a tie; a tie it does not break
/// gives nil. Without a usable identity, only the enabled ID counts.
func enabledDisplay(_ target: Target, enabledID id: CGDirectDisplayID, activeBefore: Set<CGDirectDisplayID>,
                    active: [Display]) -> Display? {
    guard let identity = target.identity, identity.isUsable else { return active.first { $0.id == id } }
    var matches = identity.candidates(in: active.filter { !activeBefore.contains($0.id) })
    if matches.count > 1 { matches = matches.filter { $0.id == id } }
    return matches.count == 1 ? matches[0] : nil
}

func waitForActive(_ target: Target, enabledID id: CGDirectDisplayID, activeBefore: Set<CGDirectDisplayID>,
                   timeout: TimeInterval) -> Display? {
    var found: Display?
    waitUntil(timeout: timeout) {
        guard let now = try? Snapshot.take() else { return false }
        found = enabledDisplay(target, enabledID: id, activeBefore: activeBefore, active: now.active)
        return found != nil
    }
    return found
}

/// `snapshot` is the one the target was found in. A display active now that
/// was not active in it counts as new, which includes the target if it came on
/// under a new ID in the meantime.
package func turnOn(_ target: Target, snapshot: Snapshot, restore: Bool, dryRun: Bool, report: Reporter) throws {
    if target.display?.isBuiltin == true {
        throw ToolError("dispctl does not change the built-in display.", code: ExitCode.refused)
    }
    if let display = target.display, display.isActive {
        report.info("\(target.name) is already on (ID \(display.id)).")
        guard let record = target.record, !dryRun else { return }
        if record.restorePending {
            try finishRestore(record, display: display, restore: restore, report: report)
        } else {
            // The display came back without `dispctl on` (a restart, or a
            // disable that never took effect); its saved arrangement is out of date.
            try Store.removeRecord(record)
            report.info("Cleared dispctl's out-of-date record for it.")
        }
        return
    }
    guard let id = target.id else { throw notFound(target.name) }
    guard target.display != nil else {
        // CoreGraphics no longer knows the saved ID: the monitor is unplugged.
        // Keep the record so `on` works once it is back.
        throw ToolError("\(target.name) is not connected (macOS no longer knows display ID \(id)). "
                            + "Plug it in, then run `dispctl on` again.", code: ExitCode.notFound)
    }
    let api = try PrivateAPI.requireConfigureDisplayEnabled()
    if dryRun {
        report.info("Dry run: would enable \(target.name) (ID \(id)) with \(api.symbol).")
        return
    }
    let activeBefore = Set(snapshot.active.map(\.id))
    do {
        try setEnabled(id, true)
    } catch {
        throw ToolError("could not enable \(target.name): \(error.message)")
    }
    guard let enabled = waitForActive(target, enabledID: id, activeBefore: activeBefore, timeout: 10) else {
        // Replugging the cable does not help here: macOS keeps a disabled
        // display off across a replug (measured on macOS 27.0.1).
        throw ToolError(
            "\(api.symbol) accepted the request, but \(target.name) did not become active within 10 s. "
                + "Run `dispctl on` again; if it stays dark, log out and back in (see README, Recovery).")
    }
    let idNote = enabled.id == id ? "" : ", was ID \(id)"
    report.info("Enabled \(enabled.name ?? target.name) (ID \(enabled.id)\(idNote)).")
    if let record = target.record { try finishRestore(record, display: enabled, restore: restore, report: report) }
    if let main = describeMain(try? Snapshot.take()) { report.info(main) }
}

// MARK: - Commands shared by the CLI and the app

/// `dispctl off` without the timer: finds the target and turns it off, all
/// under the lock. Returns nil when nothing changed (dry run, already off).
package func disable(_ query: TargetQuery, origin: Origin, dryRun: Bool, report: Reporter,
                     interrupted: () -> Bool = { false }) throws -> DisabledRecord? {
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        let target = try resolve(query, snapshot: snapshot, state: state, config: try Store.loadConfig())
        guard let record = try turnOff(target, snapshot: snapshot, dryRun: dryRun, origin: origin, report: report,
                                       interrupted: interrupted) else { return nil }
        reportDisabled(target, record, report: report)
        return record
    }
}

/// The IDs a snapshot for `query` must include: every saved ID, and an ID the
/// user names even with no record under it (as after `forget`), for when
/// SkyLight's list is unavailable.
package func idsToLookUp(for query: TargetQuery, state: StateFile) -> [CGDirectDisplayID] {
    let saved = state.disabled.map(\.displayID)
    switch query {
    case .id(let id), .display(let id, _): return saved + [id]
    default: return saved
    }
}

/// `dispctl on`: finds the target and turns it on, all under the lock.
package func enable(_ query: TargetQuery, restore: Bool, dryRun: Bool, report: Reporter) throws {
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: idsToLookUp(for: query, state: state))
        let target = try resolve(query, snapshot: snapshot, state: state, config: try Store.loadConfig(),
                                 allowUnidentifiedID: true)
        try turnOn(target, snapshot: snapshot, restore: restore, dryRun: dryRun, report: report)
    }
}

package func reportDisabled(_ target: Target, _ record: DisabledRecord, report: Reporter) {
    report.info("Disabled \(target.name) (ID \(record.displayID)).")
    if let main = describeMain(try? Snapshot.take()) { report.info(main) }
}
