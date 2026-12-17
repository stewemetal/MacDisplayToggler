import Foundation

/// Reports changes to the state file through kqueue, without polling. One
/// watch on its folder sees the file replaced by a rename, as dispctl writes
/// it, or created; one on the file sees it written in place, as an editor may
/// save it. A rename leaves the file watch on the replaced file, so every
/// folder event opens the file again.
package final class StateWatcher: @unchecked Sendable {
    private let fileURL: URL
    private let notifyQueue: DispatchQueue
    private let changed: @Sendable () -> Void
    /// The sources below are touched only on this queue, and by `deinit`,
    /// which cannot run while a handler uses them: a handler reaches them
    /// only through a strong reference taken from its weak one.
    private let queue = DispatchQueue(label: "dispctl.StateWatcher")
    private var folderSource: (any DispatchSourceFileSystemObject)?
    private var fileSource: (any DispatchSourceFileSystemObject)?

    /// Calls `changed` on `notifyQueue` after each change. If the folder
    /// cannot be opened, only a file that already exists is watched, and only
    /// until it is first replaced.
    package init(fileURL: URL = Store.stateURL, notify notifyQueue: DispatchQueue,
                 changed: @escaping @Sendable () -> Void) {
        self.fileURL = fileURL
        self.notifyQueue = notifyQueue
        self.changed = changed
        queue.sync {
            let folder = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            folderSource = watch(folder.path, events: .write) { [weak self] in
                self?.watchFile()
                self?.notify()
            }
            watchFile()
        }
    }

    package func cancel() {
        queue.sync {
            folderSource?.cancel()
            fileSource?.cancel()
            folderSource = nil
            fileSource = nil
        }
    }

    deinit {
        folderSource?.cancel()
        fileSource?.cancel()
    }

    private func notify() {
        notifyQueue.async(execute: changed)
    }

    private func watchFile() {
        fileSource?.cancel()
        fileSource = watch(fileURL.path, events: [.write, .extend, .attrib]) { [weak self] in self?.notify() }
    }

    private func watch(_ path: String, events: DispatchSource.FileSystemEvent,
                       _ handler: @escaping @Sendable () -> Void) -> (any DispatchSourceFileSystemObject)? {
        let descriptor = open(path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: events,
                                                               queue: queue)
        source.setEventHandler(handler: handler)
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }
}
