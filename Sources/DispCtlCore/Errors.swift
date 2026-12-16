import CoreGraphics
import Foundation

package let version = "0.4.0"

package enum ExitCode {
    package static let failure: Int32 = 1
    package static let usage: Int32 = 2
    package static let refused: Int32 = 3
    package static let notFound: Int32 = 4
}

package struct ToolError: Error {
    package let message: String
    package let code: Int32

    package init(_ message: String, code: Int32 = ExitCode.failure) {
        self.message = message
        self.code = code
    }
}

/// Where the core sends what it did. The CLI prints the lines; the app keeps
/// them for its "last change" details.
package struct Reporter: Sendable {
    package var info: @Sendable (String) -> Void
    package var warning: @Sendable (String) -> Void

    package init(info: @escaping @Sendable (String) -> Void, warning: @escaping @Sendable (String) -> Void) {
        self.info = info
        self.warning = warning
    }

    package static let silent = Reporter(info: { _ in }, warning: { _ in })
}

package func describe(_ error: CGError) -> String {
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

package let macOSVersion: String = {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
}()
