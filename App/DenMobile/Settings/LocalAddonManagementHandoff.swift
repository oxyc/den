import Foundation

/// Public, non-secret route to the capable browser add-on surface. It intentionally carries no saved manifest
/// address: local-mobile install URLs can contain credentials and remain solely in this device's Keychain.
enum LocalAddonManagementHandoff {
    static let section = "connections"
    static var url: URL? { DenWeb.settings(section) }
}
