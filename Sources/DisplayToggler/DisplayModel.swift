import AppKit
import DispCtlCore
import Observation
import os

/// Runs display work one job at a time off the main thread: a change blocks
/// for seconds while WindowServer catches up, and the lock may wait for a
/// `dispctl` command to finish.
final class DisplayWorker: Sendable {
    private let queue = DispatchQueue(label: "DisplayToggler.displays")

    /// Main-actor isolated so a job reaches the queue before the caller
    /// suspends, in the order the model submits them. A nonisolated async
    /// function would first hop to the global executor, where two
    /// submissions can swap places.
    @MainActor
    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }
}

/// Collects what the core reports during one change.
final class ReportLog: Sendable {
    private let lines = OSAllocatedUnfairLock(initialState: [String]())

    var all: [String] { lines.withLock { $0 } }

    var reporter: Reporter {
        Reporter(info: { line in self.lines.withLock { $0.append(line) } },
                 warning: { line in self.lines.withLock { $0.append("Warning: \(line)") } })
    }
}

func message(for error: any Error) -> String {
    (error as? ToolError)?.message ?? error.localizedDescription
}

/// A change in progress on one row.
enum PendingChange {
    case turningOn, turningOff, forgetting
}

@MainActor
@Observable
final class DisplayModel {
    private(set) var displays: [ExternalDisplay] = []
    /// False until the first list has loaded, so the menu does not say there
    /// is no display before it knows.
    private(set) var hasLoaded = false
    /// Displays with a change in progress, mapped to what the change does.
    private(set) var pending: [ExternalDisplay.ID: PendingChange] = [:]
    /// Set once a quit has started; the switches take no more changes.
    private(set) var isQuitting = false
    /// The last failure, shown until the next change or until dismissed; a
    /// failed refresh's error also goes once a refresh succeeds.
    private(set) var problem: String?
    /// What the core reported during the last change.
    private(set) var lastChange: [String] = []

    var anyOff: Bool { displays.contains { !$0.isOn } }

    @ObservationIgnored private let worker = DisplayWorker()
    /// The most recent change; each change waits for the one before it, so
    /// awaiting this one waits for all of them.
    @ObservationIgnored private var latestChange: Task<Void, Never>?
    @ObservationIgnored private var isRefreshing = false
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var screenObserver: (any NSObjectProtocol)?
    /// The CLI, or a hand edit, changes the state file without the app's
    /// help; watching it keeps the list current when no display event
    /// follows, such as when `dispctl on` clears an out-of-date record.
    @ObservationIgnored private var stateWatcher: StateWatcher?
    @ObservationIgnored private var stateReload: Task<Void, Never>?
    /// True while the banner shows a failed refresh's error, which the next
    /// successful refresh clears, as after a broken state file is fixed.
    /// Set only through `setProblem(_:fromRefresh:)`.
    @ObservationIgnored private var problemIsFromRefresh = false
    @ObservationIgnored private let log = Logger(subsystem: "local.dispctl.DisplayToggler", category: "displays")

    func start() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        stateWatcher = StateWatcher(notify: .main) { [weak self] in
            MainActor.assumeIsolated { self?.stateFileChanged() }
        }
        refresh()
    }

    /// Re-reads the displays. A call that comes in while one runs queues one more pass.
    func refresh() {
        guard !isRefreshing else {
            refreshAgain = true
            return
        }
        isRefreshing = true
        Task {
            repeat {
                refreshAgain = false
                do {
                    displays = try await worker.run(loadExternalDisplays)
                    hasLoaded = true
                    if problemIsFromRefresh { setProblem(nil) }
                } catch {
                    setProblem(message(for: error), fromRefresh: true)
                }
            } while refreshAgain
            isRefreshing = false
        }
    }

    func setDisplay(_ display: ExternalDisplay, on: Bool) {
        guard !isQuitting, pending[display.id] == nil, display.isOn != on else { return }
        pending[display.id] = on ? .turningOn : .turningOff
        setProblem(nil)
        let report = ReportLog()
        let query = display.query
        let previous = latestChange
        latestChange = Task {
            await previous?.value
            var failure: String?
            do {
                try await worker.run {
                    if on {
                        try enable(query, restore: true, dryRun: false, report: report.reporter)
                    } else {
                        _ = try disable(query, origin: .app, dryRun: false, report: report.reporter)
                    }
                }
            } catch {
                let text = message(for: error)
                failure = text
                let change = "\(display.name) \(on ? "on" : "off")"
                log.error("Turning \(change, privacy: .public) failed: \(text, privacy: .public)")
            }
            // Load the new state before releasing the switch, so it does not
            // show its old position in between. If that load fails, try again
            // through refresh(), which reports its own error if it fails too.
            if let reloaded = try? await worker.run(loadExternalDisplays) {
                displays = reloaded
            } else {
                refresh()
            }
            if let failure { setProblem(failure) }
            lastChange = report.all
            pending[display.id] = nil
        }
    }

    /// Drops the record of a display the user confirmed is gone for good, so
    /// quitting stops trying to turn it back on. Runs after any change
    /// already started, like a switch flip.
    func forgetDisplay(_ display: ExternalDisplay) {
        guard !isQuitting, pending[display.id] == nil, let record = display.record else { return }
        pending[display.id] = .forgetting
        setProblem(nil)
        let report = ReportLog()
        let previous = latestChange
        latestChange = Task {
            await previous?.value
            var failure: String?
            do {
                try await worker.run { try forgetRecord(record, report: report.reporter) }
            } catch {
                let text = message(for: error)
                failure = text
                log.error("Forgetting \(display.name, privacy: .public) failed: \(text, privacy: .public)")
            }
            if let reloaded = try? await worker.run(loadExternalDisplays) {
                displays = reloaded
            } else {
                refresh()
            }
            if let failure { setProblem(failure) }
            lastChange = report.all
            pending[display.id] = nil
        }
    }

    /// Stops the switches taking changes. Called as the quit starts, before
    /// anything is awaited, so no change can slip in behind the restore.
    func beginQuit() {
        isQuitting = true
    }

    /// Waits for changes already started, then turns back on every display
    /// the app turned off. Returns a message per display that stayed off, or
    /// for a state file that could not be read.
    func restoreForQuit() async -> [String] {
        await latestChange?.value
        let log = log
        let report = Reporter(info: { log.notice("Restore on quit: \($0, privacy: .public)") },
                              warning: { log.warning("Restore on quit: \($0, privacy: .public)") })
        let failures: [String]
        do {
            failures = try await worker.run { enableDisplaysTurnedOffByApp(report: report) }
        } catch {
            failures = [message(for: error)]
        }
        for failure in failures { log.error("Restore on quit failed: \(failure, privacy: .public)") }
        return failures
    }

    /// Hides the problem banner; before the first list has loaded, also tries
    /// loading again, so the menu is not left waiting on nothing.
    func dismissProblem() {
        setProblem(nil)
        if !hasLoaded { refresh() }
    }

    /// For when the user cancels a quit that could not turn everything back on.
    func cancelQuit() {
        isQuitting = false
        refresh()
    }

    /// Sets the banner; nil hides it.
    private func setProblem(_ text: String?, fromRefresh: Bool = false) {
        problem = text
        problemIsFromRefresh = fromRefresh && text != nil
    }

    /// Reloads 200 ms after the first change of a burst, so the usual save
    /// that truncates and then writes is read once it is done, and a stream
    /// of changes cannot hold the reload off. A change after the reload
    /// starts schedules another. A read between the steps of a slower edit
    /// can fail and show a banner, which the next successful refresh clears.
    private func stateFileChanged() {
        guard stateReload == nil else { return }
        stateReload = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            self?.stateReload = nil
            self?.refresh()
        }
    }
}
