import AppKit
import DispCtlCore
import SwiftUI

struct MenuContentView: View {
    let model: DisplayModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("External Displays")
                .font(.headline)
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 6)

            if let note = emptyNote {
                Text(note)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(model.displays) { display in
                        DisplayRow(display: display, pending: model.pending[display.id],
                                   isLocked: model.isQuitting, forget: forgetAction(for: display)) { on in
                            model.setDisplay(display, on: on)
                        }
                    }
                }
                .padding(.horizontal, 6)
            }

            if let problem = model.problem {
                ProblemBanner(text: problem) { model.dismissProblem() }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
            }

            if !model.lastChange.isEmpty {
                DisclosureGroup("Last change") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(model.lastChange.enumerated()), id: \.offset) { line in
                            Text(line.element)
                        }
                    }
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 2)
                }
                .font(.caption)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            }

            Divider()
                .padding(.vertical, 4)

            MenuButton(title: model.isQuitting ? "Quitting…" : "Quit Display Toggler", shortcut: "⌘Q") {
                requestQuit()
            }
            .keyboardShortcut("q")
            .disabled(model.isQuitting)
            .padding(.horizontal, 6)
            .padding(.bottom, 6)
        }
        .frame(width: 320)
        .onAppear { model.refresh() }
    }

    /// What to show instead of rows: nothing while there are rows, and no
    /// claim about the displays before the first list has loaded (a load
    /// failure shows in the problem banner).
    private var emptyNote: String? {
        guard model.displays.isEmpty else { return nil }
        if model.hasLoaded { return "No external display is connected." }
        return model.problem == nil ? "Looking for displays…" : nil
    }

    /// Only a display that is not detected, with a record to drop, can be forgotten.
    private func forgetAction(for display: ExternalDisplay) -> (@MainActor () -> Void)? {
        guard !display.isDetected, display.record != nil else { return nil }
        return {
            if confirmForget(display) { model.forgetDisplay(display) }
        }
    }
}

struct DisplayRow: View {
    let display: ExternalDisplay
    /// The change in progress, or nil when none is running.
    let pending: PendingChange?
    /// True while the app is quitting and takes no more changes.
    let isLocked: Bool
    /// Set for a display that is not detected and has a record to drop.
    let forget: (@MainActor () -> Void)?
    let setOn: @MainActor @Sendable (Bool) -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: display.isOn ? "display" : "rectangle.slash")
                .font(.system(size: 20))
                .foregroundStyle(display.isOn ? Color.accentColor : Color.secondary)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 1) {
                Text(display.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            if pending != nil {
                ProgressView()
                    .controlSize(.small)
            } else {
                if let forget {
                    Button("Forget…", action: forget)
                        .buttonStyle(.link)
                        .controlSize(.small)
                        .disabled(isLocked)
                        .help("Drop the saved record of this display, for a monitor that is unplugged for good.")
                }
                Toggle(display.name, isOn: Binding(get: { display.isOn }, set: setOn))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .disabled(isLocked || (display.isOn && !display.canTurnOff))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .help(display.isOn && !display.canTurnOff
              ? "This is the only active display, so turning it off would leave no screen."
              : "")
    }

    private var detail: String {
        switch pending {
        case .turningOn: return "Turning on…"
        case .turningOff: return "Turning off…"
        case .forgetting: return "Forgetting…"
        case nil: break
        }
        if display.isOn {
            var parts = ["\(Int(display.size.width)) × \(Int(display.size.height))"]
            if display.isMain { parts.append("main display") }
            if !display.canTurnOff { parts.append("only active display") }
            return parts.joined(separator: " · ")
        }
        if !display.isDetected { return "Not detected; it may be unplugged" }
        guard let record = display.record else { return "Off, but not turned off here or by dispctl" }
        let by = record.origin == .app ? "Display Toggler" : "dispctl"
        let when = Calendar.current.isDateInToday(record.disabledAt)
            ? record.disabledAt.formatted(date: .omitted, time: .shortened)
            : record.disabledAt.formatted(date: .abbreviated, time: .shortened)
        return "Off since \(when) · \(by)"
    }
}

/// Asks before dropping a record: if the monitor is in fact connected but
/// reports nothing while off, its row disappears and only the CLI can find it.
@MainActor
func confirmForget(_ display: ExternalDisplay) -> Bool {
    let command = "dispctl on id:\(display.displayID)"
    let alert = NSAlert()
    alert.messageText = "Forget \(display.name)?"
    let quit = display.record?.origin == .app ? ", and quitting Display Toggler no longer tries to turn it on" : ""
    alert.informativeText = "This drops its saved record, with the arrangement saved when it was turned off\(quit). "
        + "Use this for a monitor that is unplugged for good.\n\n"
        + "If it is still connected and dark, try `\(command)` in Terminal."
    // NSAlert binds Return to the first button and Escape to any button titled "Cancel".
    // A Cancel added first gets Escape instead of Return, which leaves Return on no
    // button (seen on macOS 27.0.1), so Forget comes first.
    alert.addButton(withTitle: "Forget")
    alert.addButton(withTitle: "Cancel")
    alert.addButton(withTitle: "Copy Command")
    NSApp.activate()
    switch alert.runModal() {
    case .alertFirstButtonReturn:
        return true
    case .alertThirdButtonReturn:
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        return false
    default:
        return false
    }
}

struct ProblemBanner: View {
    let text: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: dismiss) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Dismiss")
        }
        .padding(8)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// A full-width button that highlights on hover, like a menu item.
struct MenuButton: View {
    let title: String
    let shortcut: String
    let action: () -> Void
    // Spelled without @State: in the macOS 27 SDK that is a macro whose plugin
    // the Command Line Tools do not ship. SwiftUI finds State by its type.
    private let hovering = State(initialValue: false)
    private var isHovering: Bool { hovering.wrappedValue }

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Text(shortcut)
                    .foregroundStyle(isHovering ? Color.white.opacity(0.8) : Color.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .foregroundStyle(isHovering ? Color.white : Color.primary)
            .background(isHovering ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering.wrappedValue = $0 }
    }
}
