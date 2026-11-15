import CoreGraphics
import Foundation
@testable import DispCtlCore

// Display IDs from 9001 up name no real display. CoreGraphics answers -1 or
// 0xFFFFFFFF for them. Where that answer would decide a test (whether a
// display is mirrored), the test passes in its own; elsewhere it only means
// "mirrors no other display".

let monitorUUID = "AAAAAAAA-0000-4000-8000-000000000001"
let builtinUUID = "BBBBBBBB-0000-4000-8000-000000000002"

func display(
    _ id: CGDirectDisplayID, uuid: String? = nil, vendor: UInt32 = 0, model: UInt32 = 0, serial: UInt32 = 0,
    builtin: Bool = false, active: Bool = true, main: Bool = false,
    bounds: CGRect = CGRect(x: 0, y: 0, width: 1920, height: 1080), name: String? = nil
) -> Display {
    Display(id: id, uuid: uuid, vendor: vendor, model: model, serial: serial, isBuiltin: builtin,
            isOnline: active, isActive: active, isMain: main, isListedBySkyLight: true, bounds: bounds, name: name)
}

/// The test monitor as macOS reports it while on, and while disabled (no UUID, offline).
func monitor(_ id: CGDirectDisplayID = 9004, on: Bool = true, main: Bool = true) -> Display {
    display(id, uuid: on ? monitorUUID : nil, vendor: 4321, model: 8765, active: on, main: main && on,
            bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440), name: "WIDE34MON")
}

func builtin(_ id: CGDirectDisplayID = 9001, main: Bool = false, active: Bool = true) -> Display {
    display(id, uuid: builtinUUID, vendor: 1552, model: 54321, serial: 1_234_567, builtin: true, active: active,
            main: main, bounds: CGRect(x: 524, y: 1440, width: 1512, height: 982), name: "Built-in display")
}

func placeholder(_ id: CGDirectDisplayID) -> Display {
    display(id, active: false)
}

func record(
    for shown: Display, layout: [Display] = [], origin: Origin? = .cli, restorePending: Bool = false,
    disabledAt: Date = Date(timeIntervalSince1970: 1_794_732_424)
) -> DisabledRecord {
    DisabledRecord(
        displayID: shown.id, uuid: shown.uuid, vendor: shown.vendor, model: shown.model, serial: shown.serial,
        name: shown.name, disabledAt: disabledAt, mode: nil,
        layout: layout.map {
            SavedPlacement(displayID: $0.id, uuid: $0.uuid, name: $0.name, x: $0.bounds.origin.x,
                           y: $0.bounds.origin.y, width: $0.bounds.width, height: $0.bounds.height)
        },
        restorePending: restorePending, origin: origin)
}

func snapshot(_ displays: Display...) -> Snapshot {
    Snapshot(displays: displays, skyLightListAvailable: true)
}
