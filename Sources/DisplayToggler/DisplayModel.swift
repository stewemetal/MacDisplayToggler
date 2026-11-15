import AppKit
import DispCtlCore
import Observation
import os

/// Runs display work one job at a time off the main thread: a change blocks
/// for seconds while WindowServer catches up, and the lock may wait for a
/// `dispctl` command to finish.
final class DisplayWorker: Sendable {
    private let queue = DispatchQueue(label: "DisplayToggler.displays")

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

@MainActor
@Observable
final class DisplayModel {
    private(set) var displays: [ExternalDisplay] = []
    /// Displays with a change in progress, mapped to the state they are going to.
    private(set) var pending: [ExternalDisplay.ID: Bool] = [:]
    /// The last failure, shown until the next change or until dismissed.
    var problem: String?
    /// What the core reported during the last change.
    private(set) var lastChange: [String] = []

    var anyOff: Bool { displays.contains { !$0.isOn } }

    /// True while a change is running or a display the app turned off is still off.
    var needsRestoreOnQuit: Bool {
        !pending.isEmpty || ((try? Store.loadState())?.disabled.contains { $0.origin == .app } ?? false)
    }

    @ObservationIgnored private let worker = DisplayWorker()
    @ObservationIgnored private var isRefreshing = false
    @ObservationIgnored private var refreshAgain = false
    @ObservationIgnored private var screenObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var stateWatcher: (any DispatchSourceFileSystemObject)?
    @ObservationIgnored private let log = Logger(subsystem: "local.dispctl.DisplayToggler", category: "displays")

    func start() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        watchStateFiles()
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
                } catch {
                    problem = message(for: error)
                }
            } while refreshAgain
            isRefreshing = false
        }
    }

    func setDisplay(_ display: ExternalDisplay, on: Bool) {
        guard pending[display.id] == nil, display.isOn != on else { return }
        pending[display.id] = on
        problem = nil
        let report = ReportLog()
        let query = display.query
        Task {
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
                problem = text
                log.error("Turning \(display.name, privacy: .public) \(on ? "on" : "off") failed: \(text, privacy: .public)")
            }
            lastChange = report.all
            pending[display.id] = nil
            refresh()
        }
    }

    /// Waits for any change in progress, then turns back on every display the
    /// app turned off. Returns a message per display that stayed off.
    func restoreForQuit() async -> [String] {
        let failures: [String]
        do {
            failures = try await worker.run { enableDisplaysTurnedOffByApp(report: .silent) }
        } catch {
            failures = [message(for: error)]
        }
        for failure in failures { log.error("Restore on quit failed: \(failure, privacy: .public)") }
        return failures
    }

    /// The CLI changes the state file without the app's help; watching its
    /// folder keeps the list current when no display event follows, such as
    /// when `dispctl on` clears an out-of-date record.
    private func watchStateFiles() {
        try? FileManager.default.createDirectory(at: Store.directory, withIntermediateDirectories: true)
        let descriptor = open(Store.directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        stateWatcher = source
    }
}
