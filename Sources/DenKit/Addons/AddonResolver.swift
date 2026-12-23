import Foundation

/// Resolves a title to **addon stream candidates** (M3-04): IMDb-bridge the id (IDResolver) → fan out
/// `/stream` across configured addons (first-good not required; gather all) → return them in the order
/// the addons gave, deduped by URL. Ordering + filtering happen in the addon (server-side), not here —
/// Den is a neutral renderer. Returns `[]` for `noIMDb` (discovery-only) so the UI shows a clean state.
///
/// Addons are user-added + **feature-flagged** (M3-05); a failing addon contributes
/// nothing rather than failing resolution.
public struct AddonResolver: Sendable {
    private let addons: [AddonClient]
    private let idResolver: IDResolver
    private let routes: OriginRoutes
    private let diagnostics: DenLog

    public init(addons: [AddonClient], idResolver: IDResolver, routes: OriginRoutes = .shared,
                diagnostics: DenLog = .shared) {
        self.diagnostics = diagnostics
        self.addons = addons
        self.idResolver = idResolver
        self.routes = routes
    }

    public func resolve(_ id: MediaIdentifier, season: Int? = nil, episode: Int? = nil) async -> [RankedStream] {
        switch await resolveOutcome(id, season: season, episode: episode) {
        case .streams(let ranked, _): return ranked
        case .confirmedEmpty, .onlyCinemaRecordings, .undetermined, .noIMDb, .degraded,
             .sourcesUnanswered, .refreshLimited: return []
        }
    }

    public struct Resolution: Sendable {
        public let outcome: ResolveOutcome
        public let refreshAdmission: StreamRefreshAdmission
        public let cacheWarm: AddonStreamCacheWarm?
        /// A requested source-presentation response cannot be read by this client. This dominates any other addon's
        /// rows: the client must not interpret a mixed fan-out after one producer says its contract is incompatible.
        public let sourcePresentationUpdateRequired: Bool
    }

    /// The outcome of a resolution — distinguishing a **confirmed** empty (an addon
    /// answered, zero streams) from **undetermined** (no IMDb id, no addons, or every
    /// addon errored/timed out). Callers must not treat `undetermined` as "no streams"
    /// (e.g. it must never hide a title), since it's just a transient failure.
    /// `fresh` asks every addon past its caches and the device's (`AddonClient.streamsResult(fresh:)`).
    /// `earlyAnswer` says a viewer is waiting on the list (`AddonClient.streamsResult(earlyAnswer:)`).
    public func resolveOutcome(_ id: MediaIdentifier, season: Int? = nil, episode: Int? = nil,
                               fresh: Bool = false, earlyAnswer: Bool = false,
                               allowCinemaRecordings: Bool = false) async -> ResolveOutcome {
        await resolveResult(id, season: season, episode: episode, fresh: fresh,
                            earlyAnswer: earlyAnswer,
                            allowCinemaRecordings: allowCinemaRecordings).outcome
    }

    public func resolveResult(_ id: MediaIdentifier, season: Int? = nil, episode: Int? = nil,
                              fresh: Bool = false, earlyAnswer: Bool = false,
                              allowCinemaRecordings: Bool = false) async -> Resolution {
        let (imdb, streamID) = await lookUpStreamID(id, season: season, episode: episode)
        guard let streamID, imdb == .resolved else {
            return Resolution(outcome: Self.outcome(imdb: imdb, replies: [], streams: [AddonStream]()),
                              refreshAdmission: .notRequested, cacheWarm: nil,
                              sourcePresentationUpdateRequired: false)
        }
        // No stream addon to ask: nothing was looked up, so there is nothing for a verdict to read.
        guard !addons.isEmpty else {
            return Resolution(outcome: .undetermined, refreshAdmission: .notRequested, cacheWarm: nil,
                              sourcePresentationUpdateRequired: false)
        }

        let replies = await gatherReplies(streamID, fresh: fresh, earlyAnswer: earlyAnswer,
                                          allowCinemaRecordings: allowCinemaRecordings)
        let updateRequired = replies.contains {
            if case .sourcePresentationUpdateRequired = $0 { return true }
            return false
        }
        guard !updateRequired else {
            return Resolution(outcome: .undetermined, refreshAdmission: .notRequested, cacheWarm: nil,
                              sourcePresentationUpdateRequired: true)
        }
        let answered = replies.compactMap { reply -> AddonStreamsResult? in
            if case .answered(let result) = reply { return result }
            return nil
        }
        let admission: StreamRefreshAdmission = if !fresh {
            .notRequested
        } else if answered.contains(where: { $0.refreshAdmission == .limited }) {
            .limited
        } else {
            .admitted
        }
        guard admission != .limited else {
            return Resolution(outcome: .refreshLimited, refreshAdmission: .limited, cacheWarm: nil,
                              sourcePresentationUpdateRequired: false)
        }
        let cacheWarm = fresh ? AddonStreamCacheWarm(answered.compactMap(\.cacheWarm)) : nil
        // Concatenated in the addons' CONFIGURED order, not the order they happened to reply in. Appending as
        // results landed made the merged rank — and therefore the auto-pick — depend on which addon won the
        // race, so the same episode could open a different release run to run.
        let streams = answered.flatMap { answer in
            answer.streams.map { stream in
                Self.rankedStream(stream, hearthManifestURL: answer.hearthManifestURL)
            }
        }
        return Resolution(outcome: Self.outcome(imdb: .resolved, replies: replies, ranked: streams),
                          refreshAdmission: admission, cacheWarm: cacheWarm,
                          sourcePresentationUpdateRequired: false)
    }

    /// The `tt` id the addons are asked by, and what the lookup said for den-core's `imdb` fact.
    private func lookUpStreamID(_ id: MediaIdentifier, season: Int?, episode: Int?) async
        -> (SourceVerdict.IMDb, StreamID?) {
        do {
            let resolution: IDResolution? = if id.mediaType == .movie {
                try await idResolver.resolveMovie(id)
            } else if let season, let episode {
                try await idResolver.resolveEpisode(seriesID: id, season: season, episode: episode)
            } else {
                nil
            }
            switch resolution {
            case .resolved(let resolved)?: return (.resolved, resolved)
            // A genuine null imdb_id on TMDB.
            case .noIMDb?: return (.missing, nil)
            case nil:
                // Not an outage: nobody asked for an episode. A caller bug rather than something being down,
                // and no lookup was possible, so it reads as one that failed.
                DenLog.shared.warning(.addon, "sources: series request missing episode coordinate")
                return (.lookupFailed, nil)
            }
        } catch {
            // A thrown lookup is a TRANSIENT fault (network / rate-limit / TMDB down), NOT a confirmed
            // "no IMDb id" — keep them distinct so the UI can say "try again" vs "not on IMDb yet".
            DenLog.shared.warning(.addon, "sources: IMDb-id lookup failed")
            return (.lookupFailed, nil)
        }
    }

    /// den-core's verdict on the replies, as the screens' states. Which result a set of replies is — and so
    /// whether a list is complete, whether an empty is confirmed, and whether a title may fade as unavailable —
    /// is decided only there (`source_outcome`), for every client; this only picks the copy.
    static func outcome(imdb: SourceVerdict.IMDb, replies: [SourceReply], streams: [AddonStream]) -> ResolveOutcome {
        outcome(imdb: imdb, replies: replies, ranked: streams.map { rankedStream($0) })
    }

    private static func outcome(imdb: SourceVerdict.IMDb, replies: [SourceReply],
                                ranked: [RankedStream]) -> ResolveOutcome {
        let verdict: SourceVerdict
        do {
            verdict = try SourceVerdict.evaluate(imdb: imdb, replies: replies)
        } catch {
            // Never a guess: an unreadable verdict is no verdict, so nothing fades and Retry stays offered.
            DenLog.shared.error(.addon, "sources: den-core refused the source outcome")
            return .undetermined
        }
        switch verdict.result {
        case .live, .partial, .staleHeld:
            return .streams(dedupedByURL(ranked), caveat: verdict.caveat?.listCaveat ?? .none)
        case .confirmedEmpty where verdict.mayMarkUnavailable:
            let reason = replies.compactMap { reply -> StreamUnavailabilityReason? in
                if case .answered(let result) = reply { return result.unavailabilityReason }
                return nil
            }.first
            return reason == .onlyCinemaRecordings ? .onlyCinemaRecordings : .confirmedEmpty
        case .noIMDb:
            return .noIMDb
        case .confirmedEmpty, .failedRetryable, .degraded:
            return unsettled(verdict.scope, imdb: imdb, replies: replies)
        }
    }

    /// No releases and no authoritative negative verdict. Core exposes only the neutral scope; provider reasons
    /// remain diagnostics and never choose client behavior.
    private static func unsettled(_ scope: SourceFailureScope?, imdb: SourceVerdict.IMDb,
                                  replies: [SourceReply]) -> ResolveOutcome {
        let answered = replies.compactMap { reply -> AddonStreamsResult? in
            if case .answered(let result) = reply { return result }
            return nil
        }
        if let scope { return .degraded(scope: scope) }
        let errored = replies.contains { if case .errored = $0 { true } else { false } }
        if imdb != .resolved || errored || answered.isEmpty { return .undetermined }
        let unanswered = answered.compactMap(\.answer).map { $0.unansweredSources + $0.lateSources }.reduce(0, +)
        DenLog.shared.warning(.addon, "sources: no streams, and \(unanswered) source(s) behind the addons "
                              + "didn't answer — not a confirmed empty")
        return .sourcesUnanswered(unanswered)
    }

    /// Ask every addon at once and gather each one's reply, in CONFIGURED order. A cancelled lookup (a deadline,
    /// a Retry, Back) cancels every request; those replies read as errored, and the caller discards them.
    private func gatherReplies(_ streamID: StreamID, fresh: Bool, earlyAnswer: Bool,
                               allowCinemaRecordings: Bool) async -> [SourceReply] {
        let diagnostics = diagnostics
        return await withTaskGroup(of: (Int, SourceReply).self) { group in
            for (index, addon) in addons.enumerated() {
                group.addTask {
                    do {
                        let result = try await addon.streamsResult(type: streamID.mediaType,
                                                                   id: streamID.stremioID, fresh: fresh,
                                                                   earlyAnswer: earlyAnswer,
                                                                   allowCinemaRecordings: allowCinemaRecordings)
                        if let reason = result.degradedReason {
                            diagnostics.warning(.addon, "sources: addon \(index) reports itself degraded "
                                                  + "(\(AddonClient.degradedClass(reason)))")
                        }
                        return (index, .answered(result))
                    } catch {
                        // Never silently. "Couldn't reach your source plugins" was shown for an addon that was up
                        // and answering; without the real error there was no way to tell a genuine outage from a
                        // request it refused.
                        diagnostics.warning(.addon, "sources: addon \(index) stream request failed")
                        // A timeout is OUR observation, not something the addon declared.
                        let reply: SourceReply
                        if (error as? AddonError) == .http(426), addon.requestsSourcePresentation {
                            reply = .sourcePresentationUpdateRequired(address: addon.address)
                        } else if (error as? AddonError) == .timedOut {
                            reply = .timedOut(address: addon.address)
                        } else {
                            reply = .errored(address: addon.address)
                        }
                        return (index, reply)
                    }
                }
            }
            var byAddon: [Int: SourceReply] = [:]
            for await (index, reply) in group { byAddon[index] = reply }
            return byAddon.keys.sorted().compactMap { byAddon[$0] }
        }
    }

    /// Pair a stream with its display metadata (from the addon's `attributes`), deriving the container
    /// from the URL when the addon didn't supply one — the player needs it to pick an engine.
    static func rankedStream(_ stream: AddonStream, hearthManifestURL: URL? = nil) -> RankedStream {
        var meta = stream.serverMetadata ?? StreamMetadata()
        if meta.container == nil {
            let ext = stream.url.pathExtension.lowercased()
            if !ext.isEmpty { meta.container = ext }
        }
        let neutral = hearthManifestURL.flatMap { manifest in
            stream.sourceControl.flatMap { control in
                HearthPlaybackSource(
                    baseURL: manifest.deletingLastPathComponent(),
                    contentRef: control.contentRef, sourceOptionID: control.sourceOptionID
                )
            }
        }
        return RankedStream(stream: stream, metadata: meta, hearthPlaybackSource: neutral)
    }

    /// Collapse duplicate streams (the same URL returned by more than one addon, or twice by one) to a
    /// single entry, keeping the first occurrence and otherwise preserving the addons' order (VX-05).
    /// Keyed on the exact URL — the unambiguous "same stream" signal (no false merges).
    static func dedupedByURL(_ ranked: [RankedStream]) -> [RankedStream] {
        var seen = Set<URL>()
        return ranked.filter { seen.insert($0.stream.url).inserted }
    }
}

public enum ResolveOutcome: Sendable, Equatable {
    /// Streams, with what the list can't vouch for (stale, or short because a source didn't answer).
    case streams([RankedStream], caveat: StreamListCaveat)
    /// Nothing to show, and an addon says not every source behind it answered (`unknown`, or a stale or
    /// partial list with nothing usable in it). Never "no streams": the count is how many sources didn't
    /// answer, and may be 0 when the addon gave no count.
    case sourcesUnanswered(Int)
    /// The addon answered, and told us what is wrong with it — an upstream of the addon, not the addon
    /// itself and not the user's setup. Distinct from `undetermined`, which is "we don't know".
    case degraded(scope: SourceFailureScope)
    /// An addon answered with zero streams — a confirmed "no sources for this title".
    case confirmedEmpty
    /// Every otherwise eligible candidate was a cam, telesync, or telecine release. Strict playback stays empty;
    /// an explicit viewer choice may ask the addon for its isolated recovery list.
    case onlyCinemaRecordings
    /// No addons, or every addon errored/timed out, or the id lookup faulted transiently. Never treat
    /// as "no streams" (must not hide a title) — it's a retryable unknown.
    case undetermined
    /// TMDB has no `imdb_id` for this title, so no `tt`-keyed stream addon can be queried. A data gap
    /// (usually a brand-new/unreleased title), not an error — distinct copy, self-clears once linked.
    case noIMDb
    /// Hearth returned the held generation because it did not admit the requested rebuild. The response body and
    /// its coverage must not be presented as the outcome of a fresh check.
    case refreshLimited

    /// Whether a list already on screen stays there, with its own caveat, after this answer: den-core's
    /// `list: "retained"`. New releases replace it and only a confirmed empty clears it; every other answer
    /// speaks for nothing, so the rows the viewer had keep standing.
    public var keepsPriorList: Bool {
        switch self {
        case .streams, .confirmedEmpty, .onlyCinemaRecordings: false
        case .sourcesUnanswered, .degraded, .undetermined, .noIMDb, .refreshLimited: true
        }
    }
}
