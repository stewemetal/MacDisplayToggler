import Foundation
import os
import Testing
@testable import DispCtlCore

/// Each test watches a state file in a folder of its own and counts the
/// changes reported, waiting up to 2 s for each one.
@Suite struct StateWatcherTests {
    final class Counter: Sendable {
        private let count = OSAllocatedUnfairLock(initialState: 0)
        func add() { count.withLock { $0 += 1 } }
        var value: Int { count.withLock { $0 } }

        /// True once the count passes `seen`.
        func waitForMore(than seen: Int) async -> Bool {
            for _ in 0..<100 {
                if value > seen { return true }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return false
        }
    }

    let folder = FileManager.default.temporaryDirectory.appending(path: "dispctl-watch-\(UUID().uuidString)")
    var file: URL { folder.appending(path: "state.json") }

    func writeInPlace(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    /// Writes over the start of the file without changing its size, which
    /// changes its contents only.
    func overwrite(_ text: String) throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    func truncate() throws {
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.close()
    }

    /// Lets the events of the setup arrive before a test counts its own.
    func settled(_ counter: Counter) async -> Int {
        try? await Task.sleep(for: .milliseconds(200))
        return counter.value
    }

    func watching(_ body: (Counter) async throws -> Void) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let counter = Counter()
        let watcher = StateWatcher(fileURL: file, notify: DispatchQueue(label: "test")) { counter.add() }
        defer { watcher.cancel() }
        try await body(counter)
    }

    @Test func seesAWriteInPlace() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: file, options: .atomic)
        try await watching { counter in
            let seen = await settled(counter)
            try writeInPlace(#"{"disabled":[]}"#)
            #expect(await counter.waitForMore(than: seen))
        }
    }

    @Test func seesAnOverwriteAndATruncation() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: file, options: .atomic)
        try await watching { counter in
            var seen = await settled(counter)
            try overwrite("[]")
            #expect(await counter.waitForMore(than: seen))
            seen = await settled(counter)
            try truncate()
            #expect(await counter.waitForMore(than: seen))
        }
    }

    @Test func keepsWatchingAfterTheFileIsReplaced() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: file, options: .atomic)
        try await watching { counter in
            var seen = await settled(counter)
            try Data(#"{"disabled":[]}"#.utf8).write(to: file, options: .atomic)
            #expect(await counter.waitForMore(than: seen))
            seen = await settled(counter)
            try writeInPlace("{}")
            #expect(await counter.waitForMore(than: seen))
        }
    }

    @Test func seesTheFileOnceItIsCreated() async throws {
        try await watching { counter in
            var seen = await settled(counter)
            try Data("{}".utf8).write(to: file, options: .atomic)
            #expect(await counter.waitForMore(than: seen))
            seen = await settled(counter)
            try writeInPlace(#"{"disabled":[]}"#)
            #expect(await counter.waitForMore(than: seen))
        }
    }
}
