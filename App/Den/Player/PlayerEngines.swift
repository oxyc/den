import DenKit
import Foundation

/// The universal engine for the `.universal` route (MKV/AVI/TS/WebM/FLV + unknown). Ships
/// **AetherEngine** (FFmpeg demux + VideoToolbox decode + AVPlayer render): a single media
/// core with a true Dolby-Vision / Atmos path via VideoToolbox. AVPlayer still serves its
/// native containers.
enum PlayerEngines {
    /// Human-readable engine name (Settings / Diagnostics).
    static let universalEngineName = "AetherEngine"

    /// Build the universal-route backend (must be on the main actor). Throws if the engine can't
    /// initialise; the caller surfaces that as a playback failure.
    @MainActor
    static func makeUniversalBackend() throws -> any PlayerBackend { try AetherBackend() }
}
