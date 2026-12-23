import DenKit
import Foundation

/// Display semantics shared by Apple's device-list surfaces.
///
/// Wire `kind` intentionally remains `tv` or `browser` until every existing reader preserves a mobile kind. This
/// projection may use the human label to distinguish touch devices without changing, persisting, or widening that
/// wire contract. Platform views still own localized copy, symbols, dates, and interaction.
public struct LibraryDevicePresentation: Identifiable, Sendable, Equatable {
    public enum Category: Sendable, Equatable {
        case television
        case phone
        case tablet
        case computer
        case browser
    }

    public let device: LibraryDeviceDirectory.Device
    public let category: Category
    public let isCurrent: Bool

    public var id: String { device.id }
    public var canRemove: Bool { !isCurrent }
    public var supportsPlaybackControl: Bool {
        category == .television && device.controlVersion != nil
    }

    public init(device: LibraryDeviceDirectory.Device, localDeviceID: String) {
        self.device = device
        category = Self.category(for: device)
        isCurrent = device.id == localDeviceID
    }

    private static func category(for device: LibraryDeviceDirectory.Device) -> Category {
        if device.kind == "tv" || device.name?.localizedCaseInsensitiveContains("Apple TV") == true
            || device.name?.localizedCaseInsensitiveContains("LG TV") == true
            || device.name?.localizedCaseInsensitiveContains("Samsung TV") == true {
            return .television
        }
        guard let name = device.name else { return .browser }
        if name.localizedCaseInsensitiveContains("iPad")
            || name.localizedCaseInsensitiveContains("tablet") {
            return .tablet
        }
        if name.localizedCaseInsensitiveContains("iPhone")
            || name.localizedCaseInsensitiveContains("phone") {
            return .phone
        }
        if name.localizedCaseInsensitiveContains("Mac")
            || name.localizedCaseInsensitiveContains("Chromebook")
            || name.localizedCaseInsensitiveContains("Windows")
            || name.localizedCaseInsensitiveContains("PC") {
            return .computer
        }
        return .browser
    }
}
