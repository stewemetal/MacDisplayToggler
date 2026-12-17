// dispctl: soft-disconnect and reconnect an external display on macOS.
//
// The display work lives in DispCtlCore, which the Display Toggler menu bar
// app shares. This file parses arguments, prints, and handles signals.

import CoreGraphics
import DispCtlCore
import Foundation

func printError(_ text: String) {
    // The throwing variant, so a closed terminal cannot crash the process mid-revert.
    try? FileHandle.standardError.write(contentsOf: Data("dispctl: \(text)\n".utf8))
}

let console = Reporter(info: { print($0) }, warning: { printError("warning: \($0)") })

final class InterruptFlag: @unchecked Sendable {
    var signal: Int32 = 0
}

/// Routes Ctrl-C, terminal hang-up and SIGTERM to a flag, so an interrupted
/// `off --revert-after` re-enables the display instead of exiting. The flag is
/// read just before the disable and during the wait; SIGKILL cannot be caught.
func catchInterrupts() -> (InterruptFlag, [DispatchSourceSignal]) {
    let flag = InterruptFlag()
    let sources = [SIGINT, SIGTERM, SIGHUP].map { number in
        signal(number, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { flag.signal = number }
        source.resume()
        return source
    }
    return (flag, sources)
}

// MARK: - Commands

struct Arguments {
    var positional: [String] = []
    var flags: Set<String> = []
    var values: [String: String] = [:]

    init(_ argv: [String], flags allowedFlags: Set<String> = [], values allowedValues: Set<String> = []) throws {
        var index = 0
        while index < argv.count {
            let argument = argv[index]
            index += 1
            guard argument.hasPrefix("-"), argument.count > 1 else { positional.append(argument); continue }
            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let name = parts[0]
            if allowedFlags.contains(name), parts.count == 1 {
                flags.insert(name)
            } else if allowedValues.contains(name) {
                if parts.count == 2 {
                    values[name] = parts[1]
                } else if index < argv.count {
                    values[name] = argv[index]
                    index += 1
                } else {
                    throw ToolError("\(name) needs a value.", code: ExitCode.usage)
                }
            } else {
                throw ToolError("unknown option \(argument). Run `dispctl help`.", code: ExitCode.usage)
            }
        }
    }

    func target() throws -> TargetQuery {
        guard positional.count <= 1 else {
            throw ToolError("expected at most one target, got \(positional.count).", code: ExitCode.usage)
        }
        return try TargetQuery(positional.first)
    }
}

func yesNo(_ value: Bool) -> String { value ? "yes" : "no" }

let localTime: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter
}()

func tildePath(_ url: URL) -> String {
    url.path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
}

func list(_ argv: [String]) throws {
    let arguments = try Arguments(argv, flags: ["--all"])
    guard arguments.positional.isEmpty else { throw ToolError("list takes no target.", code: ExitCode.usage) }
    // Under the lock, so a change in progress is never shown half done.
    let (state, config, snapshot) = try Store.withLock {
        let state = try Store.loadState()
        return (state, try Store.loadConfig(), try Snapshot.take(including: state.disabled.map(\.displayID)))
    }

    var defaultID: CGDirectDisplayID?
    var defaultProblem: String?
    if let target = config.defaultTarget {
        do {
            defaultID = try locate(target.identity, record: state.record(for: target.identity), snapshot: snapshot,
                                   describing: "the default display").id
        } catch let error as ToolError {
            defaultProblem = error.message
        }
    }

    let (recordFor, unplaced) = placeRecords(state, in: snapshot)
    var rows: [[String]] = [["ID", "NAME", "UUID", "VENDOR:MODEL:SERIAL", "KIND", "ACTIVE", "ONLINE", "MAIN", "DISPCTL"]]
    var hidden = 0
    for display in snapshot.displays {
        let saved = recordFor[display.id]
        if display.isPlaceholder && saved == nil && !arguments.flags.contains("--all") {
            hidden += 1
            continue
        }
        let dispctlState = saved.map { record in
            display.isActive ? (record.restorePending ? "restore pending" : "stale record") : "disabled"
        } ?? "-"
        let name = display.name ?? saved?.name.map { "\($0) (saved)" }
            ?? (display.isBuiltin ? "Built-in display" : display.isPlaceholder ? "(unused output)" : "(unknown)")
        let uuid = display.uuid ?? saved?.uuid.map { "\($0) (saved)" } ?? "-"
        rows.append([
            (display.id == defaultID ? "*" : "") + "\(display.id)", name, uuid, display.hardware,
            display.isBuiltin ? "built-in" : display.isPlaceholder ? "-" : "external", yesNo(display.isActive),
            yesNo(display.isOnline), yesNo(display.isMain), dispctlState,
        ])
    }
    for saved in unplaced {
        rows.append([
            "\(saved.displayID) (saved)", (saved.name ?? "(unknown)") + " (saved)", saved.uuid ?? "-",
            "\(saved.vendor):\(saved.model):\(saved.serial)", "external", "no", "no", "no", "disabled, not matched",
        ])
    }
    let widths = rows[0].indices.map { column in rows.map { $0[column].count }.max() ?? 0 }
    for row in rows {
        print(row.enumerated().map { $0.element.padding(toLength: widths[$0.offset], withPad: " ", startingAt: 0) }
            .joined(separator: "  ").trimmingCharacters(in: .whitespaces))
    }
    print("")
    if let target = config.defaultTarget {
        print("Default display: \(target.name ?? target.identity.uuid ?? "?") "
            + "(\(defaultProblem == nil ? "marked *" : "not matched")); set in \(tildePath(Store.configURL)).")
        if let defaultProblem { print("  \(defaultProblem)") }
    } else {
        print("No default display set; run `dispctl set-default <target>`.")
    }
    if hidden > 0 { print("\(hidden) unused display output ID(s) hidden; show them with --all.") }
    let configure = PrivateAPI.configureDisplayEnabled()?.symbol ?? "SLSConfigureDisplayEnabled MISSING"
    let skyLight = snapshot.skyLightListAvailable ? "SLSGetDisplayList" : "SLSGetDisplayList unavailable"
    print("Private calls: \(configure), \(skyLight).")
}

func status(_ argv: [String]) throws {
    let arguments = try Arguments(argv)
    // Under the lock, so a change in progress is never shown half done.
    let (target, snapshot) = try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        return (try resolve(arguments.target(), snapshot: snapshot, state: state, config: try Store.loadConfig()),
                snapshot)
    }
    let display = target.display
    let active = display?.isActive ?? false
    let summary: String
    switch (active, target.record) {
    case (true, nil):
        summary = "on"
    case (true, .some(let record)):
        summary = record.restorePending
            ? "on (restoring its saved arrangement failed; `dispctl on` retries)"
            : "on (dispctl has an out-of-date record for it; `dispctl on` clears it)"
    case (false, .some(let record)):
        let by = record.origin == .app ? "Display Toggler" : "dispctl"
        summary = "off (disabled by \(by) at \(localTime.string(from: record.disabledAt)))"
    case (false, nil):
        summary = "off (not active; dispctl did not disable it)"
    }
    let uuid = display?.uuid ?? target.record?.uuid.map { "\($0) (saved; macOS reports none now)" } ?? "-"
    let hardware = display.flatMap { $0.isIdentifiable ? $0.hardware : nil }
        ?? target.record.map { "\($0.vendor):\($0.model):\($0.serial) (saved)" } ?? "-"
    print("name: \(target.name)")
    print("state: \(summary)")
    print("id: \(target.id.map(String.init) ?? "-")")
    print("uuid: \(uuid)")
    print("vendor:model:serial: \(hardware)")
    print("active: \(yesNo(active))")
    print("online: \(yesNo(display?.isOnline ?? false))")
    print("main: \(yesNo(display?.isMain ?? false))")
    print("listed by SkyLight: \(snapshot.skyLightListAvailable ? yesNo(display?.isListedBySkyLight ?? false) : "unknown")")
}

func off(_ argv: [String]) throws {
    let arguments = try Arguments(argv, flags: ["--dry-run"], values: ["--revert-after"])
    let dryRun = arguments.flags.contains("--dry-run")
    var revertAfter: Int?
    if let text = arguments.values["--revert-after"] {
        guard let seconds = Int(text), (1...3600).contains(seconds) else {
            throw ToolError("--revert-after takes a whole number of seconds from 1 to 3600.", code: ExitCode.usage)
        }
        revertAfter = seconds
    }
    let query = try arguments.target()
    // Installed before the change, so a signal that arrives during the disable is not lost.
    let interrupts = revertAfter == nil ? nil : catchInterrupts()
    let interrupted = { (interrupts?.0.signal ?? 0) != 0 }
    let record = try disable(query, origin: .cli, dryRun: dryRun, report: console, interrupted: interrupted)
    guard let record, let revertAfter, let (flag, sources) = interrupts else {
        if let record { print("Run `\(record.undoCommand)` to bring it back.") }
        return
    }
    print("Re-enabling in \(revertAfter) s; Ctrl-C re-enables now.")
    // The signals stay ignored until the process exits, so a second Ctrl-C or
    // hang-up cannot stop the re-enable halfway.
    withExtendedLifetime(sources) {
        _ = waitUntil(timeout: TimeInterval(revertAfter)) { flag.signal != 0 }
    }
    if flag.signal != 0 { print("Interrupted; re-enabling now.") }
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: [record.displayID])
        let current = state.record(for: record.identity)
        let target = try locate(record.identity, record: current ?? record, snapshot: snapshot,
                                describing: record.name ?? "the display")
        if let display = target.display, display.isActive {
            // state.json keeps whole seconds, so compare the timestamps loosely.
            guard let current, abs(current.disabledAt.timeIntervalSince(record.disabledAt)) < 1 else {
                // Another `dispctl on` handled the display during the wait; leave its result alone.
                print("\(target.name) is already on; nothing to revert.")
                return
            }
            print("\(target.name) came back on its own during the wait.")
            try finishRestore(current, display: display, restore: true, report: console)
            return
        }
        try turnOn(target, snapshot: snapshot, restore: true, dryRun: false, report: console)
    }
}

func on(_ argv: [String]) throws {
    let arguments = try Arguments(argv, flags: ["--dry-run", "--no-restore"])
    try enable(arguments.target(), restore: !arguments.flags.contains("--no-restore"),
               dryRun: arguments.flags.contains("--dry-run"), report: console)
}

func toggle(_ argv: [String]) throws {
    let arguments = try Arguments(argv, flags: ["--dry-run"])
    let query = try arguments.target()
    let dryRun = arguments.flags.contains("--dry-run")
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: idsToLookUp(for: query, state: state))
        let target = try resolve(query, snapshot: snapshot, state: state, config: try Store.loadConfig())
        if target.display?.isActive == true {
            if let record = try turnOff(target, snapshot: snapshot, dryRun: dryRun, origin: .cli, report: console) {
                reportDisabled(target, record, report: console)
            }
        } else {
            try turnOn(target, snapshot: snapshot, restore: true, dryRun: dryRun, report: console)
        }
    }
}

func forgetCommand(_ argv: [String]) throws {
    let arguments = try Arguments(argv, flags: ["--dry-run"])
    try forget(arguments.target(), dryRun: arguments.flags.contains("--dry-run"), report: console)
}

func setDefault(_ argv: [String]) throws {
    let arguments = try Arguments(argv)
    guard arguments.positional.count == 1 else {
        throw ToolError("set-default needs exactly one target; see `dispctl list`.", code: ExitCode.usage)
    }
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        let target = try resolve(arguments.target(), snapshot: snapshot, state: state, config: ConfigFile())
        if target.display?.isBuiltin == true {
            throw ToolError("the built-in display cannot be the default: dispctl never disables it.",
                            code: ExitCode.refused)
        }
        guard var identity = target.identity, identity.isUsable else { throw notFound(arguments.positional[0]) }
        if identity.uuid == nil { identity.uuid = target.record?.uuid }
        var config = try Store.loadConfig()
        config.defaultTarget = DefaultTarget(identity: identity, name: target.name)
        try Store.saveConfig(config)
        print("Default display: \(target.name), UUID \(identity.uuid ?? "unknown"), "
            + "vendor:model:serial \(identity.vendor):\(identity.model):\(identity.serial).")
        print("Saved in \(tildePath(Store.configURL)).")
    }
}

let usage = """
    dispctl \(version): soft-disconnect and reconnect an external display.

    Usage:
      dispctl list [--all]            Show every display macOS knows about.
      dispctl status [target]         Show whether the target display is on or off.
      dispctl off [target] [--revert-after <seconds>] [--dry-run]
                                      Disable the display as if its cable were unplugged.
      dispctl on [target] [--no-restore] [--dry-run]
                                      Re-enable the display and restore the saved arrangement.
      dispctl toggle [target] [--dry-run]
                                      Turn the display off if it is on, on if it is off.
      dispctl forget [target] [--dry-run]
                                      Drop the saved record of a display that is gone for good.
      dispctl set-default <target>    Use <target> when a command gets no target.

    Targets:
      (none)            the display chosen with set-default; without one, the
                        single display dispctl has disabled
      4, id:4           a display ID (IDs can change across replug and restart)
      uuid:<UUID>       a display UUID; a bare UUID also works
      4321:8765[:0]    vendor:model[:serial], as list prints them
      name:<text>       part of the display name, any case; bare text also works

    Exit status: 0 done, 1 failed, 2 usage error, 3 refused for safety, 4 display or saved record not found.
    """

@main
struct DispCtl {
    static func main() {
        let argv = Array(CommandLine.arguments.dropFirst())
        if argv.contains(where: { $0 == "-h" || $0 == "--help" }) {
            print(usage)
            return
        }
        let command = argv.first ?? "help"
        let rest = Array(argv.dropFirst())
        do {
            switch command {
            case "list": try list(rest)
            case "status": try status(rest)
            case "off": try off(rest)
            case "on": try on(rest)
            case "toggle": try toggle(rest)
            case "forget": try forgetCommand(rest)
            case "set-default": try setDefault(rest)
            case "help": print(usage)
            case "version", "--version": print("dispctl \(version)")
            default: throw ToolError("unknown command '\(command)'. Run `dispctl help`.", code: ExitCode.usage)
            }
        } catch let error as ToolError {
            printError(error.message)
            exit(error.code)
        } catch {
            printError("\(error)")
            exit(ExitCode.failure)
        }
    }
}
