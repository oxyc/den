import DenKit
import Foundation
import Observation
import UIKit
// swiftlint:disable file_length

/// Drives playback for the player screen (M2-04) + auto-fallback (CC-06). Routes each
/// candidate to its engine (AVPlayer/AetherEngine), plays it, surfaces progress + state, and
/// on a load failure/stall **auto-advances to the next-ranked source** (the #1
/// reliability gap, SPEC). When candidates are exhausted it shows an actionable error.
@MainActor
@Observable
final class PlayerModel {
    var state: PlaybackState = .idle { didSet { syncHearthHeartbeat() } }
    var progress = PlaybackProgress(time: 0, duration: 0) { didSet { refreshActiveSkip() } }
    var activeSkip: SkipSegment?   // the Skip button's segment, stored so a view observes it, not the playhead
    var errorMessage: String?
    /// A terminal manual A/V re-sync failure can be retried against the same source from the recovery screen.
    var canRetryResync = false
    /// Set when the stream reaches its natural end, so the view can dismiss (no black-frame trap).
    var finished = false
    /// True once a stream is confirmed playable (plausible length). Stays false while cycling past
    /// dead/takedown sources, so the view keeps a cover over their brief frames (no flashing).
    /// By convention only the watchdog tick in `PlayerModel+Watchdog` raises it; the compiler cannot enforce
    /// that, since the watchdog lives in another file and an `internal(set)` on an internal property is a no-op.
    var videoConfirmed = false
    var switchingDecoder = false   // the engine is changing decoder (`PlayerBackend.isSwitchingDecoder`)
    /// A transient notice for the player UI (e.g. an auto-skipped dead source).
    var toastMessage: String?
    /// Semantic re-sync notice retained so a live profile-language replacement can redraw it in place.
    @ObservationIgnored var resyncNotice: PlayerResyncNotice?
    /// Bumped each time `toastMessage` is set, so a scheduled auto-dismiss only clears the latest one.
    @ObservationIgnored var toastGeneration = 0
    /// Set by `stop()`; a stopped model plays nothing again.
    @ObservationIgnored private(set) var isStopped = false
    /// Only the newest manual request may publish. Source replacement/exit are fenced separately by `generation`.
    @ObservationIgnored var manualResyncSequence: UInt64 = 0
    @ObservationIgnored var manualResyncInFlight = false
    /// Updated by the live SwiftUI environment; completion and the watchdog read it only when publishing.
    @ObservationIgnored var resyncLocale = Locale.current
    /// UI hosts use this one-shot seam to remove expensive native chrome before the backend tears down.
    @ObservationIgnored var prepareUIForStop: (() -> Void)?
    /// SkipDB segments for what's playing (set by the view); drive `activeSkip` and, with `autoSkip`, auto-skip.
    var skipSegments: SkipSegments = .none { didSet { refreshActiveSkip() } }
    /// Skip intros/recaps/credits automatically as the playhead enters them (Settings → Playback). Set by the view.
    var autoSkip = false
    /// A reversible auto-skip: the Skip action counts down this segment before `maybeAutoSkip` skips it. Advances
    /// with the same watchdog ticks that decide when the skip fires.
    var autoSkipPrompt: AutoSkipPolicy.Prompt?
    /// An outro that lands at the end is useful only when the player can advance to another episode. Intros and
    /// outros that land on remaining content do not depend on this flag.
    var allowsEndSkip = false { didSet { refreshActiveSkip() } }
    /// The countdown, cancellations and skips of this play (shared with the touch player).
    @ObservationIgnored var autoSkipPolicy = AutoSkipPolicy()
    private(set) var engineKind: EngineKind?
    private(set) var backend: (any PlayerBackend)?
    // One long-lived backend, reused across fallbacks: stop+reload the same instance instead
    // of rebuilding a fresh engine on every expired-link fallback (cheaper, and avoids churn
    // in the engine's decode/render setup).
    var sharedBackend: (any PlayerBackend)?
    /// Test seam: override real backend construction with fakes.
    let makeBackendOverride: (@MainActor (EngineKind) -> any PlayerBackend)?

    // The candidate list and what's known about each source. Internal, not private: `PlayerModel+Sources`
    // picks the next source from them (see that file's note on the split).
    let candidates: [URL]
    /// Per-candidate byte size (from the addon metadata), so the health-escape can pick a genuinely
    /// LIGHTER source (lower bitrate) rather than just the next-ranked one. Missing entries → unknown.
    let sizes: [URL: Int]
    /// Release name per candidate, so a wait can name the source the user chose.
    let streamLabels: [URL: String]
    /// The release FILENAME per candidate, which is what every store keys a memory on.
    var streamFilenames: [URL: String] = [:]
    /// The addon's description of each candidate, for the display criteria written at Play (`+DisplayCriteria`).
    let metadata: [URL: StreamMetadata]
    let hearthPlaybackSources: [URL: HearthPlaybackSource]
    let measurementNeedsPreparation: Set<URL>
    let hearthContinuityID: String?
    @ObservationIgnored let hearthPlayback: HearthPlaybackSessionController?
    @ObservationIgnored var hearthDeliveryURLs: [URL: URL] = [:]
    var hearthAudioTracks: [MediaTrack] = []
    var hearthSubtitleTracks: [MediaTrack] = []
    var hearthTracks: HearthPlaybackTracks?
    @ObservationIgnored var hearthTrackHandles: [Int: String] = [:]
    @ObservationIgnored var hearthRuntime = HearthRuntimeState()
    @ObservationIgnored var openExternalPlaybackAction: @MainActor (URL) -> Void = {
        UIApplication.shared.open($0)
    }
    @ObservationIgnored var ticketAsking = PlayTicketAsking()
    /// The current source's ticket is still preparing (`admitTicket`); nil once it opens, moves on or ends.
    var preparing: SourceAvailability.Preparing?
    /// Why the session stopped trying (`end`), so the screen can tell a title nothing could deliver from a
    /// release-level failure. Cleared with the error by the next load.
    var endReason: PlaybackSession.EndReason?
    let displayPresetter: DisplayCriteriaPresetter
    let startAt: TimeInterval
    private(set) var effectiveStartAt: TimeInterval = 0   // where the CURRENT load resumed to (see `load`)
    let log: DenLog
    /// The ladder, admission, start timeout and end reasons — the same DenKit session the touch player drives.
    /// Unobserved: it takes in every telemetry tick, and the screen observes what it publishes (`index`,
    /// `bufferStatus`), not each sample.
    @ObservationIgnored var playbackSession: PlaybackSession
    /// The candidate playing now. Every load moves the shared session through here, so it and this can never
    /// disagree.
    var index = 0 { didSet { playbackSession.move(to: index) } }
    private var pumpTask: Task<Void, Never>?
    /// Per-session playback health logging (throughput / buffer / decode / drift), so a hitch is
    /// diagnosable after the fact via OSLog / the in-app log ring.
    let telemetryLogger: PlaybackTelemetryLogger
    var lengthChecked = false
    var durationSeen = false
    /// Bumped per load; the pump/watcher carry their generation and bail if it changes, so
    /// a stale watcher can't double-advance against the next backend.
    var generation = 0
    // Internal, not private: the wrong-length check measures its window from it (see `PlayerModel+Stall`).
    var loadStartedAt = Date()
    /// When the engine first reported `.playing` for this source. The no-frame check measures from here, not
    /// from `loadStartedAt`: a slow open and a Dolby Vision switch can use up the whole first-frame deadline
    /// before playback begins, and measured from the load the check condemned a source half a second into it.
    var playingSince: Date?
    /// From `start()` to frame/playhead evidence, fallbacks and waits included; the compatibility backstop does not close it.
    @ObservationIgnored var firstFrameTiming: Perf.Span?
    /// The source last handed to the engine, once any wait or ask before opening it is over (`handOff`).
    var openedStreamIndex: Int?
    /// After a scrub, hold the optimistic position briefly instead of letting the progress
    /// pump snap it back to the pre-seek time while the seek is still landing.
    var holdProgressUntil = Date.distantPast
    /// When the last seek was issued. A seek empties the forward buffer and refilling takes seconds —
    /// far longer than `holdProgressUntil`, which only stops the progress pump snapping the playhead
    /// back — so `PlaybackFallback.countsAsUnderrun` uses this to ignore the resulting drain.
    var lastSeekAt = Date.distantPast
    static let seekSettleGrace: TimeInterval = 5
    // Playback-health self-healing, driven by the telemetry snapshots in the pump.
    var healthStarved = false            // buffer-underrun rising-edge tracker
    var healthUnderruns = 0              // cumulative this session
    var underrunTimes: [Date] = []       // underruns inside the health window — what the lighter-source escape counts
    /// When the current pause began, so it counts against neither the time to start nor the time to a first frame.
    var pausedSince: Date?
    /// Where the last in-app seek was aimed, for re-issuing one whose refill stuck. nil after a transport seek.
    var lastSeekTarget: TimeInterval?
    var seekRefillBuffer: Double = 0
    var seekRefillGrewAt = Date()
    var seekReissues = 0
    /// Reloads of the same source, from a resume point, that never got going.
    var unplayedResumeReloads = 0
    var driftHighSince: Date?            // A/V drift above threshold since…
    var lastAutoResyncAt = Date.distantPast
    // Internal, not private: `PlayerModel+Seeking.noteSeek` re-anchors it when the transport seeks.
    var scrobbleTask: Task<Void, Never>?   // serialised: trackers reject out-of-order scrobbles
    var lastAdvanceAt = Date()                   // ladder patience; reset by reloads, seeks and pauses
    /// When the playhead genuinely last moved. Distinct from `lastAdvanceAt`, which the recovery ladder
    /// re-arms on every reload and while the engine claims to be seeking — so a source that never played
    /// kept postponing the "this isn't starting" prompt with each attempt to rescue it. It took 63s to
    /// appear instead of 12. This one is only ever set by the picture actually advancing.
    var playheadMovedAt = Date()
    var lastPlayheadTime: TimeInterval = -1   // internal: the watchdog tick lives in PlayerModel+Watchdog
    /// When the playhead's VALUE last changed — the same measurement as `playheadMovedAt` except that a pause
    /// does not re-anchor it. The end check reads this one and nothing else does: a stream that reaches its
    /// last frame pauses itself, so the pause-anchored clock reports a still picture as still moving, and
    /// "the playhead has stopped at the duration" was unreachable on the native route.
    var playheadStillSince = Date()
    var lastSeenPlayheadTime: TimeInterval = -1
    /// Whether the playhead reaching the duration has been logged for this source, so the arrival is one line
    /// rather than one every 120 ms.
    var endReachedLogged = false
    private var lastAdvanceTime: TimeInterval = -1
    var stallRecoveringUntil = Date.distantPast   // grace after a reload (its rebuffer isn't a stall)
    /// How far into a stream the wrong-length check may act. Past this the viewer is watching it, so it is
    /// by definition the file they wanted — whatever a listed runtime says.
    static let lengthCheckWindow: TimeInterval = 120
    /// Reveal a stream that never reports a moving playhead anyway, so the black cover can't stick forever (settable for tests).
    var confirmBackstop: TimeInterval = 10
    var neverRenderedHandled = false
    var queuedProbeDone = false
    /// Observable, not computed: the notice depends on the engine's stall phase and the clock, and
    /// SwiftUI tracks neither — so a computed property was never re-evaluated and the notice never
    /// appeared however true its condition became. The watchdog sets this; the view observes it.
    private(set) var readingAheadToResume = false
    var stuckNoticeDismissed = false   // viewer chose to keep waiting; don't re-prompt for this source
    func setReadingAhead(_ value: Bool) { readingAheadToResume = value }
    /// Seconds spent waiting on the read-ahead, so the notice can say how long rather than only that.
    private(set) var readAheadSeconds = 0
    func setReadAheadSeconds(_ value: Int) { readAheadSeconds = value }
    /// Bytes the read-ahead has pulled so far, accumulated from measured throughput, and when that was
    /// last added to. Enough to estimate what's left WITHOUT inventing a rate.
    var readAheadBytes: Double = 0
    var readAheadTickedAt: Date?
    private(set) var readAheadRemaining: String?
    func setReadAheadRemaining(_ value: String?) { readAheadRemaining = value }
    var everRenderedAFrame = false
    /// Whether this source ever actually played, as opposed to merely being loaded. The read-ahead notice
    /// is about a source that never starts, so this disarms it for good once one has.
    var sourceEverPlayed = false
    /// The app went to the background during this session, so the backend may have released its pipeline.
    var wentToBackground = false
    /// When the picture last began advancing without interruption, or nil while it isn't.
    var steadyPlaybackSince: Date?
    /// Throttle for the frozen-while-fetching report — it describes a state that lasts minutes, so once
    /// every half-minute is enough to see it start, persist and end.
    var lastFrozenReportAt = Date.distantPast
    static let frozenReportAfter: TimeInterval = 20
    static let frozenReportInterval: TimeInterval = 30
    /// How long a source must play CONTINUOUSLY before it has proved itself and refreshes the session's
    /// switch budget (`PlaybackSession.provedItself`). A release that frames for a second and stalls again has
    /// proved nothing, and treating that as progress is what let a reload loop run forever.
    static let provingRun: TimeInterval = 60
    /// How far past a load's start point the playhead must reach before that source counts as started.
    static let startedThreshold: TimeInterval = 30
    /// How long the picture must have been still before the stuck prompt is offered.
    static let stuckPromptStillFor: TimeInterval = 12
    var seekGaveUp = false
    var seekingSince: Date?
    /// The first playhead position this source reported, so "has it actually advanced" is answerable. A
    /// resume starts at a large time, so only movement RELATIVE to the first tick is evidence of playback —
    /// and the same baseline is how long this source has actually been watched. Internal: the length check
    /// in `PlayerModel+Stall` measures its window from it.
    var firstTickTime: TimeInterval?
    /// The furthest confirmed playhead this session, so EVERY fallback resumes where the user was — not just
    /// the first switch. `load`'s `resumeAt` param only reaches one hop; a source that then fails to open (or
    /// is a takedown) recursed with no position and restarted from `startAt` (0). This is the durable floor.
    private var resumeFloor: TimeInterval = 0
    /// Latest playback-health snapshot (from the pump), so the stall watchdog can tell a dry pipe (dead link)
    /// from an active (re)buffer of a working-but-slow source.
    var lastTelemetry: PlaybackTelemetry?
    /// Seconds held ahead while the picture waits, and the origin's rate against the release's while it is short —
    /// shown over the picture so the viewer can see what is happening (`updateBufferStatus`). nil shows nothing.
    var bufferStatus: PlaybackSession.BufferStatus?
    /// Slow-stream prompt and quick-switch state, grouped to keep `PlayerModel` compact (see `PlayerModel+Health`).
    var slowStream = SlowStreamPromptState()
    /// How long the picture must have stood still before it counts as waiting for data, so an ordinary start or
    /// a brief seek doesn't flash a status line.
    static let waitingAfter: TimeInterval = 2

    /// The Play on TV request this player was made for (`PlayRoute.results`); nil for a play nobody requested remotely.
    let playResults: PlayResultReporter?

    /// Called with a source URL detected as dead (takedown) so the app can remember it.
    let onDeadStream: ((URL) -> Void)?

    /// Tracker scrobbler (M4-03) — emits start/pause/stop with progress; nil when not connected.
    let scrobbler: (any Scrobbling)?

    /// Per-stream proxyHeaders (debrid; V2-03), keyed by candidate URL.
    let headers: [URL: [String: String]]

    /// Ordered audio-language preference, handed to the engine so the right language plays on the first frame
    /// instead of a reload after playback starts (see `AetherBackend.preferredAudioLanguages`).
    let preferredAudioLanguages: [String]
    /// Immutable session preference used until a viewer makes an exact-session subtitle choice.
    let preferredSubtitleLanguages: [String]

    /// The audio language being heard, reported by the player screen once a track is settled. A reload of the
    /// source (restart, stall reload, fallback) is a fresh engine load that would otherwise open on the file's
    /// default track — on a release whose default is a dub, another language than the one playing.
    @ObservationIgnored var keptAudioLanguage: String?
    /// nil means no in-session override; an empty value means the viewer explicitly turned subtitles off.
    @ObservationIgnored var keptSubtitleLanguages: [String]?

    /// The title's own runtime, so a source can be judged against what it should be. Set by the view once
    /// TMDB resolves it (it can arrive after playback starts — the length check re-runs every tick until it
    /// fires). nil ⇒ only the absolute floor applies, exactly as before. The shared session sizes releases
    /// against the measured rate over it.
    var expectedRuntime: TimeInterval? { didSet { playbackSession.runtime = expectedRuntime } }

    init(candidates: [URL], startAt: TimeInterval = 0, log: DenLog = .shared,
         headers: [URL: [String: String]] = [:],
         sizes: [URL: Int] = [:],
         streamLabels: [URL: String] = [:],
         streamFilenames: [URL: String] = [:],
         metadata: [URL: StreamMetadata] = [:],
         hearthPlaybackSources: [URL: HearthPlaybackSource] = [:],
         sourceReadiness: [URL: SourceListReadiness] = [:],
         measurementNeedsPreparation: Set<URL> = [],
         hearthContinuityID: String? = nil,
         hearthPlayback: HearthPlaybackSessionController? = nil,
         hearthSubtitleLanguages: [String] = [],
         hearthTrackViewer: TrackAutoPick.Viewer? = nil,
         hearthOriginalLanguage: String? = nil,
         preferredAudioLanguages: [String] = [],
         preferredSubtitleLanguages: [String] = [],
         playResults: PlayResultReporter? = nil,
         onDeadStream: ((URL) -> Void)? = nil,
         scrobbler: (any Scrobbling)? = nil, displayPresetter: DisplayCriteriaPresetter? = nil,
         makeBackend: (@MainActor (EngineKind) -> any PlayerBackend)? = nil) {
        self.candidates = candidates
        playbackSession = Self.session(candidates, readiness: sourceReadiness,
                                       needsPreparation: measurementNeedsPreparation, sizes: sizes, metadata: metadata)
        self.metadata = metadata
        self.hearthPlaybackSources = hearthPlaybackSources
        self.measurementNeedsPreparation = measurementNeedsPreparation
        self.hearthContinuityID = hearthContinuityID
        self.hearthPlayback = hearthPlayback
        self.hearthRuntime = HearthRuntimeState(subtitleLanguages: hearthSubtitleLanguages,
                                                trackViewer: hearthTrackViewer,
                                                originalLanguage: hearthOriginalLanguage)
        self.displayPresetter = displayPresetter ?? .shared
        self.sizes = sizes
        self.streamLabels = streamLabels
        self.streamFilenames = streamFilenames
        self.startAt = startAt
        self.log = log
        self.telemetryLogger = PlaybackTelemetryLogger(log: log)
        self.headers = headers
        self.preferredAudioLanguages = preferredAudioLanguages
        self.preferredSubtitleLanguages = preferredSubtitleLanguages
        self.playResults = playResults
        self.onDeadStream = onDeadStream
        self.scrobbler = scrobbler
        self.makeBackendOverride = makeBackend
    }

    /// Everything that must not survive from the source we were just on. Each source is its own attempt:
    /// its own stall watchdog, reload budget, and health history. Carrying the health counters over is how
    /// underruns earned on a source that genuinely couldn't sustain retired the NEXT one on its first dip.
    private func resetPerSourceState(preserveHearthTracks: Bool = false) {
        // The error overlay is tested before the player in `PlayerView.content(for:)`, and nothing ever
        // cleared this. So a source that exhausted its in-place reloads, set the message, and then
        // RECOVERED — which the stall ladder is built to allow — kept the overlay on screen over a stream
        // that was playing, with audio continuing behind a torn-down player.
        errorMessage = nil
        endReason = nil
        preparing = nil
        resetHearthPerSourceState(preserveTracks: preserveHearthTracks)
        canRetryResync = false
        manualResyncInFlight = false
        resyncNotice = nil
        lengthChecked = false
        durationSeen = false
        neverRenderedHandled = false
        queuedProbeDone = false
        everRenderedAFrame = false
        sourceEverPlayed = false
        steadyPlaybackSince = nil
        readingAheadToResume = false
        stuckNoticeDismissed = false
        playheadMovedAt = Date()
        lastPlayheadTime = -1
        playheadStillSince = Date()
        lastSeenPlayheadTime = -1
        endReachedLogged = false
        readAheadSeconds = 0
        readAheadBytes = 0
        readAheadTickedAt = nil
        readAheadRemaining = nil
        seekingSince = nil
        seekGaveUp = false
        videoConfirmed = false
        switchingDecoder = false
        loadStartedAt = Date()
        playingSince = nil
        lastAdvanceAt = Date()
        lastAdvanceTime = -1
        firstTickTime = nil
        stallRecoveringUntil = Date.distantPast
        lastTelemetry = nil   // don't judge the new source's buffering by the previous source's pipe
        resetHealthState()
        pausedSince = nil
        seekReissues = 0
    }

    func start() async {
        // The shape of the choice, not just its size. When playback goes badly the first question is
        // "was there anything better to pick?" — whether any release was cached, and how heavy they run —
        // and reconstructing that afterwards from opaque source tokens is guesswork.
        log.info(.player, "start: \(playbackSession.describeCandidates)")
        firstFrameTiming = Perf.begin("play: first frame")
        // The top release unless the rate this link has proven says it can't play through (`firstPick`), the
        // same rule the touch player's automatic Play follows. Needs the runtime, which may still be resolving.
        let first = playbackSession.firstPick()
        if first > 0 {
            log.info(.player, "first pick: source \(first) — the top one is not ready or too heavy for the planned "
                     + "\(String(format: "%.1f", playbackSession.planningMbps ?? 0)) Mbps")
        } else if expectedRuntime == nil, playbackSession.planningMbps != nil {
            log.info(.player, "first pick: runtime not known yet, opening the top source")
        }
        await load(index: first)
    }

    /// `freshLink` asks the resolver for a newly minted link instead of one it remembered — the retry after a
    /// link, rather than the release, looked like the failure.
    func load(index: Int, resumeAt: TimeInterval? = nil, freshLink: Bool = false,
              reuseHearthDelivery: Bool = false) async {
        let resumeAt = clampedResume(resumeAt)
        guard index < candidates.count else {
            log.warning(.player, "exhausted all \(candidates.count) source(s) — playback failed")
            return end(.noPlayableSource)
        }
        noteReload(of: index)   // before the reset below forgets whether the last attempt played
        generation += 1
        let loadGeneration = generation
        self.index = index
        resetPerSourceState(preserveHearthTracks: reuseHearthDelivery)
        let url = candidates[index]
        if hearthPlaybackSources[url] == nil, let hearthPlayback { await hearthPlayback.close() }
        // No engine means nothing can play — there is no second one to fall back to, and trying the
        // next candidate would fail identically.
        guard let target = resolveBackend() else { return end(.engineUnavailable) }
        prepareForLoad(target)
        backend = target
        engineKind = target.kind
        log.info(.player, "loading source \(index) via \(target.kind.rawValue) — "
                 + playbackSession.describeCurrent())
        presetDisplayCriteria(for: url, index: index, backend: target, reuseDelivery: reuseHearthDelivery)

        // Resume where the user was on ANY fallback: an explicit `resumeAt` (a deliberate switch), else the
        // furthest point actually reached this session, else the initial Continue-Watching position. Without
        // the floor, a second-hop failure (this source won't open) restarted the film from the beginning.
        let resume = reachableResume(resumeAt ?? max(resumeFloor, startAt))
        // What this load actually resumed to, not the route's original request: after "Start from the
        // beginning" they differ, and the stale one made the stuck prompt never reappear.
        effectiveStartAt = resume
        if !reuseHearthDelivery {
            guard await preflight(url, freshLink: freshLink, generation: loadGeneration) else { return }
        }
        // The wait above can run for many minutes, and the stall watchdog measures from `loadStartedAt`.
        // Left at the pre-wait stamp, the very first tick after a long debrid fetch read as "this source
        // has been stalled for 15 minutes" and condemned — for a fortnight — the release the viewer had
        // just waited for. The attempt starts now.
        loadStartedAt = Date()
        guard generation == loadGeneration else { return }
        // Report load failure synchronously: if the media can't even open, fall back now
        // and NEVER call play() on dead media (a dead-media crash trigger).
        let routed = handOff(url, freshLink: freshLink)
        let openWatch = watchOpen(of: target, generation: loadGeneration)
        let opened = await target.load(url: routed.url, headers: routed.headers, startAt: resume)
        // After a timeout the watcher is itself running the fallback's load; only a live attempt cancels it.
        if generation == loadGeneration { openWatch.cancel() }
        guard opened else {
            // A superseded load reports failure the same way a dead link does — the engine throws
            // CancellationError the moment a newer load or a player exit bumps its generation. Without
            // this check, pressing Menu mid-open condemned a perfectly good release AND recursed into
            // loading the next one, leaving audio playing under a dismissed player.
            guard generation == loadGeneration else { return }
            await handleOpenFailure(url: url, freshLink: freshLink, resumeAt: resume, failure: target.failure)
            return
        }
        // A stop() (player exit) or a newer load during the await above bumps the generation —
        // don't start playback for a superseded load, or audio keeps going after exit.
        guard generation == loadGeneration else { return }
        applyHearthSubtitleDelivery()
        target.play()
        playbackSession.opened(originBytes: target.telemetry()?.originBytes,
                               at: ProcessInfo.processInfo.systemUptime)
        emitScrobble(.start)
        state = .loading
        // The label is the candidate index and this process's load generation: enough to tell attempts apart,
        // with no release name, URL component or host (a debrid URL embeds a token, a filename names a release).
        telemetryLogger.begin(label: "source \(index) attempt \(loadGeneration)",
                              engine: target.kind.rawValue, origin: url)
        pump(target, generation: loadGeneration)
    }

    /// Judges the start deadline while `target.load` is still running. The engine's open has no deadline of its
    /// own (a ticket that keeps answering 503 holds it indefinitely) and the pump's watchdog only starts once it
    /// returns, so this applies the same `isStalled` verdict from `loadStartedAt`. The timeout bumps `generation`
    /// first: when the abandoned `load` finally answers, its guards see a superseded attempt and neither play
    /// nor reach for the fallback's backend.
    private func watchOpen(of target: any PlayerBackend, generation loadGeneration: Int) -> Task<Void, Never> {
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(120))
                guard let self, !Task.isCancelled, self.generation == loadGeneration else { return }
                guard self.playbackSession.hasTimedOutStarting(
                    state: target.state, started: false, elapsed: Date().timeIntervalSince(self.loadStartedAt)
                ) else { continue }
                self.generation += 1
                await self.apply(self.playbackSession.startTimedOut(),
                                 after: "source \(self.index) never finished opening")
                return
            }
        }
    }

    /// Pump progress + state; on failure/stall/takedown, fall back to the next candidate.
    private func pump(_ backend: any PlayerBackend, generation: Int) {
        pumpTask?.cancel()
        cancelHearthHeartbeat()
        pumpTask = Task { [weak self] in
            guard let self else { return }
            let stream = backend.progress()
            // A state watcher in parallel (catches failures/stalls without progress ticks) AND the only
            // place `videoConfirmed` flips — which lifts the black cover over the player. Check immediately,
            // then poll finely: a 400 ms tick that also slept 400 ms before its FIRST check left the viewer
            // on black for up to ~0.8 s after the engine was already playing a ready frame. refreshState is
            // cheap and its takedown/stall checks are wall-clock-thresholded, so a finer, earlier cadence
            // reveals sooner without changing any decision.
            let watcher = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.refreshState(generation: generation)
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
            for await tick in stream {
                guard self.generation == generation else { break }
                self.state = backend.state
                if self.firstTickTime == nil { self.firstTickTime = tick.time }
                if Date() >= self.holdProgressUntil {
                    self.progress = tick   // hold optimistic during a seek
                    // Playhead advanced ⇒ not stalled; refresh the watchdog + reset the reload budget.
                    // A BACKWARD jump counts too: it's a seek, and a playhead that moved at all is alive.
                    // Only ever raising this left it stale after every scrub back — "Play from Start" at the
                    // hour mark meant no later tick could beat 3600, so a perfectly healthy stream was
                    // declared frozen seconds later and reconnected, then skipped.
                    if tick.time > self.lastAdvanceTime + 0.25 || tick.time < self.lastAdvanceTime - 1 {
                        self.lastAdvanceTime = tick.time
                        self.lastAdvanceAt = Date()
                        if self.videoConfirmed {
                            self.playbackSession.playheadMoved()
                            // A moving playhead outranks a message written while it was still. The ladder
                            // is allowed to give up and be wrong; the picture coming back is the proof.
                            self.errorMessage = nil
                            // Remember the furthest confirmed position so any later fallback resumes here.
                            self.resumeFloor = max(self.resumeFloor, tick.time)
                        }
                    }
                }
                if let t = backend.telemetry() {
                    self.telemetryLogger.sample(t)
                    self.reactToHealth(t)
                }
                self.maybeAutoSkip()
            }
            watcher.cancel()
        }
    }

    /// Ends the session for good. Every exit path stops before it dismisses, and the closing view's `onDisappear`
    /// stops again for the exits that don't; only the first one tears anything down.
    func stop() {
        guard !isStopped else { return }
        isStopped = true
        prepareUIForStop?()
        prepareUIForStop = nil
        generation += 1   // invalidate any in-flight load so it can't play() after we stop
        manualResyncInFlight = false
        resyncNotice = nil
        canRetryResync = false
        switchingDecoder = false
        pumpTask?.cancel()
        cancelHearthHeartbeat()
        if let aether = backend as? AetherBackend {
            aether.retireForDismissal()
        } else {
            backend?.stop()
        }
        reportPerformance(telemetryLogger.end())
        state = .idle
        emitScrobble(.stop)
        // Closed before it showed anything: a request already playing keeps its `playing` (the reporter ignores this).
        playResults?.failed(.failed)
        if let hearthPlayback { Task { await hearthPlayback.close() } }
    }
}
