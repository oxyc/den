import Foundation

/// Feature gating (M3-05). The addon-stream module is **both**
/// a compile-time flag (the App Store build can exclude it entirely) **and** a
/// remote kill-switch (CC-09). Both must be true to enable it.
public enum FeatureGate {
    /// Is the addon-stream module available? `compiledIn` comes from the build flavor
    /// (`#if DEN_ADDONS`); the remote config can additionally kill it.
    public static func addonModuleEnabled(compiledIn: Bool, remoteConfig: RemoteConfig) -> Bool {
        compiledIn && remoteConfig.isEnabled(Feature.addonModule, default: true)
    }
}
