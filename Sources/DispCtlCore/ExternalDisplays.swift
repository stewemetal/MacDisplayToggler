import CoreGraphics
import Foundation

/// One connected external display, on or off, as the menu bar app lists it.
package struct ExternalDisplay: Identifiable, Equatable, Sendable {
    /// The monitor's UUID when macOS or a saved record has one, so it stays the
    /// same while the display is off; otherwise its hardware numbers and ID.
    package var id: String
    package var displayID: CGDirectDisplayID
    package var name: String
    package var isOn: Bool
    package var isMain: Bool
    /// False when the saved ID shows only an empty output: the monitor is
    /// unplugged, or reports nothing while off.
    package var isDetected: Bool
    /// Points, as the arrangement uses them; zero while the display is off.
    package var size: CGSize
    /// Set while dispctl or the app has it turned off.
    package var record: DisabledRecord?
    /// False when it is the only active display, so turning it off would leave no screen.
    package var canTurnOff: Bool
    /// How `disable` and `enable` address it.
    package var query: TargetQuery
}

/// The external displays macOS reports now, on or off, with the record for
/// each one dispctl or the app turned off. The built-in display is left out,
/// and so are outputs with nothing identifiable on them, unless a record
/// points at one: then either the monitor is unplugged, or it reports nothing
/// while off. The test monitor kept reporting its vendor and model while off
/// (measured); other monitors are unmeasured, so such a row stays, marked as
/// not detected.
package func externalDisplays(snapshot: Snapshot, state: StateFile) -> [ExternalDisplay] {
    let records = placeRecords(state, in: snapshot).byDisplay
    let activeIDs = snapshot.active.map(\.id)
    return snapshot.displays.compactMap { display in
        let record = records[display.id]
        guard !display.isBuiltin, !display.isPlaceholder || record != nil else { return nil }
        let uuid = display.uuid ?? record?.uuid
        return ExternalDisplay(
            id: uuid ?? "\(display.hardware)@\(display.id)",
            displayID: display.id,
            name: display.name ?? record?.name ?? "Display \(display.id)",
            isOn: display.isActive,
            isMain: display.isMain,
            isDetected: !display.isPlaceholder,
            size: display.isActive ? display.bounds.size : .zero,
            record: record,
            canTurnOff: display.isActive && !otherActiveIDs(than: display.id, in: activeIDs).isEmpty,
            // A UUID names one monitor. An empty output has nothing to pin, so
            // its row uses the record's own target, as `dispctl on` would.
            // Otherwise vendor:model:serial may match an identical monitor
            // too, so pin the display ID.
            query: uuid.map(TargetQuery.uuid) ?? (display.isPlaceholder ? record?.query : nil)
                ?? .display(display.id, expected: display.identity))
    }
}

/// Lists the external displays under the lock, so a change the CLI is making
/// right now is never shown half done.
package func loadExternalDisplays() throws -> [ExternalDisplay] {
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        return externalDisplays(snapshot: snapshot, state: state)
    }
}

/// Turns back on every display the app turned off, for when the app quits.
/// Each display is handled in its own hold of the lock, with its record read
/// again there, so a display the CLI has turned on, or off again, in the
/// meantime is left as the CLI set it. A display whose ID macOS no longer
/// knows is skipped: it is unplugged, and its record stays for when it is
/// back. Returns one message per display whose restore did not finish (it may
/// be off, or on with its arrangement not restored), or for a state file
/// that could not be read.
package func enableDisplaysTurnedOffByApp(report: Reporter) -> [String] {
    var handled: Set<String> = []
    var failures: [String] = []
    while true {
        let pass: RestorePass
        do {
            pass = try Store.withLock { try restoreNextDisplayTurnedOffByApp(handled: &handled, report: report) }
        } catch {
            // The lock or the state file failed before a display was picked;
            // trying again would fail the same way.
            return failures + [(error as? ToolError)?.message ?? "\(error)"]
        }
        switch pass {
        case .done: return failures
        case .restored, .notConnected: continue
        case .failed(let text): failures.append(text)
        }
    }
}

/// Whether a display matching the record is active now.
private func isActiveNow(_ record: DisabledRecord) -> Bool {
    guard let now = try? Snapshot.take() else { return false }
    return !record.identity.candidates(in: now.active).isEmpty
}

private enum RestorePass {
    case done
    case restored
    case notConnected
    case failed(String)
}

/// Picks the next record the app made that is not in `handled` yet, adds it,
/// and turns its display back on. Call it holding the lock.
private func restoreNextDisplayTurnedOffByApp(handled: inout Set<String>,
                                              report: Reporter) throws -> RestorePass {
    func key(_ record: DisabledRecord) -> String { "\(record.displayID)@\(record.disabledAt.timeIntervalSince1970)" }
    let state = try Store.loadState()
    guard let record = state.disabled.first(where: { $0.origin == .app && !handled.contains(key($0)) }) else {
        return .done
    }
    handled.insert(key(record))
    let name = record.name ?? "A display"
    do {
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        var target = try resolve(record.query, snapshot: snapshot, state: state, config: ConfigFile(),
                                 allowUnidentifiedID: true)
        guard let resolved = target.display else {
            report.info("\(name) is not connected, so it stays off until it is plugged in and turned on.")
            return .notConnected
        }
        let placed = placeRecords(state, in: snapshot).byDisplay
        if placed[resolved.id] != record {
            // With identical monitors that report no UUID, the record has
            // resolved to a twin. Skip it only when its own ID is gone and the
            // twin belongs to another record; try an empty output at its own
            // ID as any not-detected display; otherwise say so.
            let saved = snapshot.display(record.displayID)
            if saved == nil, placed[resolved.id] != nil {
                report.info("\(name) is not connected (an identical monitor is), so it stays off.")
                return .notConnected
            }
            guard let saved, saved.isPlaceholder else {
                return .failed("\(name): it could not be told apart from another monitor of the same model, "
                                   + "so it was left off.")
            }
            target = Target(display: saved, record: record)
        }
        let display = target.display ?? resolved
        do {
            try turnOn(target, restore: true, dryRun: false, report: report)
        } catch where display.isPlaceholder && !isActiveNow(record) {
            throw ToolError("it was not detected and may be unplugged; "
                                + ((error as? ToolError)?.message ?? "\(error)"))
        }
        return .restored
    } catch {
        return .failed("\(name): \((error as? ToolError)?.message ?? "\(error)")")
    }
}
