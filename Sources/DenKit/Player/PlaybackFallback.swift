import Foundation

/// Auto-fallback decision (CC-06): on a
/// load-fail/stall, advance to the next-ranked source; when exhausted, surface an
/// actionable error. Pure + tested; `PlayerModel` drives the actual engines.
public enum PlaybackFallback {
    /// The next candidate after `index` that is **ready to play**, or nil when none is.
    ///
    /// An automatic move — a dead link, a takedown, a bitrate escape — must never land the viewer in a
    /// debrid download. Ranking puts every ready source above every unready one, so "no ready source ahead"
    /// means the rest of the list would each queue a download and fail identically; stopping with an error
    /// the viewer can act on beats silently starting a wait they didn't ask for. Choosing a source that
    /// downloads first is a decision only a deliberate tap can make.
    public static func nextReadyIndex(after index: Int, isReady: (Int) -> Bool, count: Int) -> Int? {
        var candidate = index + 1
        while candidate < count {
            if isReady(candidate) { return candidate }
            candidate += 1
        }
        return nil
    }

    /// Whether a playback state warrants falling back to the next source.
    public static func shouldFallback(on state: PlaybackState) -> Bool {
        if case .failed = state { return true }
        return false
    }

    /// What to do about a source that failed, given why.
    public enum FailureResponse: Equatable, Sendable {
        /// The source itself is bad: remember it dead and move on.
        case condemn
        /// The service is metering us. Stop without walking the list or condemning sources.
        case waitForService
        /// This device couldn't play it; the source may be fine elsewhere. Move on without condemning it.
        case skip
    }

    /// Map the engine's classification of a failure to a neutral response.
    public static func response(to failure: PlaybackFailure?) -> FailureResponse {
        guard let failure else { return .condemn }
        switch failure.kind {
        case "sourceRateLimited":
            return .waitForService
        case "sourceRefused":
            switch failure.code {
            case 401, 403: return .condemn
            case let code? where code >= 500: return .skip
            default: return .condemn
            }
        case "sourceOpenFailed" where failure.domain == NSURLErrorDomain
            && transientNetworkCodes.contains(failure.code ?? 0):
            return .skip
        case "audioBridgeProducedNoOutput", "softwarePipelineFailed", "masterPlaylistRejected",
             "noPlayableTrackWithinBudget", "dolbyVisionRequiresHardware":
            return .skip
        default:
            return .condemn
        }
    }

    /// URL-loading errors that describe the path to the server, not the file on it.
    private static let transientNetworkCodes: Set<Int> = [
        NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost,
        NSURLErrorNotConnectedToInternet, NSURLErrorDNSLookupFailed, NSURLErrorCannotFindHost,
    ]

    /// A source that is obviously not the title asked for, by its total runtime alone: an upstream
    /// takedown notice ("removed for copyright"), a sample/trailer file, or the wrong item out of a pack.
    /// Detected only once the source is **actually playing**, so a partial duration reported during
    /// buffering can't false-positive.
    ///
    /// Two rules. `floor` catches a clip too short to be any feature at all. `expectedRuntime` — the
    /// title's own runtime, when known — catches the ones the floor can't: an 8-minute file served for a
    /// 45-minute episode is a perfectly plausible video and a completely wrong one. `tolerance` is
    /// deliberately loose (half the expected length) because listed runtimes are rounded, exclude adverts,
    /// and vary per cut — only a file that cannot be the title should be rejected here.
    public static func isWrongLength(duration: TimeInterval, state: PlaybackState,
                                     expectedRuntime: TimeInterval? = nil,
                                     floor: TimeInterval = 90, tolerance: Double = 0.5) -> Bool {
        guard case .playing = state, duration > 0 else { return false }
        if duration < floor { return true }
        guard let expectedRuntime, expectedRuntime > 0 else { return false }
        return duration < expectedRuntime * tolerance
    }

    /// Whether playback finished **naturally** (reached the end) rather than being stopped for a
    /// fallback/exit. `.ended` near the end of a known-duration stream is a real finish; `.ended`
    /// early (e.g. we stopped the backend to try the next source) is not.
    ///
    /// Nor is an end that arrives just after a seek, well short of the duration: a truncated link ends the
    /// moment the viewer seeks past what it holds, and at 92% that read as finishing — the episode was
    /// marked watched and the next one auto-played. `sinceSeek` is time since the last seek.
    /// A playhead that has reached the duration and stopped there is also a finish, whatever the state says.
    /// Some sources never report `.ended` at all: the producer hits EOF, the picture holds on the final frame
    /// and the state stays `.playing` — which the stall ladder reads as a frozen picture and answers with a
    /// reload and then another source, on a stream that had simply run out. Stopping is required as well as
    /// arriving, so the last second of a stream that is still moving is not called an end.
    ///
    /// `frozenFor` must come from a clock that a PAUSE does not re-anchor. A stream that runs out pauses
    /// itself — AVPlayer does at EOF, and the backend reports `.paused` — so a clock anchored to now on every
    /// paused tick reports a still picture as still moving, and this can never fire on the route needing it.
    public static func isEndOfPlayback(state: PlaybackState, duration: TimeInterval,
                                       time: TimeInterval, sinceSeek: TimeInterval = .infinity,
                                       frozenFor: TimeInterval = 0) -> Bool {
        guard duration > 0 else { return false }
        if time >= duration - endSlack, frozenFor >= endFreeze { return true }
        guard case .ended = state else { return false }
        if sinceSeek < 30, duration - time > 60 { return false }
        return time / duration >= 0.9
    }

    /// How near the duration counts as having arrived at it. Public because the caller logs the arrival
    /// itself, and a second copy of the number there would be free to drift from this one.
    public static let endSlack: TimeInterval = 1.5
    /// How long the playhead must sit there before "at the end" becomes "finished".
    private static let endFreeze: TimeInterval = 3

    /// The underrun timestamps still inside the health window.
    ///
    /// The lighter-source escape used to count underruns over a source's whole life, so four dips spread
    /// across a two-hour film retired a release that was sustaining fine. Only a cluster says the link can't
    /// carry it.
    public static func recentUnderruns(_ times: [Date], now: Date, window: TimeInterval = 600) -> [Date] {
        times.filter { now.timeIntervalSince($0) <= window }
    }

    /// A source that never reached playback within `timeout` — an expired/dead URL hangs
    /// in loading/buffering rather than cleanly failing, which `shouldFallback` misses.
    public static func isStalled(state: PlaybackState, elapsed: TimeInterval,
                                 timeout: TimeInterval = 30) -> Bool {
        guard elapsed >= timeout else { return false }
        switch state {
        case .idle, .loading, .buffering: return true
        case .playing, .paused, .ended, .failed: return false
        }
    }

    /// A **post-confirmation** stall: a stream that WAS playing has now had its playhead frozen for
    /// `timeout` while it should be advancing. (Pre-confirm hangs use `isStalled` + the next-source
    /// path; this is the mid-playback frozen-frame case VX-07 recovers.)
    public static func isPostConfirmStall(playheadFrozenFor: TimeInterval, timeout: TimeInterval = 8) -> Bool {
        playheadFrozenFor >= timeout
    }

    /// How long a confirmed stream's playhead may sit frozen before the recovery ladder fires. A frozen
    /// playhead is NOT always a dead source: a big/slow file (a 4K remux over Wi-Fi) can spend many seconds
    /// (re)buffering while data is still arriving, and reconnecting/skipping it then drops the user off a
    /// source that was about to catch up. So gate the tight timeout on whether the network pipe has actually
    /// gone dry — `frozen` when nothing is arriving (a dead link / decoder freeze), the longer `buffering`
    /// window while data still flows.
    public static func stallTimeout(networkActive: Bool,
                                    frozen: TimeInterval = 8, buffering: TimeInterval = 30) -> TimeInterval {
        networkActive ? buffering : frozen
    }

    /// Multiplier on every "give up on this source" timeout, from how many ready alternatives are left
    /// **after** the current one.
    ///
    /// Reconnecting or switching costs the viewer their place, and that cost only buys something when
    /// there is somewhere better to go. With a deep list, moving on quickly is the right trade. With one
    /// alternative it is worth waiting twice as long first, and with none the stream in hand is the only
    /// stream there is — waiting out a slow pipe always beats tearing down the one thing that plays.
    public static func patience(alternatives: Int) -> Double {
        switch alternatives {
        case 0: return 4
        case 1: return 2
        default: return 1
        }
    }

    /// Whether a buffer drain counts toward the health escape (the "this source keeps buffering, switch
    /// to a lighter one" rule).
    ///
    /// Only drains during *steady playback* count. A seek necessarily empties the forward buffer and
    /// refilling it takes seconds, so counting those would let four ordinary scrubs retire a stream that
    /// was playing perfectly — the escape exists for a source that cannot sustain, not for the cost of
    /// moving the playhead. `sinceSeek` is time since the last seek was issued; pass `.infinity` when
    /// none has happened.
    public static func countsAsUnderrun(bufferSeconds: Double?,
                                        alreadyStarved: Bool,
                                        sinceSeek: TimeInterval,
                                        seekGrace: TimeInterval = 5) -> Bool {
        // A nil buffer reading means "unknown", not "empty" — never escalate on missing telemetry.
        let dry = (bufferSeconds ?? .greatestFiniteMagnitude) < 0.5
        // Rising edge only: one continuous starve is one underrun, not one per telemetry sample.
        return dry && !alreadyStarved && sinceSeek > seekGrace
    }

    /// The mid-playback stall-recovery ladder (VX-07): try an in-place reload up to `maxReloads` times,
    /// then escalate to the next-ranked source (preserving position), then surface an error when the
    /// list is exhausted. Pure + tested; `PlayerModel` performs the effects and resets on recovery.
    public struct StallRecovery: Equatable, Sendable {
        public private(set) var reloadAttempts = 0
        public let maxReloads: Int
        /// The in-place budget when there is no source to escalate to. Far larger, because the escalation
        /// this budget exists to reach doesn't exist: ending the film is the only other move, and a lone
        /// source that stalls is much more often a slow pipe than a dead link. Keep nursing it.
        public let maxReloadsAlone: Int
        public init(maxReloads: Int = 2, maxReloadsAlone: Int = 6) {
            self.maxReloads = maxReloads
            self.maxReloadsAlone = maxReloadsAlone
        }

        public enum Action: Equatable, Sendable {
            case reload          // in-place reloadAtCurrentPosition
            case nextSource      // escalate, resume at the current position
            case error           // reloads exhausted AND no source left
        }

        /// Decide + advance: reload while under budget, else the next source (or error if none). Counts
        /// each reload so a persistently-dead stream escalates promptly — but which budget applies depends
        /// on whether escalating is even possible (see `maxReloadsAlone`).
        ///
        /// `reloadCanHelp: false` skips the in-place rungs entirely. Reloading re-fetches the stream, so it
        /// only ever fixes a stall caused by the bytes. When the bytes are arriving and the frames still
        /// aren't (a software-decoded release this device can't sustain), every reload is a fresh copy of a
        /// problem that was never in the transport — it just makes the viewer watch "Reconnecting…" on a
        /// loop. Go straight to a release that can decode, or say so.
        public mutating func nextAction(hasNextSource: Bool, reloadCanHelp: Bool = true) -> Action {
            if reloadCanHelp, reloadAttempts < (hasNextSource ? maxReloads : maxReloadsAlone) {
                reloadAttempts += 1
                return .reload
            }
            return hasNextSource ? .nextSource : .error
        }

        /// Reset once playback resumes cleanly, so a later unrelated stall gets a fresh reload budget.
        public mutating func recovered() { reloadAttempts = 0 }
    }
}
