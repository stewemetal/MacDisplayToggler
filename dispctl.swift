// dispctl: soft-disconnect and reconnect an external display on macOS.
//
// macOS has no public API for disabling a display. dispctl calls the private
// SkyLight function SLSConfigureDisplayEnabled (CoreGraphics re-exports it as
// CGSConfigureDisplayEnabled) inside a public CGBeginDisplayConfiguration /
// CGCompleteDisplayConfiguration transaction. The symbol is resolved at run
// time, so a macOS release that removes it makes dispctl fail with a message
// instead of crashing at launch.

import AppKit
import ColorSync
import CoreGraphics
import Foundation

let version = "0.1.0"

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
    FileHandle.standardError.write(Data("dispctl: \(text)\n".utf8))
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

let macOSVersion = ProcessInfo.processInfo.operatingSystemVersionString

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

func displayIDs(_ list: (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError)
    -> [CGDirectDisplayID]
{
    var buffer = [CGDirectDisplayID](repeating: kCGNullDirectDisplay, count: 64)
    var count: UInt32 = 0
    guard list(UInt32(buffer.count), &buffer, &count) == .success else { return [] }
    return Array(buffer.prefix(Int(min(count, UInt32(buffer.count)))))
}

func activeDisplayIDs() -> [CGDirectDisplayID] { displayIDs(CGGetActiveDisplayList) }

/// nil when macOS cannot produce one, which is the case for a display that is
/// offline or disabled.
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
    let origin: CGPoint
    let name: String?

    var hardware: String { "\(vendor)/\(model)/\(serial)" }

    /// SkyLight also lists IDs for display outputs with nothing attached: no
    /// EDID data, no UUID, never online.
    var isPlaceholder: Bool { !isBuiltin && !isOnline && uuid == nil && vendor == 0 && model == 0 }

    var identity: Identity { Identity(uuid: uuid, vendor: vendor, model: model, serial: serial) }
}

struct Snapshot {
    let displays: [Display]
    let activeIDs: [CGDirectDisplayID]
    let onlineIDs: [CGDirectDisplayID]
    let skyLightListAvailable: Bool

    static func take(including extraIDs: [CGDirectDisplayID] = []) -> Snapshot {
        let active = activeDisplayIDs()
        let online = displayIDs(CGGetOnlineDisplayList)
        let skyLightList = PrivateAPI.getDisplayList()
        let all = skyLightList.map { displayIDs($0) } ?? []
        var ordered: [CGDirectDisplayID] = []
        for id in active + online + all + extraIDs where id != kCGNullDirectDisplay && !ordered.contains(id) {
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
                isListedBySkyLight: all.contains(id),
                origin: CGDisplayBounds(id).origin,
                name: names[id])
        }
        return Snapshot(displays: displays, activeIDs: active, onlineIDs: online, skyLightListAvailable: skyLightList != nil)
    }

    func display(_ id: CGDirectDisplayID) -> Display? { displays.first { $0.id == id } }
    var active: [Display] { displays.filter(\.isActive) }
    var main: Display? { displays.first(where: \.isMain) }
}

// MARK: - Identity

struct Identity: Codable {
    var uuid: String?
    var vendor: UInt32
    var model: UInt32
    var serial: UInt32

    private func sameHardware(vendor: UInt32, model: UInt32, serial: UInt32) -> Bool {
        guard self.vendor != 0 || self.model != 0 else { return false }
        // A serial of 0 means the monitor reports none, so it cannot tell two units apart.
        return vendor == self.vendor && model == self.model
            && (self.serial == 0 || serial == 0 || serial == self.serial)
    }

    /// Displays this identity points at: by UUID first, then, when no display
    /// carries that UUID (macOS reports none for a disabled display), by
    /// vendor/model/serial.
    func candidates(in displays: [Display]) -> [Display] {
        if let uuid {
            let byUUID = displays.filter { $0.uuid?.caseInsensitiveCompare(uuid) == .orderedSame }
            if !byUUID.isEmpty { return byUUID }
        }
        return displays.filter { sameHardware(vendor: $0.vendor, model: $0.model, serial: $0.serial) }
    }

    func matches(_ record: DisabledRecord) -> Bool {
        if let uuid, let other = record.uuid {
            return uuid.caseInsensitiveCompare(other) == .orderedSame
        }
        return sameHardware(vendor: record.vendor, model: record.model, serial: record.serial)
    }
}

// MARK: - Saved state and configuration

struct SavedMode: Codable {
    var width: Int
    var height: Int
    var pixelWidth: Int
    var pixelHeight: Int
    var refreshRate: Double
    var ioDisplayModeID: Int32

    init(_ mode: CGDisplayMode) {
        width = mode.width
        height = mode.height
        pixelWidth = mode.pixelWidth
        pixelHeight = mode.pixelHeight
        refreshRate = mode.refreshRate
        ioDisplayModeID = mode.ioDisplayModeID
    }

    /// Ignores ioDisplayModeID, which may differ between connections for the same mode.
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
    var wasMain: Bool
    var mode: SavedMode?
    var layout: [SavedPlacement]

    var identity: Identity { Identity(uuid: uuid, vendor: vendor, model: model, serial: serial) }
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
            wasMain: display.isMain,
            mode: CGDisplayCopyDisplayMode(display.id).map(SavedMode.init),
            layout: snapshot.active.map {
                SavedPlacement(displayID: $0.id, uuid: $0.uuid, name: $0.name, x: $0.origin.x, y: $0.origin.y)
            })
    }
}

struct StateFile: Codable {
    var disabled: [DisabledRecord] = []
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

    /// Serialises commands that change displays, so two quick hotkey presses
    /// run one after the other. Waits up to 15 s for another dispctl to finish.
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
        } else if text.contains(":") {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false).map { UInt32($0) }
            guard (2...3).contains(parts.count), !parts.contains(where: { $0 == nil }) else {
                throw ToolError("invalid target '\(text)'; expected vendor:model or vendor:model:serial numbers.",
                                code: ExitCode.usage)
            }
            self = .hardware(vendor: parts[0]!, model: parts[1]!, serial: parts.count == 3 ? parts[2]! : 0)
        } else {
            self = .name(text)
        }
    }
}

struct Target {
    /// The display as macOS lists it now. For a disabled display this may be
    /// an entry without UUID or name, or nil when macOS no longer lists it.
    var display: Display?
    /// dispctl's saved record, present while dispctl has the display disabled.
    var record: DisabledRecord?

    var name: String {
        display?.name ?? record?.name ?? (display?.isBuiltin == true ? "Built-in display" : "display \(id.map(String.init) ?? "?")")
    }
    var id: CGDirectDisplayID? { display?.id ?? record?.displayID }
    var identity: Identity? { record?.identity ?? display?.identity }
}

func notFound(_ what: String) -> ToolError {
    ToolError("no display matches \(what). Run `dispctl list` to see the displays macOS knows about.",
              code: ExitCode.notFound)
}

/// Finds the display for an identity, preferring the ID dispctl disabled when
/// several displays share the same hardware numbers.
func locate(_ identity: Identity, pinnedID: CGDirectDisplayID? = nil, snapshot: Snapshot, state: StateFile,
            describing what: String) throws -> Target
{
    let real = snapshot.displays.filter { !$0.isPlaceholder }
    let record = state.disabled.first { identity.matches($0) && (pinnedID == nil || $0.displayID == pinnedID) }
    var matches = identity.candidates(in: real)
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
    if display == nil, let record, let candidate = snapshot.display(record.displayID) {
        // A disabled display can lose its UUID and EDID numbers. Use the saved
        // ID unless it now belongs to a different, identifiable display.
        let unidentified = candidate.uuid == nil && candidate.vendor == 0 && candidate.model == 0
        if unidentified || record.identity.candidates(in: [candidate]).count == 1 { display = candidate }
    }
    if display == nil && record == nil { throw notFound(what) }
    return Target(display: display, record: record)
}

func resolve(_ query: TargetQuery, snapshot: Snapshot, state: StateFile, config: ConfigFile) throws -> Target {
    let real = snapshot.displays.filter { !$0.isPlaceholder }
    switch query {
    case .configured:
        guard let target = config.defaultTarget else {
            throw ToolError(
                "no default display is set. Pick one from `dispctl list` and run `dispctl set-default <target>`, "
                    + "or pass a target.", code: ExitCode.usage)
        }
        return try locate(target.identity, snapshot: snapshot, state: state,
                          describing: "the default display (\(target.name ?? target.identity.uuid ?? "?"))")
    case .id(let id):
        if let record = state.disabled.first(where: { $0.displayID == id }) {
            return try locate(record.identity, pinnedID: id, snapshot: snapshot, state: state, describing: "ID \(id)")
        }
        guard let display = snapshot.display(id), !display.isPlaceholder else { throw notFound("ID \(id)") }
        return Target(display: display, record: nil)
    case .uuid(let uuid):
        let saved = state.disabled.first { $0.uuid?.caseInsensitiveCompare(uuid) == .orderedSame }
        let identity = saved?.identity ?? Identity(uuid: uuid, vendor: 0, model: 0, serial: 0)
        return try locate(identity, snapshot: snapshot, state: state, describing: "UUID \(uuid)")
    case .hardware(let vendor, let model, let serial):
        return try locate(Identity(uuid: nil, vendor: vendor, model: model, serial: serial),
                          snapshot: snapshot, state: state, describing: "\(vendor):\(model):\(serial)")
    case .name(let text):
        let live = real.filter { $0.name?.localizedCaseInsensitiveContains(text) == true }
        let saved = state.disabled.filter { $0.name?.localizedCaseInsensitiveContains(text) == true }
        if live.count == 1 { return try locate(live[0].identity, pinnedID: live[0].id, snapshot: snapshot, state: state,
                                                describing: "'\(text)'") }
        if live.isEmpty, saved.count == 1 {
            return try locate(saved[0].identity, snapshot: snapshot, state: state, describing: "'\(text)'")
        }
        if live.isEmpty && saved.isEmpty { throw notFound("the name '\(text)'") }
        throw ToolError("the name '\(text)' matches more than one display; pass a display ID or UUID instead.",
                        code: ExitCode.usage)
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
/// session so that logging out or restarting always undoes it. `steps`
/// returns the first step that failed, if any.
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

/// Polls `condition` while letting the run loop deliver display notifications.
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
        activeDisplayIDs().sorted().map { "\($0)@\(CGDisplayBounds($0).origin)" }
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

func otherActiveDisplays(than display: Display, in snapshot: Snapshot) -> [Display] {
    snapshot.active.filter { $0.id != display.id && CGDisplayMirrorsDisplay($0.id) != display.id }
}

/// Disables the target. Returns the saved record, or nil when nothing was
/// changed (dry run, or the display was already off).
func turnOff(_ target: Target, snapshot: Snapshot, dryRun: Bool) throws -> DisabledRecord? {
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
    let remaining = otherActiveDisplays(than: display, in: snapshot)
    if remaining.isEmpty {
        throw ToolError(
            "refusing to disable \(target.name): it is the only active display (is the lid closed?), "
                + "so no screen would remain.", code: ExitCode.refused)
    }
    let api = try PrivateAPI.requireConfigureDisplayEnabled()
    let remainingNames = remaining.map { "\($0.name ?? "display \($0.id)") (ID \($0.id))" }.joined(separator: ", ")
    if dryRun {
        print("Dry run: would disable \(target.name) (ID \(display.id)) with \(api.symbol).")
        print("Displays that would stay active: \(remainingNames).")
        return nil
    }

    let record = DisabledRecord(display: display, snapshot: snapshot)
    // Saved before the change, so `on` can find the display even if this process dies halfway.
    try Store.replaceRecord(with: record)
    var completionError: String?
    do {
        try setEnabled(display.id, false)
    } catch .notApplied(let message) {
        try? Store.removeRecord(record)
        throw ToolError("could not disable \(target.name): \(message)")
    } catch {
        completionError = error.message
    }
    let wentOff = waitUntil(timeout: 6) { !activeDisplayIDs().contains(display.id) }
    guard wentOff else {
        try? Store.removeRecord(record)
        throw ToolError(
            completionError.map { "could not disable \(target.name): \($0)" }
                ?? "\(api.symbol) reported success, but \(target.name) is still active after 6 s; "
                + "macOS \(macOSVersion) may not honour the call.")
    }
    if let completionError { printError("warning: \(completionError), but the display did turn off.") }
    return record
}

/// Re-applies the saved arrangement and display mode when macOS did not
/// restore them by itself. Returns lines describing what happened.
func restoreArrangement(_ record: DisabledRecord, enabled: Display) throws -> [String] {
    waitForStableArrangement()
    let snapshot = Snapshot.take()
    let active = snapshot.active
    var pairs: [(display: Display, placement: SavedPlacement)] = []
    for placement in record.layout {
        let match = active.first { display in
            if let saved = placement.uuid, let current = display.uuid { return saved == current }
            return display.id == placement.displayID
        }
        guard let match else {
            return ["Arrangement left as macOS set it: \(placement.name ?? "display \(placement.displayID)") "
                + "from the saved arrangement is not active."]
        }
        pairs.append((match, placement))
    }
    if pairs.count != active.count {
        return ["Arrangement left as macOS set it: other displays are active than when it was saved."]
    }

    var notes: [String] = []
    var modeToSet: CGDisplayMode?
    if let saved = record.mode, let current = CGDisplayCopyDisplayMode(enabled.id), !saved.matches(current) {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(enabled.id, options) as? [CGDisplayMode] ?? []
        modeToSet = modes.first(where: saved.matches)
        if modeToSet == nil { notes.append("Saved mode \(saved.summary) is not offered any more; left at \(SavedMode(current).summary).") }
    }
    let originsMatch = pairs.allSatisfy {
        abs($0.display.origin.x - $0.placement.x) < 0.5 && abs($0.display.origin.y - $0.placement.y) < 0.5
    }
    if originsMatch && modeToSet == nil {
        return notes + ["Arrangement and resolution match what was saved; macOS restored them."]
    }
    do {
        try commitConfiguration { config in
            if let mode = modeToSet {
                let error = CGConfigureDisplayWithDisplayMode(config, enabled.id, mode, nil)
                if error != .success { return ("CGConfigureDisplayWithDisplayMode", error) }
            }
            if !originsMatch {
                for pair in pairs {
                    let error = CGConfigureDisplayOrigin(
                        config, pair.display.id, Int32(pair.placement.x.rounded()), Int32(pair.placement.y.rounded()))
                    if error != .success { return ("CGConfigureDisplayOrigin(display \(pair.display.id))", error) }
                }
            }
            return nil
        }
    } catch {
        throw ToolError("\(record.name ?? "the display") is on again, but restoring its arrangement failed: \(error.message)")
    }
    if let mode = modeToSet { notes.append("Restored mode \(SavedMode(mode).summary).") }
    if !originsMatch { notes.append("Re-applied the saved arrangement, which macOS had changed.") }
    return notes
}

func turnOn(_ target: Target, snapshot: Snapshot, restore: Bool, dryRun: Bool) throws {
    if let display = target.display, display.isActive {
        if let record = target.record, !dryRun { try Store.removeRecord(record) }
        print("\(target.name) is already on (ID \(display.id)).")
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
    let identity = target.identity
    var enabled: Display?
    let cameBack = waitUntil(timeout: 10) {
        let now = Snapshot.take()
        enabled = identity.flatMap { $0.candidates(in: now.active).first } ?? now.active.first { $0.id == id }
        return enabled != nil
    }
    guard cameBack, let enabled else {
        throw ToolError(
            "\(api.symbol) accepted the request, but \(target.name) did not become active within 10 s. "
                + "If it stays dark, unplug and replug its cable at the dock (see README, Recovery).")
    }
    var notes: [String] = []
    var restoreError: ToolError?
    if restore, let record = target.record {
        do { notes = try restoreArrangement(record, enabled: enabled) } catch let error as ToolError { restoreError = error }
    }
    if let record = target.record { try Store.removeRecord(record) }
    let idNote = enabled.id == id ? "" : ", was ID \(id)"
    print("Enabled \(enabled.name ?? target.name) (ID \(enabled.id)\(idNote)).")
    notes.forEach { print($0) }
    if let main = Snapshot.take().main { print("Main display: \(main.name ?? "display \(main.id)") (ID \(main.id)).") }
    if let restoreError { throw restoreError }
}

final class InterruptFlag: @unchecked Sendable {
    var signal: Int32 = 0
}

/// Routes Ctrl-C, terminal hang-up and kill (TERM) to a flag, so an
/// interrupted `off --revert-after` re-enables the display instead of exiting.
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
            guard argument.hasPrefix("--") else { positional.append(argument); continue }
            let parts = argument.split(separator: "=", maxSplits: 1).map(String.init)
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
    let snapshot = Snapshot.take(including: state.disabled.map(\.displayID))
    let defaultID = config.defaultTarget.flatMap {
        try? locate($0.identity, snapshot: snapshot, state: state, describing: "default").id
    }

    func record(for display: Display) -> DisabledRecord? {
        state.disabled.first { record in
            if let uuid = display.uuid, let saved = record.uuid { return uuid == saved }
            return record.displayID == display.id
        }
    }

    var rows: [[String]] = [["ID", "NAME", "UUID", "VENDOR/MODEL/SERIAL", "KIND", "ACTIVE", "ONLINE", "MAIN", "DISPCTL"]]
    var shownRecords: [Int] = []
    var hidden = 0
    for display in snapshot.displays {
        let saved = record(for: display)
        if display.isPlaceholder && saved == nil && !arguments.flags.contains("--all") {
            hidden += 1
            continue
        }
        if let saved, let index = state.disabled.firstIndex(where: { $0.displayID == saved.displayID }) {
            shownRecords.append(index)
        }
        let dispctlState = saved.map { _ in display.isActive ? "stale record" : "disabled" } ?? "-"
        let name = display.name ?? saved?.name.map { "\($0) (saved)" }
            ?? (display.isBuiltin ? "Built-in display" : display.isPlaceholder ? "(unused output)" : "(unknown)")
        let uuid = display.uuid ?? saved?.uuid.map { "\($0) (saved)" } ?? "-"
        rows.append([
            (display.id == defaultID ? "*" : "") + "\(display.id)", name, uuid, display.hardware,
            display.isBuiltin ? "built-in" : display.isPlaceholder ? "-" : "external", yesNo(display.isActive), yesNo(display.isOnline),
            yesNo(display.isMain), dispctlState,
        ])
    }
    for (index, saved) in state.disabled.enumerated() where !shownRecords.contains(index) {
        rows.append([
            "\(saved.displayID)", (saved.name ?? "(unknown)") + " (saved)", saved.uuid ?? "-",
            "\(saved.vendor)/\(saved.model)/\(saved.serial)", "external", "no", "no", "no", "disabled, not detected",
        ])
    }
    let widths = rows[0].indices.map { column in rows.map { $0[column].count }.max() ?? 0 }
    for row in rows {
        print(row.enumerated().map { $0.element.padding(toLength: widths[$0.offset], withPad: " ", startingAt: 0) }
            .joined(separator: "  ").trimmingCharacters(in: .whitespaces))
    }
    print("")
    if let target = config.defaultTarget {
        let where_ = defaultID == nil ? "not detected now" : "marked *"
        print("Default display: \(target.name ?? target.identity.uuid ?? "?") (\(where_)); set in \(tildePath(Store.configURL)).")
    } else {
        print("No default display set; run `dispctl set-default <target>`.")
    }
    if hidden > 0 { print("\(hidden) unused display output ID(s) hidden; show them with --all.") }
    let configure = PrivateAPI.configureDisplayEnabled()?.symbol
    print("Private calls: \(configure ?? "SLSConfigureDisplayEnabled MISSING"), "
        + "\(snapshot.skyLightListAvailable ? "SLSGetDisplayList" : "SLSGetDisplayList MISSING").")
}

func status(_ argv: [String]) throws {
    let arguments = try Arguments(argv)
    let state = try Store.loadState()
    let config = try Store.loadConfig()
    let snapshot = Snapshot.take(including: state.disabled.map(\.displayID))
    let target = try resolve(arguments.target(), snapshot: snapshot, state: state, config: config)
    let display = target.display
    let active = display?.isActive ?? false
    let summary: String
    if active {
        summary = target.record == nil ? "on" : "on (dispctl still has a disabled record from \(localTime.string(from: target.record!.disabledAt)))"
    } else if let record = target.record {
        summary = "off (disabled by dispctl at \(localTime.string(from: record.disabledAt)))"
            + (display == nil ? "; macOS does not list the display now" : "")
    } else {
        summary = "off (not active; dispctl did not disable it)"
    }
    let uuid = display?.uuid ?? target.record?.uuid.map { "\($0) (saved; macOS reports none now)" } ?? "-"
    let hardware = display.map { $0.vendor == 0 && $0.model == 0 ? nil : $0.hardware } ?? nil
    let savedHardware = target.record.map { "\($0.vendor)/\($0.model)/\($0.serial) (saved)" }
    print("name: \(target.name)")
    print("state: \(summary)")
    print("id: \(target.id.map(String.init) ?? "-")")
    print("uuid: \(uuid)")
    print("vendor/model/serial: \(hardware ?? savedHardware ?? "-")")
    print("active: \(yesNo(active))")
    print("online: \(yesNo(display?.isOnline ?? false))")
    print("main: \(yesNo(display?.isMain ?? false))")
    print("listed by SkyLight: \(snapshot.skyLightListAvailable ? yesNo(display?.isListedBySkyLight ?? false) : "unknown")")
}

func off(_ argv: [String]) throws {
    let arguments = try Arguments(argv, flags: ["--dry-run"], values: ["--revert-after"])
    let dryRun = arguments.flags.contains("--dry-run")
    var revertAfter: TimeInterval?
    if let text = arguments.values["--revert-after"] {
        guard let seconds = TimeInterval(text), seconds > 0, seconds <= 3600 else {
            throw ToolError("--revert-after takes a number of seconds from 1 to 3600.", code: ExitCode.usage)
        }
        revertAfter = seconds
    }
    let query = try arguments.target()
    // Installed before the change, so an interrupt at any point still re-enables the display.
    let interrupts = revertAfter == nil ? nil : catchInterrupts()

    let record: DisabledRecord? = try Store.withLock {
        let state = try Store.loadState()
        let snapshot = Snapshot.take(including: state.disabled.map(\.displayID))
        let target = try resolve(query, snapshot: snapshot, state: state, config: try Store.loadConfig())
        guard let record = try turnOff(target, snapshot: snapshot, dryRun: dryRun) else { return nil }
        let main = Snapshot.take().main
        print("Disabled \(target.name) (ID \(record.displayID)).")
        if let main { print("Main display: \(main.name ?? "display \(main.id)") (ID \(main.id)).") }
        return record
    }
    guard let record, let revertAfter, let (flag, sources) = interrupts else {
        if record != nil { print("Run `dispctl on` to bring it back.") }
        return
    }
    print("Re-enabling in \(Int(revertAfter)) s; Ctrl-C re-enables now.")
    waitUntil(timeout: revertAfter) { flag.signal != 0 }
    if flag.signal != 0 { print("Interrupted; re-enabling now.") }
    _ = sources
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = Snapshot.take(including: [record.displayID])
        let target = try locate(record.identity, snapshot: snapshot, state: state, describing: record.name ?? "the display")
        try turnOn(target, snapshot: snapshot, restore: true, dryRun: false)
    }
}

func on(_ argv: [String]) throws {
    let arguments = try Arguments(argv, flags: ["--dry-run", "--no-restore"])
    let query = try arguments.target()
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = Snapshot.take(including: state.disabled.map(\.displayID))
        let target = try resolve(query, snapshot: snapshot, state: state, config: try Store.loadConfig())
        try turnOn(target, snapshot: snapshot, restore: !arguments.flags.contains("--no-restore"),
                   dryRun: arguments.flags.contains("--dry-run"))
    }
}

func toggle(_ argv: [String]) throws {
    let arguments = try Arguments(argv, flags: ["--dry-run"])
    let query = try arguments.target()
    let dryRun = arguments.flags.contains("--dry-run")
    try Store.withLock {
        let state = try Store.loadState()
        let snapshot = Snapshot.take(including: state.disabled.map(\.displayID))
        let target = try resolve(query, snapshot: snapshot, state: state, config: try Store.loadConfig())
        if target.display?.isActive == true {
            if let record = try turnOff(target, snapshot: snapshot, dryRun: dryRun) {
                print("Disabled \(target.name) (ID \(record.displayID)).")
                if let main = Snapshot.take().main { print("Main display: \(main.name ?? "display \(main.id)") (ID \(main.id)).") }
            }
        } else {
            try turnOn(target, snapshot: snapshot, restore: true, dryRun: dryRun)
        }
    }
}

func setDefault(_ argv: [String]) throws {
    let arguments = try Arguments(argv)
    guard arguments.positional.count == 1 else {
        throw ToolError("set-default needs exactly one target; see `dispctl list`.", code: ExitCode.usage)
    }
    let state = try Store.loadState()
    let snapshot = Snapshot.take(including: state.disabled.map(\.displayID))
    let target = try resolve(arguments.target(), snapshot: snapshot, state: state, config: ConfigFile())
    if target.display?.isBuiltin == true {
        throw ToolError("the built-in display cannot be the default: dispctl never disables it.", code: ExitCode.refused)
    }
    guard var identity = target.identity else { throw notFound(arguments.positional[0]) }
    if identity.uuid == nil { identity.uuid = target.record?.uuid }
    var config = try Store.loadConfig()
    config.defaultTarget = DefaultTarget(identity: identity, name: target.name)
    try Store.saveConfig(config)
    print("Default display: \(target.name), UUID \(identity.uuid ?? "unknown"), "
        + "vendor/model/serial \(identity.vendor)/\(identity.model)/\(identity.serial).")
    print("Saved in \(tildePath(Store.configURL)).")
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
      (none)            the display chosen with set-default
      4, id:4           a display ID (IDs can change across replug and restart)
      uuid:<UUID>       a display UUID; a bare UUID also works
      4321:8765[:0]    vendor:model[:serial], as shown by list
      name:<text>       part of the display name, any case; bare text also works

    Exit status: 0 done, 1 failed, 2 usage error, 3 refused for safety, 4 display not found.
    """

@main
struct DispCtl {
    static func main() {
        let argv = Array(CommandLine.arguments.dropFirst())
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
            case "help", "-h", "--help": print(usage)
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
