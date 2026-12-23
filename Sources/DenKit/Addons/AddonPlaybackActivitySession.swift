import Foundation

/// Session-scoped playback emitter pinned to one profile and one playback ownership lifecycle.
///
/// Assigns deterministic `eventId`s from `(sessionID, sequence)`, ensures completion emits
/// `progress(stopped)` + `watched(video)` once, and ends cleanly on stop or profile switch.
@MainActor
public final class AddonPlaybackActivitySession {
    public let sessionID: String
    public let profileID: String
    public let content: AddonContentIdentity
    public let video: AddonVideoIdentity
    public let locator: AddonActivityLocator
    public let policyAllowed: Bool
    private let policyCheck: (@MainActor () -> Bool)?
    private weak var service: AddonActivityService?
    private var sequence: UInt64 = 0
    private var started = false
    private var ended = false
    private var lastPlayingEmitAt: UInt64?
    private static let playingProgressIntervalMillis: UInt64 = 30_000

    public init(
        service: AddonActivityService,
        sessionID: String = UUID().uuidString,
        profileID: String,
        policyAllowed: Bool = true,
        policyCheck: (@MainActor () -> Bool)? = nil,
        content: AddonContentIdentity,
        video: AddonVideoIdentity,
        locator: AddonActivityLocator
    ) {
        self.service = service
        self.sessionID = sessionID
        self.profileID = profileID
        self.policyAllowed = policyAllowed
        self.policyCheck = policyCheck
        self.content = content
        self.video = video
        self.locator = locator
    }

    private var isPolicyCurrentlyAllowed: Bool {
        policyAllowed && (policyCheck?() ?? true)
    }

    public func emitPlay(positionSeconds: Double, durationSeconds: Double, occurredAt: UInt64? = nil) {
        guard !ended, !started, let service, isPolicyCurrentlyAllowed else { return }
        started = true
        sequence += 1
        let now = occurredAt ?? AddonActivityEvent.nowMillis()
        lastPlayingEmitAt = now
        service.capture(
            profileID: profileID, policyAllowed: true,
            kind: .play, content: content, video: video, locator: locator,
            positionMillis: AddonActivityEvent.millis(fromSeconds: positionSeconds),
            durationMillis: AddonActivityEvent.millis(fromSeconds: durationSeconds),
            eventID: "\(sessionID):\(sequence):play", occurredAt: now
        )
    }

    public func emitProgress(
        state: AddonActivityProgressState,
        positionSeconds: Double,
        durationSeconds: Double,
        force: Bool = false,
        occurredAt: UInt64? = nil
    ) {
        guard !ended, let service else { return }
        guard isPolicyCurrentlyAllowed else {
            if state == .stopped { ended = true }
            return
        }
        let now = occurredAt ?? AddonActivityEvent.nowMillis()
        if !started {
            if state == .stopped { return }
            emitPlay(positionSeconds: positionSeconds, durationSeconds: durationSeconds, occurredAt: now)
            if state == .playing { return }
        }
        if state == .playing, !force,
           let lastPlayingEmitAt,
           now.saturatingDelta(from: lastPlayingEmitAt) < Self.playingProgressIntervalMillis {
            return
        }
        if state == .playing {
            lastPlayingEmitAt = now
        } else if state == .paused {
            lastPlayingEmitAt = nil
        }
        if state == .stopped { ended = true }
        sequence += 1
        service.capture(
            profileID: profileID, policyAllowed: true,
            kind: .progress, content: content, video: video, locator: locator,
            state: state,
            positionMillis: AddonActivityEvent.millis(fromSeconds: positionSeconds),
            durationMillis: AddonActivityEvent.millis(fromSeconds: durationSeconds),
            eventID: "\(sessionID):\(sequence):progress:\(state.rawValue)", occurredAt: now
        )
    }

    public func emitCompletion(positionSeconds: Double, durationSeconds: Double, occurredAt: UInt64? = nil) {
        guard !ended, let service else { return }
        ended = true
        guard isPolicyCurrentlyAllowed else { return }
        sequence += 1
        service.captureCompletion(
            profileID: profileID,
            video: video,
            locator: locator,
            positionMillis: AddonActivityEvent.millis(fromSeconds: positionSeconds),
            durationMillis: AddonActivityEvent.millis(fromSeconds: durationSeconds),
            eventPrefix: "\(sessionID):\(sequence)",
            occurredAt: occurredAt
        )
    }

    public func end(positionSeconds: Double, durationSeconds: Double, occurredAt: UInt64? = nil) {
        guard !ended else { return }
        if started {
            emitProgress(
                state: .stopped, positionSeconds: positionSeconds,
                durationSeconds: durationSeconds, force: true, occurredAt: occurredAt
            )
        } else {
            ended = true
        }
    }
}

private extension UInt64 {
    func saturatingDelta(from older: UInt64) -> UInt64 {
        self >= older ? self - older : 0
    }
}
