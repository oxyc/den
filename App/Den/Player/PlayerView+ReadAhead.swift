import DenKit
import SwiftUI

/// The resume-read-ahead notice, split out to keep `PlayerView` inside its length gates.
extension PlayerView {
    var stuckTitle: String {
        // A source that played and stopped is not "still starting" — saying so sends the viewer to wait
        // for something that already happened. Asked only while the notice is up: the title is built in the
        // player's body, and reading the playhead there re-ran that whole body on every progress tick.
        if model?.readingAheadToResume == true, model?.stalledAfterPlaying == true { return "This source stopped" }
        return (model?.effectiveStartAt ?? 0) > 0 ? "Skipping to where you left off…" : "Still starting this source…"
    }

    var stuckNoticeBinding: Binding<Bool> {
        Binding(get: { model?.readingAheadToResume == true },
                set: { if !$0 { model?.stuckNoticeDismissed = true } })
    }

    var slowStreamNoticeBinding: Binding<Bool> {
        Binding(get: { model?.slowStream.noticePresented == true },
                set: {
                    if !$0 {
                        model?.slowStream.noticeDismissed = true
                        model?.slowStream.noticePresented = false
                    }
                })
    }

    /// Snapshot copy for the mid-playback slow-stream alert (built once at presentation).
    func slowStreamMessage(_ model: PlayerModel) -> String {
        var lines: [String] = []
        if let shortfall = model.bufferStatus?.shortfall {
            lines.append("Downloading at \(shortfall.arrivingMbps) Mbps — this release needs about "
                         + "\(shortfall.neededMbps) Mbps.")
        } else if let rate = Self.rateLine(model) {
            lines.append(rate)
        }
        if let minutes = model.bufferStatus?.playsThroughInMinutes {
            lines.append("Plays through without stopping in ~\(minutes) min if you keep buffering.")
        }
        return lines.isEmpty
            ? "This release needs a faster connection than this link is delivering."
            : lines.joined(separator: "\n")
    }

    /// What is happening and, when it can be measured, how much longer. Never an invented rate.
    func stuckMessage(_ model: PlayerModel) -> String {
        let what: String
        if model.stalledAfterPlaying {
            // Deliberately says only what is certain. WHY it stopped is the rate line's job, and it is not
            // always the link: a stream arriving at 60 Mbps and still frozen is a different problem, and
            // asserting a slow one here contradicted the numbers printed two lines below.
            what = "It played for a moment and then stopped."
        } else if model.effectiveStartAt > 0 {
            what = "This source can’t jump straight there, so it has to work its way to that point."
        } else {
            what = "It hasn’t sent any video yet. Some releases take a while; others never start."
        }
        // Name the position it is working towards. Without it the wait is unreadable — and it would have
        // shown at a glance that a resume point had run past the end of its own episode.
        var lines = [what]
        // Only when there is somewhere to get to. Starting from the beginning, this read "Trying to reach
        // 0:00 of 42:10" — true, and useless: nothing is being sought, the source simply isn't playing.
        if model.effectiveStartAt > 0 {
            lines.append("Trying to reach \(Timecode.string(model.effectiveStartAt))"
                         + " of \(Timecode.string(model.progress.duration))")
        } else if model.progress.duration > 0 {
            lines.append("Stopped at \(Timecode.string(model.progress.time))"
                         + " of \(Timecode.string(model.progress.duration))")
        }
        // Only facts that stay true while this is on screen. An alert's message is built ONCE at
        // presentation and never re-rendered, so a running counter freezes at whatever second it was
        // raised — it read "Waiting 0:58" indefinitely, which is worse than saying nothing. An estimate
        // is a snapshot and survives that; a clock does not.
        if let rate = Self.rateLine(model) { lines.append(rate) }
        if let remaining = model.readAheadRemaining { lines.append(remaining) }
        return lines.joined(separator: "\n")
    }

    /// What the numbers say about WHY it stopped — and only when they say something.
    ///
    /// Shipped first as one sentence for both cases, which produced "Arriving at 17.8 Mbps; this release
    /// needs about 7." over a stream that had stopped: no unit on the second figure, and a comparison that
    /// argues the opposite of the headline. If the bytes are keeping up, the shortage is not the reason,
    /// and saying so sends the viewer to wait for bandwidth that already arrived.
    ///
    /// The arriving figure is the origin's own (`PlaybackSession.arrivingMbps`). The engine's `bitrateMbps` is the
    /// media the playhead crossed, not bytes delivered, and can't say what arrived.
    static func rateLine(_ model: PlayerModel) -> String? {
        guard let needed = model.requiredMbps, let arriving = model.playbackSession.arrivingMbps,
              arriving > 0 else { return nil }
        if arriving < needed {
            return String(format: "Arriving at %.1f Mbps; this release needs about %.0f Mbps, so it can’t "
                          + "keep up.", arriving, needed)
        }
        // Enough is arriving, so the link is not the problem — which points at the release itself.
        return String(format: "Data is arriving fine — %.1f Mbps against the %.0f Mbps this needs — so the "
                      + "release itself looks to be the problem.", arriving, needed)
    }

    /// A one-line notice over the top of the picture: the toast, and the stall-rate line, which stays up for as
    /// long as the stream is starved by its download (any toast the recovery raises shows in its place).
    func playerNotice(_ text: Text) -> some View {
        text
            .font(.callout)
            .padding(.horizontal, 28).padding(.vertical, 16)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.top, 50)
            // Fades in place under Reduce Motion instead of dropping in from the top edge.
            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
    }

    /// "Buffering before resuming · 4 min ready · plays through without stopping in ~32 min · Downloading at 9 Mbps
    /// — this release needs 25 Mbps · Swipe down for smaller (4.2 GB)", each part only when it applies.
    func bufferStatusNotice(_ status: PlaybackSession.BufferStatus,
                            smallerBytes: Int? = nil,
                            hasMultipleStreams: Bool = false) -> some View {
        let holding = status.holding ? Text("Buffering before resuming") : nil
        let ready = status.readyMinutes.map { Text("\($0) min ready") }
            ?? status.readySeconds.map { Text("\($0) s ready") }
        let through = status.playsThroughInMinutes.map { Text("plays through without stopping in ~\($0) min") }
        let rate = status.shortfall.map {
            Text("Downloading at \($0.arrivingMbps) Mbps — this release needs \($0.neededMbps) Mbps")
        }
        let switchHint: Text? = if status.shortfall != nil || status.holding {
            if let smallerBytes {
                Text("Swipe down for smaller (\(StreamRow.sizeText(smallerBytes)))")
            } else if hasMultipleStreams {
                Text("Swipe down for Streams")
            } else {
                nil
            }
        } else {
            nil
        }
        let line = [holding, ready, through, rate, switchHint].compactMap { $0 }.reduce(nil as Text?) { joined, part in
            joined.map { $0 + Text(verbatim: " · ") + part } ?? part
        }
        return playerNotice(line ?? Text(verbatim: ""))
            .accessibilityIdentifier("player_buffer_status")
    }

    /// The dead-stream content scope for this playback (title, or series+season+episode) — so a dead link
    /// only affects THIS content, not every title from the same addon (a session-token identity collision).
    var deadContentKey: String {
        guard let mediaID else { return "" }
        return DeadStreamStore.contentKey(mediaID, season: seasonNumber, episode: episodeNumber)
    }

    /// Selectable streams for the picker — candidates minus any known takedowns, de-duplicated by
    /// file name (the resolver often returns the same release from several trackers). `id` is the
    /// original candidate index, so selecting maps straight back; auto-fallback still uses them all.
    var liveStreams: [PlayerHost.Stream] {
        let canManageDownloads = app.canManageDownloads
        let gatedControls = streamControls.mapValues {
            $0.gatedForPreparationJobs(owned: canManageDownloads)
        }
        return Self.liveStreams(
            candidates: candidates, label: streamLabel, metadata: streamMetadata,
            presentations: streamPresentations, controls: gatedControls,
            sourcePresentation: Set(hearthPlaybackSources.keys),
            identity: { url in
                DeadStreamStore.identity(
                    url, filename: streamMetadata[url]?.filename,
                    sourceOptionID: hearthPlaybackSources[url]?.sourceOptionID
                )
            },
            isDead: { url in
                // Identified the way the mark was WRITTEN — matching Hearth sourceOptionID, filename, or URL.
                app.deadStreams.isDead(
                    url, content: deadContentKey,
                    filename: streamMetadata[url]?.filename,
                    sourceOptionID: hearthPlaybackSources[url]?.sourceOptionID
                )
            }
        )
    }

    /// The stream list as a pure function of the candidate list, its labels/metadata and the dead-stream
    /// store — never of playback position, so it only changes when one of those does.
    static func liveStreams(candidates: [URL], label: (URL) -> String, metadata: [URL: StreamMetadata],
                            presentations: [URL: SourcePresentation] = [:],
                            controls: [URL: SourceControl] = [:],
                            sourcePresentation: Set<URL> = [],
                            identity: ((URL) -> String)? = nil,
                            isDead: (URL) -> Bool) -> [PlayerHost.Stream] {
        var seen = Set<String>()
        return candidates.enumerated().compactMap { index, url in
            guard !isDead(url) else { return nil }
            let label = label(url)
            guard seen.insert(label).inserted else { return nil }
            return PlayerHost.Stream(
                id: index, label: label, metadata: metadata[url] ?? StreamMetadata(),
                usesSourcePresentation: sourcePresentation.contains(url),
                presentation: presentations[url],
                sourceControl: controls[url],
                streamIdentity: identity?(url)
            )
        }
    }

    var episodeCoordinate: String? {
        guard let season = seasonNumber, let episode = episodeNumber else { return nil }
        return "S\(season)E\(episode)"
    }

    var contentKey: String? {
        guard let mediaID else { return nil }
        var key = "\(mediaID.mediaType.rawValue)-\(mediaID.id.rawValue)"
        if let seasonNumber, let episodeNumber { key += "-s\(seasonNumber)e\(episodeNumber)" }
        return key
    }

    /// The addon's release name for a stream, falling back to the URL's last component.
    func streamLabel(_ url: URL) -> String {
        if let label = streamLabels[url], !label.isEmpty { return label }
        if hearthPlaybackSources[url] != nil { return "Stream" }
        return url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
    }

    /// A readable stream label — the addon's stream title ("4K • REMUX • Atmos • 55 GB") when the play
    /// route carried it, else the URL's file name. Proxy/debrid URLs end in an opaque base64 play
    /// token, so the URL fallback is only for the bundled sample / direct links.
    /// The currently-playing stream, for subtitle ranking: its URL (OSHash) and release name
    /// (release-fit). Uses the live source index once playback picks one, else the first candidate.
    ///
    /// Prefers the addon's `behaviorHints.filename` — the actual release name — and only falls back
    /// to the picker label, which is a composed display string ("4K • REMUX • Atmos • 55 GB") that a
    /// subtitle provider cannot match a release against.
    var playingStream: PlayingStream {
        let index = model?.currentStreamIndex ?? 0
        let url = candidates.indices.contains(index) ? candidates[index] : candidates.first
        let delivered = url.flatMap { model?.hearthDeliveryURLs[$0] } ?? url
        let filename = url.flatMap { streamMetadata[$0]?.filename } ?? url.flatMap { streamLabels[$0] }
        let identity = url.map {
            DeadStreamStore.identity(
                $0, filename: filename, sourceOptionID: hearthPlaybackSources[$0]?.sourceOptionID
            )
        }
        return PlayingStream(url: delivered, filename: filename, identity: identity)
    }

    private var playingURL: URL? {
        let index = model?.currentStreamIndex ?? 0
        return candidates.indices.contains(index) ? candidates[index] : candidates.first
    }

    var playingBingeGroup: String? { playingURL.flatMap { streamBingeGroups[$0] } ?? bingeGroup }
    var playingResolution: Resolution? { playingURL.flatMap { streamMetadata[$0] }?.resolution }

    /// The subtitle language Aether must put at native rendition zero before playback starts. An explicit Off
    /// stays empty; Automatic follows this profile's interface language rather than the process locale.
    var nativeSubtitleLanguagesForLoad: [String] {
        if app.preferences.hasExplicitSubtitlePreference {
            return app.preferences.preferredSubtitleLanguage.map { [LanguageCatalog.renditionIdentifier($0)] } ?? []
        }
        return [app.preferences.interfaceLanguage.rawValue]
    }

    /// Update the current session's following-load order and the profile's following-playback preference together.
    func rememberSubtitleLanguage(_ language: String?, for model: PlayerModel) {
        guard self.model === model else { return }
        let rendition = language.map { LanguageCatalog.renditionIdentifier($0) }
        model.keptSubtitleLanguages = rendition.map { [$0] } ?? []
        app.preferences.setPreferredSubtitleLanguage(rendition)
    }

    /// Title and episode name/date for the player's Info panel, plus language for audio auto-pick. The
    /// original language comes from the series item (episodes); the preferred language is the user's setting.
    var playerMeta: PlayerMeta {
        PlayerMeta(title: title,
                   episodeTitle: fetchedEpisode?.name ?? episodeTitle,
                   episodeOverview: fetchedEpisode?.overview ?? episodeOverview,
                   airDate: fetchedEpisode?.airDate ?? airDate,
                   originalLanguage: seriesItem?.originalLanguage ?? fetchedOriginalLanguage,
                   preferredAudioLanguage: app.preferences.preferredAudioLanguage,
                   preferredSubtitleLanguage: app.preferences.preferredSubtitleLanguage,
                   hasExplicitSubtitlePreference: app.preferences.hasExplicitSubtitlePreference,
                   viewerLanguages: [app.preferences.interfaceLanguage.rawValue],
                   contentKey: contentKey)
    }
}

/// Extracted from `PlayerView.body` so SwiftUI's modifier chain stays fast to type-check.
struct SlowStreamAlertModifier: ViewModifier {
    let isPresented: Binding<Bool>
    let model: PlayerModel?
    let hasMultipleStreams: Bool
    let message: (PlayerModel) -> String
    let onShowStreams: () -> Void

    func body(content: Content) -> some View {
        content.alert("Connection can’t keep up", isPresented: isPresented, presenting: model) { model in
            if let smaller = model.smallerAlternative() {
                Button("Switch to smaller (\(StreamRow.sizeText(smaller.bytes)))") {
                    Task { await model.playSmallerSource(smaller.index) }
                }
            }
            if hasMultipleStreams {
                Button("Choose another stream") {
                    model.slowStream.noticeDismissed = true
                    model.slowStream.noticePresented = false
                    onShowStreams()
                }
            }
            Button("Keep buffering", role: .cancel) {
                model.slowStream.noticeDismissed = true
                model.slowStream.noticePresented = false
            }
        } message: { model in
            Text(message(model))
        }
    }
}
