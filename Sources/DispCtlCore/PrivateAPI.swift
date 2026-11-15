// macOS has no public API for disabling a display. dispctl calls the private
// SkyLight function SLSConfigureDisplayEnabled (CoreGraphics re-exports it as
// CGSConfigureDisplayEnabled) inside a public CGBeginDisplayConfiguration /
// CGCompleteDisplayConfiguration transaction. Symbols are resolved at run time,
// so a macOS release that removes one makes dispctl fail with a message instead
// of crashing at launch.

import CoreGraphics
import Foundation

package enum PrivateAPI {
    package typealias ConfigureDisplayEnabled =
        @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    typealias GetDisplayList =
        @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError
    typealias CreateInfoDictionary = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?

    static let skyLight = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    static let coreGraphics = "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
    static let coreDisplay = "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay"

    private static func lookup(_ candidates: [(library: String, symbol: String)]) -> (UnsafeMutableRawPointer, String)? {
        for candidate in candidates {
            guard let handle = dlopen(candidate.library, RTLD_NOW | RTLD_LOCAL),
                  let pointer = dlsym(handle, candidate.symbol) else { continue }
            return (pointer, candidate.symbol)
        }
        return nil
    }

    package static func configureDisplayEnabled() -> (function: ConfigureDisplayEnabled, symbol: String)? {
        lookup([(skyLight, "SLSConfigureDisplayEnabled"), (coreGraphics, "CGSConfigureDisplayEnabled")])
            .map { (unsafeBitCast($0.0, to: ConfigureDisplayEnabled.self), $0.1) }
    }

    /// Lists every display ID SkyLight tracks, including ones the public
    /// online and active lists leave out.
    static func getDisplayList() -> GetDisplayList? {
        lookup([(skyLight, "SLSGetDisplayList"), (coreGraphics, "CGSGetDisplayList")])
            .map { unsafeBitCast($0.0, to: GetDisplayList.self) }
    }

    /// CoreDisplay's description of a display, with its product name in many
    /// languages. Unlike NSScreen it works off the main thread and is asked
    /// afresh on every call, rather than read from a list kept per process.
    static let displayInfo: CreateInfoDictionary? =
        lookup([(coreDisplay, "CoreDisplay_DisplayCreateInfoDictionary")])
            .map { unsafeBitCast($0.0, to: CreateInfoDictionary.self) }

    package static func requireConfigureDisplayEnabled() throws -> (function: ConfigureDisplayEnabled, symbol: String) {
        guard let found = configureDisplayEnabled() else {
            throw ToolError(
                "the private call SLSConfigureDisplayEnabled is missing from SkyLight and CoreGraphics; "
                    + "macOS \(macOSVersion) may have removed it, so dispctl cannot disable or enable displays here.")
        }
        return found
    }
}
