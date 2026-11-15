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
/// each one dispctl or the app turned off. The built-in display and outputs
/// with nothing identifiable on them are left out. A disabled monitor still
/// reports its vendor and model (measured with the test monitor), so a record whose
/// ID now shows only an empty output belongs to a monitor that is unplugged.
package func externalDisplays(snapshot: Snapshot, state: StateFile) -> [ExternalDisplay] {
    let records = placeRecords(state, in: snapshot).byDisplay
    let activeIDs = snapshot.active.map(\.id)
    return snapshot.displays.compactMap { display in
        guard !display.isBuiltin, !display.isPlaceholder else { return nil }
        let record = records[display.id]
        let uuid = display.uuid ?? record?.uuid
        return ExternalDisplay(
            id: uuid ?? "\(display.hardware)@\(display.id)",
            displayID: display.id,
            name: display.name ?? record?.name ?? "Display \(display.id)",
            isOn: display.isActive,
            isMain: display.isMain,
            size: display.isActive ? display.bounds.size : .zero,
            record: record,
            canTurnOff: display.isActive && !otherActiveIDs(than: display.id, in: activeIDs).isEmpty,
            // A UUID names one monitor. Without one, vendor:model:serial may
            // match an identical monitor too, so pin the display ID instead.
            query: uuid.map(TargetQuery.uuid) ?? .display(display.id, expected: display.identity))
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
/// meantime is left as the CLI set it. Displays that are not connected are
/// skipped; their records stay for when they are plugged in again. Returns
/// one message per display that could not be turned back on, or for a state
/// file that could not be read.
package func enableDisplaysTurnedOffByApp(report: Reporter) -> [String] {
    var handled: Set<String> = []
    var failures: [String] = []
    func key(_ record: DisabledRecord) -> String { "\(record.displayID)@\(record.disabledAt.timeIntervalSince1970)" }
    while true {
        var current: DisabledRecord?
        do {
            let found: Bool = try Store.withLock {
                let state = try Store.loadState()
                guard let record = state.disabled.first(where: { $0.origin == .app && !handled.contains(key($0)) })
                else { return false }
                current = record
                handled.insert(key(record))
                let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
                let target = try resolve(record.query, snapshot: snapshot, state: state, config: ConfigFile(),
                                         allowUnidentifiedID: true)
                guard let display = target.display, !display.isPlaceholder else {
                    report.info("\(target.name) is not connected, so it stays off until it is plugged in and turned on.")
                    return true
                }
                try turnOn(target, restore: true, dryRun: false, report: report)
                return true
            }
            if !found { return failures }
        } catch {
            let text = (error as? ToolError)?.message ?? "\(error)"
            // A failure before any record was picked (the lock, or reading the
            // state file) would repeat; report it once and stop.
            guard let current else { return failures + [text] }
            failures.append("\(current.name ?? "A display"): \(text)")
        }
    }
}
