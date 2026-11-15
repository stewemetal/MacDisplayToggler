// Display Toggler: a menu bar app that turns external displays off and on the
// way `dispctl` does, sharing its core, state file and lock.

import AppKit
import SwiftUI

@main
struct DisplayTogglerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: appDelegate.model)
        } label: {
            MenuBarIcon(model: appDelegate.model)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuBarIcon: View {
    let model: DisplayModel

    var body: some View {
        Image(systemName: model.anyOff ? "rectangle.slash" : "display")
            .accessibilityLabel(model.anyOff ? "Display Toggler, a display is off" : "Display Toggler")
    }
}

/// Asks AppKit to quit from a run loop timer, never from inside a main-queue
/// block. The quit is deferred (`.terminateLater`), so `terminate(_:)` spins a
/// nested run loop until the restore replies; inside a main-queue block that
/// loop cannot run the main-actor task that restores and replies, and the
/// quit hangs (seen with SIGTERM, whose handler runs on the main queue).
/// Two requests before the timer fires (a double click, two SIGTERMs) make one.
@MainActor
func requestQuit() {
    NSObject.cancelPreviousPerformRequests(withTarget: NSApp as Any,
                                           selector: #selector(NSApplication.terminate(_:)), object: nil)
    NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = DisplayModel()
    private var terminationSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `kill` sends SIGTERM, which would otherwise end the app without
        // turning its displays back on; route it through a normal quit.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                // One quit at a time: a second SIGTERM during the restore is ignored.
                guard self?.model.isQuitting == false else { return }
                requestQuit()
            }
        }
        source.resume()
        terminationSource = source
        model.start()
    }

    /// Turns back on the displays the app turned off before letting it quit.
    /// Always deferred: whether there is anything to restore is read from the
    /// state file under the lock, on the worker.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.beginQuit()
        Task {
            let failures = await model.restoreForQuit()
            let quit = failures.isEmpty || confirmQuit(despite: failures)
            if !quit { model.cancelQuit() }
            sender.reply(toApplicationShouldTerminate: quit)
        }
        return .terminateLater
    }

    private func confirmQuit(despite failures: [String]) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Display Toggler could not finish turning its displays back on."
        // Core messages start lowercase, written to follow "dispctl: ".
        let lines = failures.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        alert.informativeText = lines.joined(separator: "\n\n")
            + "\n\nIf you quit and a display stays dark, run `dispctl on` in Terminal, or log out and back in."
        alert.addButton(withTitle: "Don't Quit")
        alert.addButton(withTitle: "Quit Anyway")
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }
}
