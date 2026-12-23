import DenKit

// AetherEngine exports its own `PlaybackState` and `PlaybackProgress`, which collide with
// DenKit's seam types in any file that imports both. Module-qualifying as
// `DenKit.X` doesn't work — DenKit also vends a `DenKit` namespace enum, so `DenKit.X` resolves
// to that enum's members. These aliases are declared in a DenKit-only file (no AetherEngine
// import), so the right-hand names resolve unambiguously; files that bridge to AetherEngine use
// the `Den…` aliases instead.
typealias DenPlaybackState = PlaybackState
typealias DenPlaybackProgress = PlaybackProgress
typealias DenMediaTrack = MediaTrack
