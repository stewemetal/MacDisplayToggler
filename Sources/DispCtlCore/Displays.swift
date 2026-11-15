import ColorSync  // declares CGDisplayCreateUUIDFromDisplayID
import CoreGraphics
import Foundation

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

/// CoreGraphics answers 0xFFFFFFFF for the vendor and model of a display ID it
/// does not know (measured on macOS 27.0.1 for IDs 9001 and 12345).
func isUnknownToCoreGraphics(vendor: UInt32, model: UInt32) -> Bool {
    vendor == .max && model == .max
}

/// The monitor's product name in the user's language, from CoreDisplay; nil
/// when it reports none.
func displayName(_ id: CGDirectDisplayID) -> String? {
    guard let info = PrivateAPI.displayInfo?(id)?.takeRetainedValue() as? [String: Any],
          let names = info["DisplayProductName"] as? [String: String] else { return nil }
    return preferredName(in: names, languages: Locale.preferredLanguages)
}

/// The name for the first preferred language that has one ("en-US" finds
/// "en_US", then any "en_*"), else US English. Empty names count as missing.
func preferredName(in names: [String: String], languages: [String]) -> String? {
    let names = names.filter { !$0.value.isEmpty }
    let keys = names.keys.sorted()
    for language in languages {
        let locale = language.replacingOccurrences(of: "-", with: "_")
        if let name = names[locale] { return name }
        let code = String(locale.prefix { $0 != "_" })
        if let key = keys.first(where: { $0 == code || $0.hasPrefix(code + "_") }) { return names[key] }
    }
    return names["en_US"] ?? keys.first.flatMap { names[$0] }
}

package struct Display: Sendable {
    package let id: CGDirectDisplayID
    package let uuid: String?
    package let vendor: UInt32
    package let model: UInt32
    package let serial: UInt32
    package let isBuiltin: Bool
    package let isOnline: Bool
    package let isActive: Bool
    package let isMain: Bool
    package let isListedBySkyLight: Bool
    package let bounds: CGRect
    package let name: String?

    package var hardware: String { "\(vendor):\(model):\(serial)" }

    /// False when the entry carries nothing that identifies a monitor, as for
    /// an unused output or, possibly, a disabled display.
    package var isIdentifiable: Bool { identity.isUsable }

    /// SkyLight also lists IDs for display outputs with nothing attached: no
    /// EDID data, no UUID, never online.
    package var isPlaceholder: Bool { !isBuiltin && !isOnline && !isIdentifiable }

    package var identity: Identity { Identity(uuid: uuid, vendor: vendor, model: model, serial: serial) }
}

package struct Snapshot: Sendable {
    package let displays: [Display]
    /// False when SLSGetDisplayList is missing or failed; the list then holds
    /// only what the public calls report.
    package let skyLightListAvailable: Bool

    package static func take(including extraIDs: [CGDirectDisplayID] = []) throws -> Snapshot {
        let active = try activeDisplayIDs()
        let online = try displayIDs("CGGetOnlineDisplayList", CGGetOnlineDisplayList)
        let skyLight = PrivateAPI.getDisplayList().flatMap { try? displayIDs("SLSGetDisplayList", $0) }
        var ordered: [CGDirectDisplayID] = []
        for id in active + online + (skyLight ?? []) + extraIDs where id != kCGNullDirectDisplay && !ordered.contains(id) {
            ordered.append(id)
        }
        let main = CGMainDisplayID()
        let displays = ordered.compactMap { id -> Display? in
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            // A saved ID that no longer exists would otherwise read as an
            // identifiable built-in display (CGDisplayIsBuiltin returns -1).
            guard !isUnknownToCoreGraphics(vendor: vendor, model: model) else { return nil }
            let isBuiltin = CGDisplayIsBuiltin(id) != 0
            return Display(
                id: id,
                uuid: displayUUID(id),
                vendor: vendor,
                model: model,
                serial: CGDisplaySerialNumber(id),
                isBuiltin: isBuiltin,
                isOnline: online.contains(id),
                isActive: active.contains(id),
                isMain: active.contains(id) && id == main,
                isListedBySkyLight: skyLight?.contains(id) ?? false,
                bounds: CGDisplayBounds(id),
                // CoreDisplay calls it "Color LCD", which says less.
                name: isBuiltin ? "Built-in display" : displayName(id))
        }
        return Snapshot(displays: displays, skyLightListAvailable: skyLight != nil)
    }

    package func display(_ id: CGDirectDisplayID) -> Display? { displays.first { $0.id == id } }
    package var active: [Display] { displays.filter(\.isActive) }
    package var main: Display? { displays.first(where: \.isMain) }
}

package func describeMain(_ snapshot: Snapshot?) -> String? {
    guard let main = snapshot?.main else { return nil }
    return "Main display: \(main.name ?? "display \(main.id)") (ID \(main.id))."
}
