import CoreGraphics
import Foundation

/// One connected external display, on or off, as the menu bar app lists it.
package struct ExternalDisplay: Identifiable, Equatable, Sendable {
    /// Stays the same while the display is off, when macOS reports no UUID for it.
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
    /// How `disable` and `enable` address it: the same targets the CLI takes.
    package var query: TargetQuery
}

/// The external displays macOS reports now, on or off, with the record for
/// each one dispctl or the app turned off. The built-in display, unused
/// outputs and records for displays that are no longer connected are left out.
package func externalDisplays(snapshot: Snapshot, state: StateFile) -> [ExternalDisplay] {
    let records = placeRecords(state, in: snapshot).byDisplay
    let activeIDs = snapshot.active.map(\.id)
    return snapshot.displays.compactMap { display in
        let record = records[display.id]
        guard !display.isBuiltin, !display.isPlaceholder || record != nil else { return nil }
        let uuid = display.uuid ?? record?.uuid
        let query: TargetQuery = if let uuid {
            .uuid(uuid)
        } else if display.isIdentifiable {
            .hardware(vendor: display.vendor, model: display.model, serial: display.serial)
        } else {
            .id(display.id)
        }
        return ExternalDisplay(
            id: uuid ?? "\(display.hardware)@\(display.id)",
            displayID: display.id,
            name: display.name ?? record?.name ?? "Display \(display.id)",
            isOn: display.isActive,
            isMain: display.isMain,
            size: display.isActive ? display.bounds.size : .zero,
            record: record,
            canTurnOff: display.isActive && !otherActiveIDs(than: display.id, in: activeIDs).isEmpty,
            query: query)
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
/// Returns one message per display that could not be turned back on.
package func enableDisplaysTurnedOffByApp(report: Reporter) -> [String] {
    let records: [DisabledRecord]
    do {
        records = try Store.withLock { try Store.loadState().disabled.filter { $0.origin == .app } }
    } catch {
        return [(error as? ToolError)?.message ?? "\(error)"]
    }
    return records.compactMap { record in
        do {
            try enable(record.query, restore: true, dryRun: false, report: report)
            return nil
        } catch {
            return "\(record.name ?? "A display"): \((error as? ToolError)?.message ?? "\(error)")"
        }
    }
}
