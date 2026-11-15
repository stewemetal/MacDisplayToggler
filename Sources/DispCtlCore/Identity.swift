import Foundation

package struct Identity: Codable, Equatable, Sendable {
    package var uuid: String?
    package var vendor: UInt32
    package var model: UInt32
    package var serial: UInt32

    package init(uuid: String?, vendor: UInt32, model: UInt32, serial: UInt32) {
        self.uuid = uuid
        self.vendor = vendor
        self.model = model
        self.serial = serial
    }

    /// False when there is nothing to match on.
    package var isUsable: Bool { uuid != nil || vendor != 0 || model != 0 }

    /// The one rule for "same monitor", used everywhere: when both sides have a
    /// UUID, the UUIDs decide. Otherwise vendor/model/serial decide, where a
    /// serial of 0 (the monitor reports none) matches any serial.
    private func sameMonitor(uuid other: String?, vendor: UInt32, model: UInt32, serial: UInt32) -> Bool {
        if let uuid, let other { return uuid.caseInsensitiveCompare(other) == .orderedSame }
        guard self.vendor != 0 || self.model != 0 else { return false }
        return vendor == self.vendor && model == self.model
            && (self.serial == 0 || serial == 0 || serial == self.serial)
    }

    package func accepts(_ display: Display) -> Bool {
        sameMonitor(uuid: display.uuid, vendor: display.vendor, model: display.model, serial: display.serial)
    }

    package func matches(_ record: DisabledRecord) -> Bool {
        sameMonitor(uuid: record.uuid, vendor: record.vendor, model: record.model, serial: record.serial)
    }

    /// Displays this identity accepts. Exact UUID matches win over displays
    /// accepted on vendor/model/serial because they report no UUID.
    package func candidates(in displays: [Display]) -> [Display] {
        let accepted = displays.filter(accepts)
        let exact = accepted.filter { $0.uuid != nil && uuid != nil }
        return exact.isEmpty ? accepted : exact
    }
}
