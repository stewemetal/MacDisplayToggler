import CoreGraphics
import Foundation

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

/// Polls `condition`, running the current thread's run loop in between so
/// the main thread keeps delivering display notifications and signal
/// handlers. On a thread with no run loop sources it sleeps instead.
@discardableResult
package func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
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
