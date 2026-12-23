import DenKit
import Foundation

/// The Sources screen's lookup: its state, and the pending journey den-core's `source_wait` times — loading, then
/// "taking longer than usual", then the deadline with Retry — with one automatic retry on reconnection.
@MainActor
@Observable
final class SourcesModel {
    var state: Loadable<[RankedStream]> = .loading
    /// Set alongside `state == .empty` so the view can explain *why* there are no rows.
    var emptyReason: SourcesEmptyReason = .noSources
    /// Set alongside `state == .loaded`: what the list can't vouch for, shown as a quiet note above it.
    var caveat: StreamListCaveat = .none

    /// The quiet line above a list that is old, or short because a source didn't answer; nil for a list
    /// with nothing to caveat. Every part comes from the catalog, so the line is in one language.
    static func caveatNote(_ caveat: StreamListCaveat, now: Date = .now) -> String? {
        var parts: [String] = []
        if let since = caveat.staleSince {
            parts.append(String(localized: "This list is from \(age(since, now: now))."))
        }
        switch caveat.unansweredSources {
        case 0: break
        case 1: parts.append(String(localized: "\(1) source didn’t answer, so this list may be short."))
        case let n: parts.append(String(localized: "\(n) sources didn’t answer, so this list may be short."))
        }
        switch caveat.failedAddons {
        case 0: break
        case 1: parts.append(String(localized: "\(1) plugin didn’t answer, so this list may be short."))
        case let n: parts.append(String(localized: "\(n) plugins didn’t answer, so this list may be short."))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// "12 min ago", "3 h ago", "2 days ago", from the catalog (days with its plural forms), so it reads in the
    /// language of the sentence around it.
    static func age(_ date: Date, now: Date) -> String {
        let minutes = max(1, Int(now.timeIntervalSince(date) / 60))
        switch minutes {
        case ..<60: return String(localized: "\(minutes) min ago")
        case ..<(48 * 60): return String(localized: "\(minutes / 60) h ago")
        default: return String(localized: "\(minutes / (24 * 60)) days ago")
        }
    }
    /// How long the lookup in flight has waited (den-core `source_wait`); nil once it has settled.
    private(set) var wait: SourceWaitPhase?
    /// A refresh that failed while the rows it was refreshing stay on screen (den-core `list: retained`): why,
    /// shown above them with Retry.
    private(set) var refreshFailure: String?

    /// Shown in place of the spinner once a lookup takes longer than usual. Says what is happening without
    /// guessing at a cause: nothing has answered yet to say which part is slow.
    static let slowMessage = String(localized: "Still checking your sources. This is taking longer than usual.")
    /// The lookup reached den-core's deadline and was stopped.
    static let deadlineMessage = String(localized: "Your sources didn’t answer in time. Try again.")

    private let provider: any SourcesProviding
    private let id: MediaIdentifier
    private let season: Int?
    private let episode: Int?
    private let timer: SourceWaitTimer
    private var generation: UInt64 = 0
    /// 0 for a lookup's first request (a viewer's load or Retry), 1 once its one automatic retry has run.
    private var attempt = 0
    private var current: Task<Void, Never>?
    /// The lookup whose wait phases may still be shown; nil once it has settled or been replaced.
    private var phaseOwner: UInt64?
    private var automaticRetry: Task<Void, Never>?

    init(id: MediaIdentifier, season: Int? = nil, episode: Int? = nil, provider: any SourcesProviding,
         timer: SourceWaitTimer = SourceWaitTimer()) {
        self.id = id
        self.season = season
        self.episode = episode
        self.provider = provider
        self.timer = timer
    }

    /// A viewer's lookup: the screen opening, or Retry. Cancels any lookup still out — its requests are aborted,
    /// and its answer can never land — and runs exactly one fan-out. Cancelling the caller cancels the lookup.
    func load() async {
        await start(attempt: 0)
    }

    /// Connectivity came back. A lookup still waiting, or one that failed, gets den-core's one jittered automatic
    /// retry; a settled answer, or a lookup that has had its retry, gets nothing.
    func connectivityRestored() {
        guard automaticRetry == nil, wait != nil || state.isFailure || refreshFailure != nil,
              let delay = timer.automaticRetryDelay(attempt: attempt) else { return }
        let owner = generation
        let sleep = timer.sleep
        automaticRetry = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard let self, self.generation == owner else { return }
            self.automaticRetry = nil
            await self.start(attempt: 1)
        }
    }

    /// Stop everything this model has out: the screen is gone or its authority changed.
    func cancel() {
        generation &+= 1
        // Kept, cancelled, so the next lookup can wait for it to let go of its fan-out.
        current?.cancel()
        phaseOwner = nil
        automaticRetry?.cancel()
        automaticRetry = nil
        wait = nil
    }

    private func start(attempt: Int) async {
        let previous = current
        cancel()
        let claim = generation
        // The superseded lookup lets go of its fan-out before this one asks, so a Retry starts a request of its
        // own rather than joining the one it replaces (unless another caller, such as a poster, still holds it).
        await previous?.value
        // A second Retry in the meantime owns the screen; this one asks nothing.
        guard generation == claim, !Task.isCancelled else { return }
        let owner = generation
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(attempt: attempt, owner: owner)
        }
        current = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func run(attempt: Int, owner: UInt64) async {
        self.attempt = attempt
        refreshFailure = nil
        // The rows on screen stay while they are refreshed; only an empty screen shows the spinner.
        if state.loadedValue == nil { state = .loading }
        let provider = provider, id = id, season = season, episode = episode
        phaseOwner = owner
        let end = await timer.run(attempt: attempt, onPhase: { [weak self] phase in
            // Only while this lookup is out: a phase the timer sent just before the answer, delivered after it,
            // must not put a spinner or a slow notice back over a settled screen.
            guard let self, self.phaseOwner == owner else { return }
            self.wait = phase
        }, lookup: {
            // Episode-scoped for a series (the Play-target episode); title-level for a movie.
            if let season, let episode {
                return await provider.resolveSources(for: id, season: season, episode: episode)
            }
            return await provider.resolveSources(for: id)
        })
        if phaseOwner == owner { phaseOwner = nil }
        // A newer lookup, Back or an authority change owns the screen now: this answer never lands.
        guard generation == owner, !Task.isCancelled else { return }
        wait = nil
        switch end {
        case .deadline: fail(Self.deadlineMessage)
        case .answered(let resolution): apply(resolution)
        }
    }

    private func apply(_ resolution: SourcesResolution) {
        if case .cancelled = resolution { return }
        if resolution.keepsPriorList, let rows = state.loadedValue, !rows.isEmpty {
            refreshFailure = resolution.playNotice(noSource: SourcesNotice.unanswered)
            return
        }
        caveat = .none
        switch resolution {
        case .streams(let sources, let listCaveat): caveat = listCaveat; state = .loaded(sources)
        case .noStreamAddons, .notOnIMDb, .noSources, .onlyCinemaRecordings, .updateRequired:
            applyEmpty(resolution)
        // Transient (addons unreachable / id lookup faulted) → a real, retryable failure.
        case .unreachable, .cancelled: state = .failed(SourcesNotice.unknown)
        // The plugins answered, but the sources behind them didn't all — not the connection, not "none".
        case .sourcesUnanswered: state = .failed(SourcesNotice.unanswered)
        // The addon answered and said which of ITS dependencies is down — pass that through verbatim
        // rather than translating it back into a guess about the user's setup.
        case .degraded(let scope): state = .failed(SourcesNotice.degraded(scope))
        case .refreshLimited: state = .failed(SourcesNotice.limited)
        }
    }

    private func applyEmpty(_ resolution: SourcesResolution) {
        switch resolution {
        case .noStreamAddons: emptyReason = .noStreamAddons
        case .notOnIMDb: emptyReason = .notOnIMDb
        case .updateRequired: emptyReason = .updateRequired
        default: emptyReason = .noSources
        }
        state = .empty
    }

    private func fail(_ message: String) {
        if let rows = state.loadedValue, !rows.isEmpty {
            refreshFailure = message
        } else {
            state = .failed(message)
        }
    }
}

extension Loadable {
    var isFailure: Bool { if case .failed = self { true } else { false } }
}
