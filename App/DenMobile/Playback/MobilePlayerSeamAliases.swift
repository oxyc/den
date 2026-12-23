import DenKit

// AetherEngine exports playback types with some of the same names as DenKit. Resolve the shared seam in a
// DenKit-only file, as the Apple TV target does, so files that bridge both modules remain unambiguous.
typealias MobilePlayerBackendSeam = PlayerBackend
typealias MobilePlaybackState = PlaybackState
typealias MobilePlaybackProgress = PlaybackProgress
typealias MobileMediaTrack = MediaTrack
