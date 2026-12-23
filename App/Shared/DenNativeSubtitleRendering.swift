/// The one native-subtitle rendering decision shared by custom PiP, AVKit PiP, and native AirPlay.
/// Returning only changed values keeps repeated route/KVO callbacks from doing duplicate engine work.
struct DenNativeSubtitleRenderingState: Equatable {
    private(set) var pictureInPictureActive = false
    private(set) var nativeExternalPlaybackActive = false
    private var published = false

    mutating func setPictureInPictureActive(_ active: Bool) -> Bool? {
        pictureInPictureActive = active
        return changedValue()
    }

    mutating func setNativeExternalPlaybackActive(_ active: Bool) -> Bool? {
        nativeExternalPlaybackActive = active
        return changedValue()
    }

    mutating func stop() -> Bool? {
        pictureInPictureActive = false
        nativeExternalPlaybackActive = false
        return changedValue()
    }

    private mutating func changedValue() -> Bool? {
        let next = pictureInPictureActive || nativeExternalPlaybackActive
        guard next != published else { return nil }
        published = next
        return next
    }
}

/// The mirror fact published to Aether for one playback owner. A mounted reporter may repeat the same
/// screen inventory, while teardown must withdraw a true fact exactly once before the engine is retired.
struct DenScreenMirrorPublicationState: Equatable {
    private(set) var isMirrored = false

    mutating func update(_ mirrored: Bool) -> Bool? {
        guard mirrored != isMirrored else { return nil }
        isMirrored = mirrored
        return mirrored
    }

    mutating func stop() -> Bool? {
        update(false)
    }
}

/// Presentation policy for subtitle kinds which cannot follow every system-owned picture route.
struct DenSystemPlaybackSubtitleLimits: Equatable {
    let externalSidecarStaysInApp: Bool
    let recordedBitmapUsesNativeText: Bool
    let liveBitmapStaysInApp: Bool
    let laterSubtitleSelectionMayStayInApp: Bool

    init(hasExternalSidecar: Bool, hasBitmap: Bool, subtitleChangedAfterLoad: Bool = false) {
        externalSidecarStaysInApp = hasExternalSidecar
        recordedBitmapUsesNativeText = hasBitmap
        liveBitmapStaysInApp = hasBitmap
        laterSubtitleSelectionMayStayInApp = subtitleChangedAfterLoad
    }
}
