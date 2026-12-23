import Foundation

/// The bundle identifier this build was signed as (`DEN_BUNDLE_IDENTIFIER`, set in `App/Config/Signing.xcconfig`),
/// and the Keychain services derived from it. Keychain items are keyed on these names, so they must stay exactly
/// what earlier builds of the same identifier used: `fi.oxy.den` → `fi.oxy.den` and `fi.oxy.den.mobile`.
public enum DenBuildIdentity {
    /// Info.plist key carrying `$(DEN_BUNDLE_IDENTIFIER)`: the app's base identifier, which an extension's own
    /// bundle identifier (`….topshelf`) is not.
    public static let infoKey = "DenBundleIdentifier"

    public static let bundleIdentifier = bundleIdentifier(
        info: Bundle.main.infoDictionary ?? [:], fallback: Bundle.main.bundleIdentifier
    )

    /// The Apple TV app's Keychain service.
    public static var tvKeychainService: String { tvKeychainService(bundleIdentifier: bundleIdentifier) }
    /// The iPhone/iPad app's Keychain service.
    public static var mobileKeychainService: String { mobileKeychainService(bundleIdentifier: bundleIdentifier) }

    static func bundleIdentifier(info: [String: Any], fallback: String?) -> String {
        if let configured = info[infoKey] as? String, !configured.isEmpty { return configured }
        return fallback ?? "com.example.den"
    }

    public static func tvKeychainService(bundleIdentifier: String) -> String { bundleIdentifier }

    public static func mobileKeychainService(bundleIdentifier: String) -> String { "\(bundleIdentifier).mobile" }
}
