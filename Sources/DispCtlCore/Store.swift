import CoreGraphics
import Foundation

package struct SavedMode: Codable, Equatable, Sendable {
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

package struct SavedPlacement: Codable, Equatable, Sendable {
    var displayID: UInt32
    var uuid: String?
    var name: String?
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}

/// Which front end turned a display off.
package enum Origin: String, Codable, Sendable {
    case cli
    case app
}

/// What `on` needs to find and restore a display after dispctl disabled it.
package struct DisabledRecord: Codable, Equatable, Sendable {
    package var displayID: UInt32
    package var uuid: String?
    package var vendor: UInt32
    package var model: UInt32
    package var serial: UInt32
    package var name: String?
    package var disabledAt: Date
    var mode: SavedMode?
    /// Every active display at the time, so `on` can put the arrangement back.
    /// That also restores the main display, which macOS defines as the one at (0, 0).
    var layout: [SavedPlacement]
    /// True when `on` brought the display back but restoring the arrangement
    /// failed. A record for an active display without this flag is stale: the
    /// display came back some other way, such as a replug or restart.
    package var restorePending: Bool
    /// nil in records written before 0.3.0, which only the CLI wrote.
    package var origin: Origin?

    package var identity: Identity { Identity(uuid: uuid, vendor: vendor, model: model, serial: serial) }
    /// The target `on` uses to bring this display back; `undoCommand` spells the same target.
    package var query: TargetQuery { uuid.map(TargetQuery.uuid) ?? .id(displayID) }
    package var undoCommand: String { "dispctl on " + (uuid.map { "uuid:\($0)" } ?? "id:\(displayID)") }

    /// Whether `other` is a record for the same display under the same ID,
    /// such as this record after it was marked restore-pending. A record with
    /// no usable identity can only be told apart by its display ID.
    func isSameDisplay(as other: DisabledRecord) -> Bool {
        guard other.displayID == displayID else { return false }
        return identity.isUsable ? identity.matches(other) : !other.identity.isUsable
    }
}

extension DisabledRecord {
    init(display: Display, snapshot: Snapshot, origin: Origin) {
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
            restorePending: false,
            origin: origin)
    }
}

package struct StateFile: Codable, Sendable {
    package var disabled: [DisabledRecord] = []

    package func record(for identity: Identity) -> DisabledRecord? { disabled.first(where: identity.matches) }
}

package struct DefaultTarget: Codable, Sendable {
    package var identity: Identity
    package var name: String?

    package init(identity: Identity, name: String?) {
        self.identity = identity
        self.name = name
    }
}

package struct ConfigFile: Codable, Sendable {
    package var defaultTarget: DefaultTarget?

    package init(defaultTarget: DefaultTarget? = nil) {
        self.defaultTarget = defaultTarget
    }
}

package enum Store {
    /// Set by tests, so they read and write files of their own.
    @TaskLocal static var testDirectory: URL?

    package static var directory: URL {
        if let testDirectory { return testDirectory }
        return FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/dispctl", directoryHint: .isDirectory)
    }
    package static var stateURL: URL { directory.appending(path: "state.json") }
    package static var configURL: URL { directory.appending(path: "config.json") }
    static var lockURL: URL { directory.appending(path: "lock") }

    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func load<T: Decodable>(_ url: URL, default value: T) throws -> T {
        guard FileManager.default.fileExists(atPath: url.path) else { return value }
        do {
            return try decoder().decode(T.self, from: Data(contentsOf: url))
        } catch {
            throw ToolError("cannot read \(url.path): \(error.localizedDescription) Fix or delete the file.")
        }
    }

    private static func save<T: Encodable>(_ value: T, to url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try encoder().encode(value).write(to: url, options: .atomic)
        } catch {
            throw ToolError("cannot write \(url.path): \(error.localizedDescription)")
        }
    }

    package static func loadState() throws -> StateFile { try load(stateURL, default: StateFile()) }
    static func saveState(_ state: StateFile) throws { try save(state, to: stateURL) }
    package static func loadConfig() throws -> ConfigFile { try load(configURL, default: ConfigFile()) }
    package static func saveConfig(_ config: ConfigFile) throws { try save(config, to: configURL) }

    static func replaceRecord(with record: DisabledRecord) throws {
        var state = try loadState()
        state.disabled.removeAll { record.identity.matches($0) || $0.displayID == record.displayID }
        state.disabled.append(record)
        try saveState(state)
    }

    static func removeRecord(_ record: DisabledRecord) throws {
        var state = try loadState()
        state.disabled.removeAll(where: record.isSameDisplay)
        try saveState(state)
    }

    /// Removes this record and no other, for `forget`: a state file edited by
    /// hand can hold two records that `removeRecord` would take as one display.
    static func removeExactRecord(_ record: DisabledRecord) throws {
        var state = try loadState()
        state.disabled.removeAll { $0 == record }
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

    /// Serialises everything that reads or changes displays and these files,
    /// across processes, so the CLI and the app never see each other's changes
    /// half done. Waits up to 15 s for another holder. Not reentrant: a
    /// nested call from the same process waits for itself and times out.
    package static func withLock<T>(_ body: () throws -> T) throws -> T {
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
