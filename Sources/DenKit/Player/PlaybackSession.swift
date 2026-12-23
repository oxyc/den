import Foundation

/// The decisions of one playback session, made once for both native players.
///
/// The tvOS player (`PlayerModel`) and the touch player (`MobileNativePlayerSession`) each used to decide for
/// themselves which release to try next, what a ticket's answer before opening meant, how long a source may take
/// to start, and what to say when nothing worked. They drifted, and every drift was a user-visible bug: a dead
/// ticket moved on on tvOS and spun on the iPhone, a downloading ticket waited on one and was handed to the engine
/// on the other. Each app now feeds its events to this value and performs the step it returns; only the
/// presentation, the engine adapter and what a platform can do (a download-wait screen) stay in the app.
///
/// Pure by design: no clock, no network, no engine. Elapsed time and every answer arrive as inputs.
public struct PlaybackSession: Sendable, Equatable {
    /// What the session knows about one source before it plays.
    public struct Candidate: Sendable, Equatable {
        /// What the source list said about it. Automatic moves land on ready candidates first, then on ones that
        /// reported nothing (`SourceAvailability.Readiness.movesAutomatically`); never on one that needs preparing.
        public let readiness: SourceAvailability.Readiness
        public let sizeBytes: Int?
        /// For the log line only: the source's codec and container tokens, never a name or an address.
        public let codec: String?
        public let container: String?

        public init(readiness: SourceAvailability.Readiness, sizeBytes: Int? = nil, codec: String? = nil,
                    container: String? = nil) {
            self.readiness = readiness
            self.sizeBytes = sizeBytes
            self.codec = codec
            self.container = container
        }

        /// A candidate known to be ready, or known to need preparing.
        public init(isReady: Bool, sizeBytes: Int? = nil, codec: String? = nil, container: String? = nil) {
            self.init(readiness: isReady ? .ready : .preparable, sizeBytes: sizeBytes, codec: codec,
                      container: container)
        }

        /// Ready to play without preparation, as the source list reported it. A source that reported nothing is not.
        public var isReady: Bool { readiness == .ready }

        /// Which delivery path a rate measured on this source describes (`Rates`): anything but a source that
        /// needed preparing is served the way a ready one is.
        var usesReadyRate: Bool { readiness != .preparable }
    }

    /// Why a session stopped trying, and what the viewer is told.
    public enum EndReason: Sendable, Equatable {
        /// Every ready source failed to open or play.
        case noPlayableSource
        /// The last ready source opened but never showed a frame or moved its playhead.
        case didNotStart
        /// The last ready source is no longer available.
        case releaseUnavailable
        case rateLimited
        case sourceServiceUnreachable
        case engineUnavailable
        /// A source that played froze, its reloads ran out, and no source was left to move to (`stalled`).
        case stalled
        /// The same, on a source whose bytes arrive but whose software decode can't keep up.
        case decodeTooSlow
        /// The service answered that the last source left can't be delivered (a dead ticket), or the viewer moved
        /// past the last one.
        case unavailable

        /// Every source this session had was tried and none could be delivered: the title, not one release, is
        /// what can't play right now. The player shows its end state ("<Title> isn't available to play right now",
        /// with Choose a source and Add to watchlist) rather than a release-level error.
        public var isTitleUnavailable: Bool {
            switch self {
            case .noPlayableSource, .didNotStart, .releaseUnavailable, .unavailable: true
            case .rateLimited, .sourceServiceUnreachable, .engineUnavailable, .stalled, .decodeTooSlow: false
            }
        }

        public var message: String {
            switch self {
            case .unavailable: "Not available to play right now"
            case .noPlayableSource: "Couldn’t play — no source worked. Try another source."
            case .didNotStart: "This release didn’t start playing."
            case .releaseUnavailable: "This release is no longer available."
            case .rateLimited: "The source service is limiting requests right now. Wait a minute and try again."
            case .sourceServiceUnreachable: "Couldn’t reach the source service. Try again, or pick another source."
            case .engineUnavailable: "Couldn’t start the player. Restart Den and try again."
            case .stalled: "Playback stalled and no other source worked. Try another source."
            case .decodeTooSlow:
                "This release needs software decoding this device can’t keep up with. Pick a different source."
            }
        }

        public var logName: String {
            switch self {
            case .noPlayableSource: "no playable source"
            case .didNotStart: "did not start"
            case .releaseUnavailable: "release unavailable"
            case .rateLimited: "source rate-limited"
            case .sourceServiceUnreachable: "source service unreachable"
            case .engineUnavailable: "player engine unavailable"
            case .stalled: "stalled mid-playback"
            case .decodeTooSlow: "software decode too slow"
            case .unavailable: "no source deliverable"
            }
        }
    }

    /// What the app does next.
    public enum Step: Sendable, Equatable {
        /// Hand the current candidate to the engine.
        case open
        /// Load this candidate instead.
        case next(Int)
        case end(EndReason)
    }

    public struct Decision: Sendable, Equatable {
        public let step: Step
        /// Remember the current source as dead (only for ready sources).
        public let condemnsCurrent: Bool

        public init(_ step: Step, condemnsCurrent: Bool = false) {
            self.step = step
            self.condemnsCurrent = condemnsCurrent
        }

        public var logName: String {
            let step = switch self.step {
            case .open: "open"
            case .next(let index): "next candidate \(index + 1)"
            case .end(let reason): "end (\(reason.logName))"
            }
            return condemnsCurrent ? "\(step), marking it dead" : step
        }
    }

    public let candidates: [Candidate]
    public private(set) var index = 0
    /// The title's runtime, once known: a release's size over it is the rate the release needs.
    public var runtime: TimeInterval?
    /// What earlier plays proved (`DeliveryRateStore.ceiling`); nil is no evidence, never zero.
    public var storedRates: Rates
    /// What this session measured from the origin. It always wins over `storedRates`: a stored 115 Mbps from
    /// last week says nothing once tonight's first seconds came in at 9.
    public internal(set) var measuredRates = Rates()
    /// When the current candidate's origin delivery is judged from, and its origin byte count then
    /// (`originDelivered`). Cleared once judged, so each load is measured once.
    var deliveryWindow: OriginSample?
    /// What the forward buffer did since `deliveryWindow` began, which says whether its rate can be a shortfall.
    var windowBuffer = WindowBuffer()
    /// The engine's measured bitrate of what this load has played (`sample`), nil until it has played something.
    public internal(set) var playedMbps: Double?
    /// Every candidate loaded this session. No automatic move goes back to one: a source that already failed
    /// fails again, and each repeat is another black screen (two of the Dexter evening's five loads were repeats).
    public private(set) var tried: Set<Int> = [0]
    /// Automatic moves made because a source was too slow (`switchForSpeed`), this session.
    public internal(set) var speedSwitches = 0
    /// Candidates an automatic pick moved past because their audio was only in a language nobody asked for
    /// (`audioUnsuitable`), in the order they were judged.
    public internal(set) var audioSkipped: [Int] = []
    /// Candidates the viewer chose themselves (a source-list pick, the release last played, an in-player switch):
    /// no automatic judgement about audio moves off them.
    public var viewerChosen: Set<Int> = []
    /// The last origin byte count and buffer seen, for `isFilling`.
    var lastFill: FillSample?
    /// Origin bytes arrived and the buffer grew over the last `fillInterval`: a source that is getting there.
    public internal(set) var isFilling = false
    /// The buffer fell by more than `drainTolerance` over the last `fillInterval`: the picture is eating its lead.
    public internal(set) var isDraining = false
    /// Since when playback has run normally, for hiding the delivery status (`bufferStatus`); nil while the
    /// picture waits, is paused, holds or drains its buffer.
    var playingNormallySince: TimeInterval?
    /// Origin byte counts over the last `rateWindow`, for `arrivingMbps`.
    var originSamples: [OriginSample] = []
    /// This load's startup judgement found the origin short of what the release needs (`originDelivered`).
    public internal(set) var loadIsShort = false
    /// This load was opened with the whole-source window (`readAheadSegments`).
    public internal(set) var readsWholeSource = false
    /// The current source's in-place reload budget for a mid-playback stall (`stalled`).
    var stallRecovery = PlaybackFallback.StallRecovery()
    /// The current freeze is being waited out over a full buffer (`stalled`), so that wait is announced once.
    var waitingOnBufferedFreeze = false
    /// The hold after an underrun in progress (`holdToBuffer`), nil when none is.
    var hold: Hold?
    /// A hold on this load ran out without the buffer reaching its target: the engine isn't reading while held,
    /// so holding again would only stop the picture for nothing.
    var holdGaveUp = false

    public init(candidates: [Candidate], runtime: TimeInterval? = nil, storedRates: Rates = Rates()) {
        self.candidates = candidates
        self.runtime = runtime
        self.storedRates = storedRates
    }

    public var current: Candidate? { candidates.indices.contains(index) ? candidates[index] : nil }

    /// Load `index` next. Every load goes through here: an automatic move, a deliberate pick, a reload.
    public mutating func move(to index: Int) {
        self.index = index
        tried.insert(index)
        deliveryWindow = nil
        windowBuffer = WindowBuffer()
        playedMbps = nil
        lastFill = nil
        isFilling = false
        isDraining = false
        playingNormallySince = nil
        originSamples = []
        loadIsShort = false
        readsWholeSource = false
        stallRecovery = PlaybackFallback.StallRecovery()
        waitingOnBufferedFreeze = false
        hold = nil
        holdGaveUp = false
    }

    /// A candidate an automatic move may land on: ahead of the current one, ready or reporting nothing, and not
    /// loaded before.
    func movable(_ i: Int) -> Bool { i > index && candidates[i].readiness.movesAutomatically && !tried.contains(i) }

    // MARK: - The ladder

    /// The candidate an automatic move lands on: the first ready release after the current one that plays
    /// through at the rate the link has proven (`nextFitting`), else the next ready one, else the next that reported
    /// no readiness, or nil when the rest would each start a download. Ready always comes before unreported: an
    /// automatic move never picks a source that may not be deliverable while one that is waits further down. The
    /// ranking puts quality first, so the first that fits is the best that fits.
    public func nextReady() -> Int? {
        nextFitting()
            ?? PlaybackFallback.nextReadyIndex(after: index, isReady: { movable($0) && candidates[$0].isReady },
                                               count: candidates.count)
            ?? PlaybackFallback.nextReadyIndex(after: index, isReady: movable, count: candidates.count)
    }

    /// The ticket answered that the current source can't be delivered (`PlayTicketAnswer.dead`). No wait can help,
    /// so the next source is tried at once and this one is remembered as dead: a ready or unreported one first, and
    /// when the source that died was itself one being prepared, the next that needs preparing too (that wait was
    /// already accepted). With nothing left, the title is unavailable.
    public func ticketDead() -> Decision {
        let next = nextReady() ?? (current?.readiness == .preparable ? nextPreparable : nil)
        if let next { return Decision(.next(next), condemnsCurrent: true) }
        return Decision(.end(.unavailable), condemnsCurrent: true)
    }

    /// The viewer asked for another source while this one prepares with no progress. Their request is consent to
    /// wait, so after every ready or unreported source a later one that needs preparing is offered too; never one
    /// that can't be delivered, and never one already tried. Nothing left ends the session as unavailable. The
    /// source left behind is not marked dead: it may still finish preparing.
    public func tryAnother() -> Decision {
        if let next = nextReady() ?? nextPreparable { return Decision(.next(next)) }
        return Decision(.end(.unavailable))
    }

    /// The first untried source after the current one that needs preparing.
    private var nextPreparable: Int? {
        candidates.indices.first { i in i > index && candidates[i].readiness == .preparable && !tried.contains(i) }
    }

    /// One answer from the current source's play ticket, `waited` seconds after it was first asked.
    public enum TicketStep: Sendable, Equatable {
        /// Hand the ticket to the engine.
        case open
        /// Ask again after `delay`; show `preparing` meanwhile.
        case wait(Duration, SourceAvailability.Preparing)
        /// Stop asking and perform this.
        case decide(Decision)
    }

    /// What to do with a play ticket's answer before the engine opens it. Both players poll a ticket through this:
    /// a dead answer moves on at once, a preparing one waits until its deadline (`stillPreparing`).
    public func ticketAnswered(_ answer: PlayTicketAnswer, waited: TimeInterval) -> TicketStep {
        switch answer {
        case .open:
            return .open
        case .dead:
            return .decide(ticketDead())
        case .preparing(let progress, let retryAfter):
            if let decision = stillPreparing(waited: waited) { return .decide(decision) }
            return .wait(.seconds(max(retryAfter ?? 0, PlayTicket.pollInterval)),
                         SourceAvailability.Preparing(progress: progress, waited: waited))
        }
    }

    /// Ready candidates still ahead of the current one.
    public var readyAlternatives: Int {
        candidates.indices.filter(movable).count
    }

    /// Multiplier on every give-up timeout for the current candidate (`PlaybackFallback.patience`).
    public var patience: Double { PlaybackFallback.patience(alternatives: readyAlternatives) }

    // MARK: - Failure before the first frame

    /// The current candidate failed to open, or failed before it played.
    public mutating func failed(_ failure: PlaybackFailure?) -> Decision {
        switch PlaybackFallback.response(to: failure) {
        case .waitForService:
            return Decision(.end(.rateLimited))
        case .skip:
            return skip(condemn: false, otherwise: .noPlayableSource)
        case .condemn:
            return skip(condemn: condemnable, otherwise: .noPlayableSource)
        }
    }

    /// The current candidate never started within `startDeadline`. Carries no classification, so it keeps the
    /// unclassified verdict.
    public mutating func startTimedOut() -> Decision {
        skip(condemn: condemnable, otherwise: .didNotStart)
    }

    /// Whether a failure of the current candidate marks it dead: anything but a source the list said needs
    /// preparing, whose failure may only mean its download has not finished.
    private var condemnable: Bool { current.map { $0.readiness != .preparable } ?? false }

    /// How long a source that was not listed ready may answer "still preparing" before it opens: a deliberate pick
    /// of a release the debrid has to fetch first. Generous, because a big release on a slow swarm takes long.
    public static let preparingDeadline: TimeInterval = 30 * 60

    /// The current candidate's ticket has answered "still preparing" (`PlayTicketAnswer.preparing`) for `waited`
    /// seconds; nil keeps waiting. Only a source the list said needs preparing gets `preparingDeadline`: one listed
    /// ready, or listed with no readiness, gets its start deadline, since a source still being added after that is
    /// not the instant start it was taken for. Moving on never marks it dead: the release is downloading, not gone.
    public func stillPreparing(waited: TimeInterval) -> Decision? {
        let deadline = current?.readiness == .preparable ? Self.preparingDeadline : startDeadline
        guard waited >= deadline else { return nil }
        return skip(condemn: false, otherwise: .didNotStart)
    }

    private func skip(condemn: Bool, otherwise reason: EndReason) -> Decision {
        if let next = nextReady() { return Decision(.next(next), condemnsCurrent: condemn) }
        return Decision(.end(reason), condemnsCurrent: condemn)
    }

    // MARK: - Start timeout

    /// How long an opened source may go without a frame or a moving playhead, before patience.
    public static let startTimeout: TimeInterval = 30

    /// The start timeout for the current candidate: longer the fewer ready releases are left behind it.
    public var startDeadline: TimeInterval { Self.startTimeout * patience }

    /// Whether the current candidate has used up its time to start. `elapsed` comes from a clock the caller
    /// re-anchors while paused, so time spent paused never counts; a paused, ended or failed engine is judged by
    /// its own path, not this one. `started` is a rendered frame or a moving playhead. A source still filling
    /// (`isFilling`) is given up to `fillingDeadline` instead: bytes arriving into a growing buffer is a slow
    /// start, not a dead one.
    public func hasTimedOutStarting(state: PlaybackState, started: Bool, elapsed: TimeInterval) -> Bool {
        let deadline = isFilling ? max(startDeadline, Self.fillingDeadline) : startDeadline
        guard !started, elapsed >= deadline else { return false }
        switch state {
        case .idle, .loading, .buffering, .playing: return true
        case .paused, .ended, .failed: return false
        }
    }

    // MARK: - Authority

    /// Whether a session keeps the authority it started with. Only a changed metadata authority (a profile or
    /// policy change, a replaced library) ends it; a control sync refreshes preferences under the same revision
    /// and must never close the player (#1070).
    public static func retainsAuthority(expectedRevision: Int, currentRevision: Int) -> Bool {
        expectedRevision == currentRevision
    }

    // MARK: - Address

    /// Where the engine opens `url`, and the ticket is asked: the address its service answered on from here, with
    /// that route's own headers. Admission asks exactly what the engine will open, or the two can see different
    /// answers (a public name that doesn't serve `/den`, a LAN address that does).
    public static func route(_ url: URL, headers: [String: String]?,
                             routes: OriginRoutes = .shared) -> (url: URL, headers: [String: String]?) {
        let routed = routes.routed(url)
        var merged = headers ?? [:]
        for (name, value) in routed.headers ?? [:] { merged[name] = value }
        return (routed.url, merged.isEmpty ? nil : merged)
    }

    // MARK: - Diagnostics

    /// The current candidate for the device log: position and facts, never a URL or release name.
    public func describeCurrent() -> String {
        guard let current else { return "candidate \(index + 1)/\(candidates.count) missing" }
        let size = current.sizeBytes.map { "\($0 / 1_048_576)MiB" } ?? "unknown"
        return "candidate \(index + 1)/\(candidates.count) readiness=\(current.readiness) "
            + "codec=\(current.codec ?? "unknown") container=\(current.container ?? "unknown") "
            + "size=\(size)"
    }

    /// The shape of the choice at start: how many are ready, and how heavy the sources run.
    public var describeCandidates: String {
        let ready = candidates.filter(\.isReady).count
        let unknown = candidates.filter { $0.readiness == .unknown }.count
        let preparable = candidates.filter { $0.readiness == .preparable }.count
        let known = candidates.compactMap(\.sizeBytes).sorted()
        let span = known.isEmpty ? "sizes unknown"
            : "\(known[0] / 1_048_576)–\(known[known.count - 1] / 1_048_576) MiB"
        var counts = "\(ready) ready"
        if unknown > 0 { counts += ", \(unknown) readiness unknown" }
        if preparable > 0 { counts += ", \(preparable) need preparing" }
        return "\(candidates.count) candidate source(s) — \(counts), \(span)"
    }

    /// An engine's classification for the log: its stable token and code, never its message (which can quote the
    /// address it failed on).
    public static func describe(_ failure: PlaybackFailure?) -> String {
        failure.map { "\($0.kind)#\($0.code.map(String.init) ?? "-")" } ?? "none"
    }
}
