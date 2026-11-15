// dispctl: soft-disconnect and reconnect an external display on macOS.
//
// macOS has no public API for disabling a display. dispctl calls the private
// SkyLight function SLSConfigureDisplayEnabled (CoreGraphics re-exports it as
// CGSConfigureDisplayEnabled) inside a public CGBeginDisplayConfiguration /
// CGCompleteDisplayConfiguration transaction. The symbol is resolved at run
// time, so a macOS release that removes it makes dispctl fail with a message
// instead of crashing at launch.

import AppKit
import ColorSync  // declares CGDisplayCreateUUIDFromDisplayID
import CoreGraphics
import Foundation

let version = "0.2.0"

// MARK: - Errors and output

enum ExitCode {
    static let failure: Int32 = 1
    static let usage: Int32 = 2
    static let refused: Int32 = 3
    static let notFound: Int32 = 4
}

struct ToolError: Error {
    let message: String
    let code: Int32

    init(_ message: String, code: Int32 = ExitCode.failure) {
        self.message = message
        self.code = code
    }
}

func printError(_ text: String) {
    // The throwing variant, so a closed terminal cannot crash the process mid-revert.
    try? FileHandle.standardError.write(contentsOf: Data("dispctl: \(text)\n".utf8))
}

func describe(_ error: CGError) -> String {
    let name: String? = switch error {
    case .failure: "failure"
    case .illegalArgument: "illegalArgument"
    case .invalidConnection: "invalidConnection"
    case .invalidContext: "invalidContext"
    case .cannotComplete: "cannotComplete"
    case .notImplemented: "notImplemented"
    case .rangeCheck: "rangeCheck"
    case .typeCheck: "typeCheck"
    case .invalidOperation: "invalidOperation"
    case .noneAvailable: "noneAvailable"
    default: nil
    }
    return "CGError \(error.rawValue)" + (name.map { " (\($0))" } ?? "")
}

let macOSVersion: String = {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
}()

// MARK: - Private API

enum PrivateAPI {
    typealias ConfigureDisplayEnabled =
        @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    typealias GetDisplayList =
        @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError

    static let skyLight = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    static let coreGraphics = "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"

    private static func lookup(_ candidates: [(library: String, symbol: String)]) -> (UnsafeMutableRawPointer, String)? {
        for candidate in candidates {
            guard let handle = dlopen(candidate.library, RTLD_NOW | RTLD_LOCAL),
                  let pointer = dlsym(handle, candidate.symbol) else { continue }
            return (pointer, candidate.symbol)
        }
        return nil
    }

    static func configureDisplayEnabled() -> (function: ConfigureDisplayEnabled, symbol: String)? {
        lookup([(skyLight, "SLSConfigureDisplayEnabled"), (coreGraphics, "CGSConfigureDisplayEnabled")])
            .map { (unsafeBitCast($0.0, to: ConfigureDisplayEnabled.self), $0.1) }
    }

    /// Lists every display ID SkyLight tracks, including ones the public
    /// online and active lists leave out.
    static func getDisplayList() -> GetDisplayList? {
        lookup([(skyLight, "SLSGetDisplayList"), (coreGraphics, "CGSGetDisplayList")])
            .map { unsafeBitCast($0.0, to: GetDisplayList.self) }
    }

    static func requireConfigureDisplayEnabled() throws -> (function: ConfigureDisplayEnabled, symbol: String) {
        guard let found = configureDisplayEnabled() else {
            throw ToolError(
                "the private call SLSConfigureDisplayEnabled is missing from SkyLight and CoreGraphics; "
                    + "macOS \(macOSVersion) may have removed it, so dispctl cannot disable or enable displays here.")
        }
        return found
    }
}

// MARK: - Displays

typealias DisplayListFunction =
    (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError

/// Throws when the call fails, so a failed query is never mistaken for "no displays".
func displayIDs(_ name: String, _ list: DisplayListFunction) throws -> [CGDirectDisplayID] {
    var buffer = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: 64)
    var count: UInt32 = 0
    let error = list(UInt32(buffer.count), &buffer, &count)
    guard error == .success else { throw ToolError("\(name) failed: \(describe(error))") }
    return Array(buffer.prefix(Int(min(count, UInt32(buffer.count)))))
}

func activeDisplayIDs() throws -> [CGDirectDisplayID] {
    try displayIDs("CGGetActiveDisplayList", CGGetActiveDisplayList)
}

/// For polling: false when the display is active or the query failed.
func isInactive(_ id: CGDirectDisplayID) -> Bool {
    (try? activeDisplayIDs()).map { !$0.contains(id) } ?? false
}

/// nil when macOS cannot produce one, which is the case for an offline display.
func displayUUID(_ id: CGDirectDisplayID) -> String? {
    guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
    return CFUUIDCreateString(nil, uuid) as String
}

func screenNames() -> [CGDirectDisplayID: String] {
    MainActor.assumeIsolated {
        var names: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                names[number.uint32Value] = screen.localizedName
            }
        }
        return names
    }
}

struct Display {
    let id: CGDirectDisplayID
    let uuid: String?
    let vendor: UInt32
    let model: UInt32
    let serial: UInt32
    let isBuiltin: Bool
    let isOnline: Bool
    let isActive: Bool
    let isMain: Bool
    let isListedBySkyLight: Bool
    let bounds: CGRect
    let name: String?

    var hardware: String { "\(vendor):\(model):\(serial)" }

    /// False when the entry carries nothing that identifies a monitor, as for
    /// an unused output or, possibly, a disabled display.
    var isIdentifiable: Bool { identity.isUsable }

    /// SkyLight also lists IDs for display outputs with nothing attached: no
    /// EDID data, no UUID, never online.
    var isPlaceholder: Bool { !isBuiltin && !isOnline && !isIdentifiable }

    var identity: Identity { Identity(uuid: uuid, vendor: vendor, model: model, serial: serial) }
}

struct Snapshot {
    let displays: [Display]
    /// False when SLSGetDisplayList is missing or failed; the list then holds
    /// only what the public calls report.
    let skyLightListAvailable: Bool

    static func take(including extraIDs: [CGDirectDisplayID] = []) throws -> Snapshot {
        let active = try activeDisplayIDs()
        let online = try displayIDs("CGGetOnlineDisplayList", CGGetOnlineDisplayList)
        let skyLight = PrivateAPI.getDisplayList().flatMap { try? displayIDs("SLSGetDisplayList", $0) }
        var ordered: [CGDirectDisplayID] = []
        for id in active + online + (skyLight ?? []) + extraIDs where id != kCGNullDirectDisplay && !ordered.contains(id) {
            ordered.append(id)
        }
        let names = screenNames()
        let main = CGMainDisplayID()
        let displays = ordered.map { id in
            Display(
                id: id,
                uuid: displayUUID(id),
                vendor: CGDisplayVendorNumber(id),
                model: CGDisplayModelNumber(id),
                serial: CGDisplaySerialNumber(id),
                isBuiltin: CGDisplayIsBuiltin(id) != 0,
                isOnline: online.contains(id),
                isActive: active.contains(id),
                isMain: active.contains(id) && id == main,
                isListedBySkyLight: skyLight?.contains(id) ?? false,
                bounds: CGDisplayBounds(id),
                name: names[id])
        }
        return Snapshot(displays: displays, skyLightListAvailable: skyLight != nil)
    }

    func display(_ id: CGDirectDisplayID) -> Display? { displays.first { $0.id == id } }
    var active: [Display] { displays.filter(\.isActive) }
    var main: Display? { displays.first(where: \.isMain) }
}

func describeMain(_ snapshot: Snapshot?) -> String? {
    guard let main = snapshot?.main else { return nil }
    return "Main display: \(main.name ?? "display \(main.id)") (ID \(main.id))."
}

// MARK: - Identity

struct Identity: Codable {
    var uuid: String?
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32

    /// False when there is nothing to match on.
    var isUsable: Bool { uuid != nil || vendor != 0 || model != 0 }

    /// The one rule for "same monitor", used everywhere: when both sides have a
    /// UUID, the UUIDs decide. Otherwise vendor/model/serial decide, where a
    /// serial of 0 (the monitor reports none) matches any serial.
    private func sameMonitor(uuid other: String?, vendor: UInt32, model: UInt32, serial: UInt32) -> Bool {
        if let uuid, let other { return uuid.caseInsensitiveCompare(other) == .orderedSame }
        guard self.vendor != 0 || self.model != 0 else { return false }
        return vendor == self.vendor && model == self.model
            && (self.serial == 0 || serial == 0 || serial == self.serial)
    }

    func accepts(_ display: Display) -> Bool {
        sameMonitor(uuid: display.uuid, vendor: display.vendor, model: display.model, serial: display.serial)
    }

    func matches(_ record: DisabledRecord) -> Bool {
        sameMonitor(uuid: record.uuid, vendor: record.vendor, model: record.model, serial: record.serial)
    }

    /// Displays this identity accepts. Exact UUID matches win over displays
    /// accepted on vendor/model/serial because they report no UUID.
    func candidates(in displays: [Display]) -> [Display] {
        let accepted = displays.filter(accepts)
        let exact = accepted.filter { $0.uuid != nil && uuid != nil }
        return exact.isEmpty ? accepted : exact
    }
}

// MARK: - Saved state and configuration

struct SavedMode: Codable {
    var width: Int
    var height: Int
    var pixelWidth: Int
    var pixelHeight: Int
    var refreshRate: Double
    /// Kept for diagnosis only; it may differ between connections for the same mode.
    var ioDisplayModeID: Int32

    init(_ mode: CGDisplayMode) {
        width = mode.width
        height = mode.height
        pixelWidth = mode.pixelWidth
        pixelHeight = mode.pixelHeight
        refreshRate = mode.refreshRate
        ioDisplayModeID = mode.ioDisplayModeID
    }

    func matches(_ mode: CGDisplayMode) -> Bool {
        mode.width == width && mode.height == height && mode.pixelWidth == pixelWidth
            && mode.pixelHeight == pixelHeight && abs(mode.refreshRate - refreshRate) < 0.5
    }

    var summary: String {
        let pixels = pixelWidth == width ? "" : " (\(pixelWidth)x\(pixelHeight) px)"
        return "\(width)x\(height)\(pixels) @ \(Int(refreshRate.rounded())) Hz"
    }
}

struct SavedPlacement: Codable {
    var displayID: UInt32
    var uuid: String?
    var name: String?
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

/// What `on` needs to find and restore a display after dispctl disabled it.
struct DisabledRecord: Codable {
    var displayID: UInt32
    var uuid: String?
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32
    var name: String?
    var disabledAt: Date
    var mode: SavedMode?
    /// Every active display at the time, so `on` can put the arrangement back.
    /// That also restores the main display, which macOS defines as the one at (0, 0).
    var layout: [SavedPlacement]
    /// True when `on` brought the display back but restoring the arrangement
    /// failed. A record for an active display without this flag is stale: the
    /// display came back some other way, such as a replug or restart.
    var restorePending: Bool

    var identity: Identity { Identity(uuid: uuid, vendor: vendor, model: model, serial: serial) }
    var undoCommand: String { "dispctl on " + (uuid.map { "uuid:\($0)" } ?? "id:\(displayID)") }
}

extension DisabledRecord {
    init(display: Display, snapshot: Snapshot) {
        self.init(
            displayID: display.id,
            uuid: display.uuid,
            vendor: display.vendor,
            model: display.model,
            serial: display.serial,
            name: display.name,
            disabledAt: Date(),
            mode: CGDisplayCopyDisplayMode(display.id).map(SavedMode.init),
            layout: snapshot.active.map {
                SavedPlacement(displayID: $0.id, uuid: $0.uuid, name: $0.name, x: $0.bounds.origin.x,
                               y: $0.bounds.origin.y, width: $0.bounds.width, height: $0.bounds.height)
            },
            restorePending: false)
    }
}

struct StateFile: Codable {
    var disabled: [DisabledRecord] = []

    func record(for identity: Identity) -> DisabledRecord? { disabled.first(where: identity.matches) }
}

struct DefaultTarget: Codable {
    var identity: Identity
    var name: String?
}

struct ConfigFile: Codable {
    var defaultTarget: DefaultTarget?
}

enum Store {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/dispctl", directoryHint: .isDirectory)
    }
    static var stateURL: URL { directory.appending(path: "state.json") }
    static var configURL: URL { directory.appending(path: "config.json") }
    static var lockURL: URL { directory.appending(path: "lock") }

    private static func load<T: Decodable>(_ url: URL, default value: T) throws -> T {
        guard FileManager.default.fileExists(atPath: url.path) else { return value }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(T.self, from: Data(contentsOf: url))
        } catch {
            throw ToolError("cannot read \(url.path): \(error.localizedDescription) Fix or delete the file.")
        }
    }

    private static func save<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder.encode(value).write(to: url, options: .atomic)
        } catch {
            throw ToolError("cannot write \(url.path): \(error.localizedDescription)")
        }
    }

    static func loadState() throws -> StateFile { try load(stateURL, default: StateFile()) }
    static func saveState(_ state: StateFile) throws { try save(state, to: stateURL) }
    static func loadConfig() throws -> ConfigFile { try load(configURL, default: ConfigFile()) }
    static func saveConfig(_ config: ConfigFile) throws { try save(config, to: configURL) }

    static func replaceRecord(with record: DisabledRecord) throws {
        var state = try loadState()
        state.disabled.removeAll { record.identity.matches($0) || $0.displayID == record.displayID }
        state.disabled.append(record)
        try saveState(state)
    }

    static func removeRecord(_ record: DisabledRecord) throws {
        var state = try loadState()
        state.disabled.removeAll { record.identity.matches($0) && $0.displayID == record.displayID }
        try saveState(state)
    }

    /// For failure paths: removes the record and returns text to append to the
    /// main error if that failed, so the original error is not replaced.
    static func removeRecordNoting(_ record: DisabledRecord) -> String {
        do {
            try removeRecord(record)
            return ""
        } catch let error as ToolError {
            return " Also, \(error.message)"
        } catch {
            return " Also, \(error)"
        }
    }

    /// Serialises commands that change displays or files, so two quick hotkey
    /// presses run one after the other. Waits up to 15 s for another dispctl.
    static func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { throw ToolError("cannot open lock file \(lockURL.path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        let deadline = Date().addingTimeInterval(15)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, Date() < deadline else {
                throw ToolError("another dispctl command is still running; try again when it finishes.")
            }
            usleep(100_000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

// MARK: - Targets

enum TargetQuery {
    case configured
    case id(CGDirectDisplayID)
    case uuid(String)
    case hardware(vendor: UInt32, model: UInt32, serial: UInt32)
    case name(String)

    init(_ text: String?) throws {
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

struct Target {
    /// The display as macOS lists it now. For a disabled display this may be
    /// an entry without UUID or name.
    var display: Display?
    /// dispctl's saved record for the display, if it has one (see `DisabledRecord`).
    var record: DisabledRecord?

    var name: String {
        display?.name ?? record?.name
            ?? (display?.isBuiltin == true ? "Built-in display" : "display \(id.map(String.init) ?? "?")")
    }
    var id: CGDirectDisplayID? { display?.id ?? record?.displayID }
    var identity: Identity? { record?.identity ?? display?.identity }
}

func notFound(_ what: String) -> ToolError {
    ToolError("no display matches \(what). Run `dispctl list` to see the displays macOS knows about.",
              code: ExitCode.notFound)
}

/// Finds the display for an identity. When several displays match, prefers the
/// ID dispctl disabled. Refuses rather than guess when the saved ID now belongs
/// to a different, identifiable monitor.
func locate(_ identity: Identity, record: DisabledRecord?, pinnedID: CGDirectDisplayID? = nil,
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
func resolve(_ query: TargetQuery, snapshot: Snapshot, state: StateFile, config: ConfigFile,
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
    }
}

// MARK: - Display configuration

enum ConfigurationError: Error {
    /// Nothing was sent to WindowServer.
    case notApplied(String)
    /// CGCompleteDisplayConfiguration failed; the change may or may not have happened.
    case completionFailed(String)

    var message: String {
        switch self {
        case .notApplied(let text), .completionFailed(let text): text
        }
    }
}

/// Runs `steps` in one display configuration transaction, scoped to the login
/// session (kCGConfigureForSession), which by Apple's documentation reverts at
/// logout or restart. `steps` returns the first step that failed, if any.
func commitConfiguration(_ steps: (CGDisplayConfigRef) -> (step: String, error: CGError)?) throws(ConfigurationError) {
    var config: CGDisplayConfigRef?
    let begin = CGBeginDisplayConfiguration(&config)
    guard begin == .success, let config else {
        throw .notApplied("CGBeginDisplayConfiguration failed: \(describe(begin))")
    }
    if let failed = steps(config) {
        CGCancelDisplayConfiguration(config)
        throw .notApplied("\(failed.step) failed: \(describe(failed.error))")
    }
    let complete = CGCompleteDisplayConfiguration(config, .forSession)
    guard complete == .success else {
        throw .completionFailed("CGCompleteDisplayConfiguration failed: \(describe(complete))")
    }
}

func setEnabled(_ id: CGDirectDisplayID, _ enabled: Bool) throws(ConfigurationError) {
    guard let api = PrivateAPI.configureDisplayEnabled() else {
        throw .notApplied("SLSConfigureDisplayEnabled is missing on macOS \(macOSVersion)")
    }
    try commitConfiguration { config in
        let error = api.function(config, id, enabled)
        return error == .success ? nil : ("\(api.symbol)(display \(id), \(enabled))", error)
    }
}

/// Polls `condition` while letting the run loop deliver display notifications
/// and signal handlers.
@discardableResult
func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        let next = Date().addingTimeInterval(0.1)
        if !RunLoop.current.run(mode: .default, before: next) {
            Thread.sleep(until: next)
        }
    }
    return condition()
}

/// Waits until the active displays and their origins stop changing for one
/// second, or five seconds pass.
func waitForStableArrangement() {
    func signature() -> [String] {
        ((try? activeDisplayIDs()) ?? []).sorted().map { "\($0)@\(CGDisplayBounds($0).origin)" }
    }
    var last = signature()
    var stableSince = Date()
    waitUntil(timeout: 5) {
        let now = signature()
        if now != last {
            last = now
            stableSince = Date()
        }
        return Date().timeIntervalSince(stableSince) >= 1
    }
}

// MARK: - Turning displays off and on

func otherActiveIDs(than id: CGDirectDisplayID, in active: [CGDirectDisplayID]) -> [CGDirectDisplayID] {
    active.filter { $0 != id && CGDisplayMirrorsDisplay($0) != id }
}

/// Disables the target. Returns the saved record, or nil when nothing was
/// changed (dry run, or the display was already off). `interrupted` is checked
/// just before the change, so a Ctrl-C that came in earlier cancels it.
func turnOff(_ target: Target, snapshot: Snapshot, dryRun: Bool,
             interrupted: () -> Bool = { false }) throws -> DisabledRecord? {
    if target.display?.isBuiltin == true {
        throw ToolError("refusing to disable the built-in display.", code: ExitCode.refused)
    }
    guard let display = target.display, display.isActive else {
        if target.record != nil {
            print("\(target.name) is already off (disabled by dispctl).")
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
        print("Dry run: would disable \(target.name) (ID \(display.id)) with \(api.symbol).")
        print("Displays that would stay active: \(names.joined(separator: ", ")).")
        return nil
    }

    let record = DisabledRecord(display: display, snapshot: snapshot)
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
        if let completionError { printError("warning: \(completionError), but the display did turn off.") }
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
func placementsToRestore(_ record: DisabledRecord, active: [Display], target: CGDirectDisplayID,
                         modeRestored: Bool) -> Result<[(display: Display, placement: SavedPlacement)], ToolError>
{
    var pairs: [(display: Display, placement: SavedPlacement)] = []
    for placement in record.layout {
        let match = active.first { display in
            if let saved = placement.uuid, let current = display.uuid {
                return saved.caseInsensitiveCompare(current) == .orderedSame
            }
            return display.id == placement.displayID
        }
        guard let match, !pairs.contains(where: { $0.display.id == match.id }) else {
            return .failure(ToolError("the active displays are not the ones saved with it"))
        }
        pairs.append((match, placement))
    }
    guard Set(pairs.map(\.display.id)) == Set(active.map(\.id)) else {
        return .failure(ToolError("other displays are active than when it was saved"))
    }
    guard !active.contains(where: { CGDisplayIsInMirrorSet($0.id) != 0 }) else {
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
func finishRestore(_ record: DisabledRecord, display: Display, restore: Bool) throws {
    if restore {
        do {
            try restoreArrangement(record, enabled: display).forEach { print($0) }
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

/// Waits for the target to show up as active. When the target has an identity,
/// exactly one active display must match it; an unrelated display that reuses
/// the ID does not count.
func waitForActive(_ target: Target, enabledID id: CGDirectDisplayID, timeout: TimeInterval) -> Display? {
    var found: Display?
    waitUntil(timeout: timeout) {
        guard let now = try? Snapshot.take() else { return false }
        if let identity = target.identity, identity.isUsable {
            let matches = identity.candidates(in: now.active)
            found = matches.count == 1 ? matches[0] : nil
        } else {
            found = now.active.first { $0.id == id }
        }
        return found != nil
    }
    return found
}

func turnOn(_ target: Target, restore: Bool, dryRun: Bool) throws {
    if target.display?.isBuiltin == true {
        throw ToolError("dispctl does not change the built-in display.", code: ExitCode.refused)
    }
    if let display = target.display, display.isActive {
        print("\(target.name) is already on (ID \(display.id)).")
        guard let record = target.record, !dryRun else { return }
        if record.restorePending {
            try finishRestore(record, display: display, restore: restore)
        } else {
            // The display came back without `dispctl on` (replug, restart, or a
            // disable that never took effect); its saved arrangement is out of date.
            try Store.removeRecord(record)
            print("Cleared dispctl's out-of-date record for it.")
        }
        return
    }
    guard let id = target.id else { throw notFound(target.name) }
    let api = try PrivateAPI.requireConfigureDisplayEnabled()
    if dryRun {
        print("Dry run: would enable \(target.name) (ID \(id)) with \(api.symbol).")
        return
    }
    do {
        try setEnabled(id, true)
    } catch {
        throw ToolError("could not enable \(target.name): \(error.message)")
    }
    guard let enabled = waitForActive(target, enabledID: id, timeout: 10) else {
        throw ToolError(
            "\(api.symbol) accepted the request, but \(target.name) did not become active within 10 s. "
                + "If it stays dark, unplug and replug its cable at the dock (see README, Recovery).")
    }
    let idNote = enabled.id == id ? "" : ", was ID \(id)"
    print("Enabled \(enabled.name ?? target.name) (ID \(enabled.id)\(idNote)).")
    if let record = target.record { try finishRestore(record, display: enabled, restore: restore) }
    if let main = describeMain(try? Snapshot.take()) { print(main) }
}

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
    let state = try Store.loadState()
    let config = try Store.loadConfig()
    let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))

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

    // Place each record on a display row with the same lookup `status` and `on` use.
    var recordFor: [CGDirectDisplayID: DisabledRecord] = [:]
    var unplaced: [DisabledRecord] = []
    for record in state.disabled {
        if let id = (try? locate(record.identity, record: record, snapshot: snapshot, describing: ""))?.display?.id {
            recordFor[id] = record
        } else {
            unplaced.append(record)
        }
    }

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
    let state = try Store.loadState()
    let config = try Store.loadConfig()
    let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
    let target = try resolve(arguments.target(), snapshot: snapshot, state: state, config: config)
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
        summary = "off (disabled by dispctl at \(localTime.string(from: record.disabledAt)))"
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

func reportDisabled(_ target: Target, _ record: DisabledRecord) {
    print("Disabled \(target.name) (ID \(record.displayID)).")
    if let main = describeMain(try? Snapshot.take()) { print(main) }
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

    let record: DisabledRecord? = try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        let target = try resolve(query, snapshot: snapshot, state: state, config: try Store.loadConfig())
        let interrupted = { (interrupts?.0.signal ?? 0) != 0 }
        guard let record = try turnOff(target, snapshot: snapshot, dryRun: dryRun, interrupted: interrupted) else {
            return nil
        }
        reportDisabled(target, record)
        return record
    }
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
            try finishRestore(current, display: display, restore: true)
            return
        }
        try turnOn(target, restore: true, dryRun: false)
    }
}

func on(_ argv: [String]) throws {
    let arguments = try Arguments(argv, flags: ["--dry-run", "--no-restore"])
    let query = try arguments.target()
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        let target = try resolve(query, snapshot: snapshot, state: state, config: try Store.loadConfig(),
                                 allowUnidentifiedID: true)
        try turnOn(target, restore: !arguments.flags.contains("--no-restore"),
                   dryRun: arguments.flags.contains("--dry-run"))
    }
}

func toggle(_ argv: [String]) throws {
    let arguments = try Arguments(argv, flags: ["--dry-run"])
    let query = try arguments.target()
    let dryRun = arguments.flags.contains("--dry-run")
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = try Snapshot.take(including: state.disabled.map(\.displayID))
        let target = try resolve(query, snapshot: snapshot, state: state, config: try Store.loadConfig())
        if target.display?.isActive == true {
            if let record = try turnOff(target, snapshot: snapshot, dryRun: dryRun) { reportDisabled(target, record) }
        } else {
            try turnOn(target, restore: true, dryRun: dryRun)
        }
    }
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
      dispctl set-default <target>    Use <target> when a command gets no target.

    Targets:
      (none)            the display chosen with set-default; without one, the
                        single display dispctl has disabled
      4, id:4           a display ID (IDs can change across replug and restart)
      uuid:<UUID>       a display UUID; a bare UUID also works
      4321:8765[:0]    vendor:model[:serial], as list prints them
      name:<text>       part of the display name, any case; bare text also works

    Exit status: 0 done, 1 failed, 2 usage error, 3 refused for safety, 4 display not found.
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
