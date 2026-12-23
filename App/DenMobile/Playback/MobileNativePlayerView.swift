import AVKit
import AetherEngine
import DenKit
import SwiftUI
import UIKit

struct MobilePlayerChromeMounts {
    let skipActions: Bool
    let universalTransport: Bool

    init(usesAether: Bool) {
        skipActions = true
        universalTransport = usesAether
    }
}
// The player chrome, UIKit bridge, and their private styles form one presentation boundary.
// swiftlint:disable file_length

struct MobileSourcePicker: View {
    enum Purpose { case playback, download }
    static let playbackCapabilityLabel = "Playback"

    let sources: [MobilePlaybackSource]
    var purpose: Purpose = .playback
    var isLoading = false
    /// How long the lookup behind `isLoading` has waited; `.slow` says so in place of the plain spinner.
    var wait: SourceWaitPhase?
    var episodes: [EpisodeCoord] = []
    var selectedEpisode: EpisodeCoord?
    var onSelectEpisode: ((EpisodeCoord) -> Void)?
    var notice: MobileSourceNotice?
    var onRetry: (() -> Void)?
    let onSelect: (MobilePlaybackSource) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    var body: some View {
        NavigationStack {
            List {
                if !episodes.isEmpty, let onSelectEpisode {
                    Section("Episode") {
                        Menu {
                            ForEach(episodeSeasons, id: \.self) { season in
                                Section("Season \(season)") {
                                    ForEach(episodesForSeason(season), id: \.self) { episode in
                                        Button {
                                            onSelectEpisode(episode)
                                        } label: {
                                            if episode == selectedEpisode {
                                                Label(episodeLabel(episode), systemImage: "checkmark")
                                            } else {
                                                Text(episodeLabel(episode))
                                            }
                                        }
                                    }
                                }
                            }
                        } label: {
                            LabeledContent(
                                "Playing",
                                value: selectedEpisode.map(episodeLabel) ?? "Choose an episode"
                            )
                        }
                    }
                }
                if isSlow, !sources.isEmpty || notice != nil {
                    Section {
                        Label(MobileLocalization.string(MobileSourceMessages.slow, locale: locale),
                              systemImage: "hourglass")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("mobile_source_slow")
                    }
                }
                if let notice {
                    Section {
                        Label(noticeTitle(notice), systemImage: noticeSymbol(notice))
                            .font(.headline)
                            .accessibilityIdentifier("mobile_source_notice_title")
                        Text(verbatim: noticeText(notice))
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("mobile_source_notice_reason")
                        if let onRetry {
                            Button("Retry", action: onRetry)
                                .disabled(isLoading)
                                .accessibilityHint("Checks the source service again")
                                .accessibilityIdentifier("mobile_source_refresh_retry")
                        }
                    }
                }
                Section(sources.isEmpty ? "Releases" : "Releases · \(sources.count)") {
                    if sources.isEmpty, !isLoading, notice == nil {
                        Text(episodes.isEmpty || selectedEpisode != nil
                             ? "No releases found."
                             : "Choose an episode to see its releases.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(sources) { source in
                        let detail = sourceDetail(source)
                        let facts = source.usesSourcePresentation ? structuredFacts(source) : nil
                        Button { onSelect(source) } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                if !source.label.isEmpty {
                                    Text(verbatim: source.label).font(.headline).foregroundStyle(.primary)
                                }
                                if let detail, !detail.isEmpty {
                                    Text(verbatim: detail).font(.subheadline).foregroundStyle(.secondary)
                                }
                                if let facts, !facts.isEmpty {
                                    Text(verbatim: facts).font(.caption).foregroundStyle(.secondary)
                                }
                                HStack(spacing: 12) {
                                    Label(capabilityLabel(source), systemImage: capabilitySymbol(source))
                                        .foregroundStyle(.secondary)
                                    if let tier = source.facts.availabilityTier {
                                        SourceAvailabilityBadge(tier: tier)
                                    }
                                }
                                .font(.caption)
                            }
                            .padding(.vertical, 5)
                        }
                        .accessibilityLabel([source.label, detail, facts,
                                             source.facts.availabilityTier?.accessibilityLabel(locale: locale)]
                            .compactMap { value in value?.isEmpty == false ? value : nil }
                            .joined(separator: ", "))
                        .accessibilityHint(purpose == .download
                            ? "Starts this release through your download service"
                            : playbackHint(source))
                        .disabled(purpose == .playback && source.usesSourcePresentation
                                  && source.primaryAction == nil)
                    }
                }
            }
            .navigationTitle(purpose == .download ? "Download Release" : "Choose a Release")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .accessibilityIdentifier("mobile_source_picker")
            .overlay {
                if isLoading && sources.isEmpty && notice == nil {
                    if isSlow {
                        ProgressView {
                            Text(verbatim: MobileLocalization.string(MobileSourceMessages.slow, locale: locale))
                                .multilineTextAlignment(.center)
                        }
                        .controlSize(.large)
                        .padding(.horizontal, 24)
                        .accessibilityLabel(MobileLocalization.string(MobileSourceMessages.slow, locale: locale))
                        .accessibilityIdentifier("mobile_source_picker_slow")
                    } else {
                        ProgressView("Finding Releases…")
                            .controlSize(.large)
                            .accessibilityIdentifier("mobile_source_picker_loading")
                    }
                }
            }
            // Announced once, as the wait turns slow — never as a ticking count.
            .onChange(of: isSlow) { _, slow in
                if slow {
                    AccessibilityNotification.Announcement(
                        MobileLocalization.string(MobileSourceMessages.slow, locale: locale)
                    ).post()
                }
            }
        }
        .countsRenders("MobileSourcePicker")
        .presentationDetents([.medium, .large])
    }

    private var isSlow: Bool { isLoading && wait == .slow }

    private var episodeSeasons: [Int] {
        Set(episodes.map(\.season)).sorted()
    }

    private func episodesForSeason(_ season: Int) -> [EpisodeCoord] {
        episodes.filter { $0.season == season }.sorted { $0.episode < $1.episode }
    }

    private func episodeLabel(_ episode: EpisodeCoord) -> String {
        episode.label
    }

    private func sourceDetail(_ source: MobilePlaybackSource) -> String? {
        if source.usesSourcePresentation { return source.detail }
        var parts = source.facts.quality
        switch source.facts.readiness {
        case .ready: parts.append(MobileLocalization.string("Ready now", locale: locale))
        case .preparing: parts.append(MobileLocalization.string("Downloads first", locale: locale))
        case .unavailable, .unknown: break
        }
        if let bytes = source.facts.sizeBytes {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        } else if let pack = source.facts.packSizeBytes {
            parts.append(MobileLocalization.format(
                "%@ pack", locale: locale,
                ByteCountFormatter.string(fromByteCount: Int64(pack), countStyle: .file)
            ))
        }
        if source.facts.sizeBytes != nil, let pack = source.facts.packSizeBytes {
            parts.append(MobileLocalization.format(
                "from a %@ pack", locale: locale,
                ByteCountFormatter.string(fromByteCount: Int64(pack), countStyle: .file)
            ))
        }
        if parts.isEmpty, let detail = source.detail, !detail.isEmpty { parts.append(detail) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func structuredFacts(_ source: MobilePlaybackSource) -> String? {
        var parts = source.facts.quality
        if let container = source.facts.container?.uppercased(), !parts.contains(container) {
            parts.append(container)
        }
        if let codec = source.facts.videoCodec?.uppercased(), !parts.contains(codec) { parts.append(codec) }
        if let rate = source.facts.measuredFrameRate {
            parts.append(MobileLocalization.format("%.3g fps", locale: locale, rate))
        }
        if !source.facts.audioLanguages.isEmpty {
            parts.append("Audio: " + source.facts.audioLanguages.joined(separator: ", "))
        }
        if !source.facts.subtitleLanguages.isEmpty {
            parts.append("Subtitles: " + source.facts.subtitleLanguages.joined(separator: ", "))
        }
        if let bytes = source.facts.sizeBytes {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        } else if let pack = source.facts.packSizeBytes {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(pack), countStyle: .file) + " pack")
        }
        return parts.isEmpty ? nil : parts.uniqued().joined(separator: " · ")
    }

    private func capabilityLabel(_ source: MobilePlaybackSource) -> String {
        if purpose == .download { return "Download through your service" }
        return source.primaryAction == .prepare ? "Prepare source" : Self.playbackCapabilityLabel
    }

    private func capabilitySymbol(_ source: MobilePlaybackSource) -> String {
        if purpose == .download { return "arrow.down.circle" }
        return source.primaryAction == .prepare ? "arrow.clockwise.circle" : "play.circle"
    }

    private func playbackHint(_ source: MobilePlaybackSource) -> String {
        source.primaryAction == .prepare
            ? "Starts preparation for this source"
            : "Plays this release on this device"
    }

    private func noticeTitle(_ notice: MobileSourceNotice) -> String {
        let key = switch notice {
        case .coverage: "Limited coverage"
        case .unknown: "Availability unknown"
        case .unsupported: "Sources unavailable"
        case .limited: "Check limited"
        case .unavailable: "Unavailable"
        case .failed: "Couldn’t check sources"
        }
        return MobileLocalization.string(key, locale: locale)
    }

    private func noticeSymbol(_ notice: MobileSourceNotice) -> String {
        switch notice {
        case .coverage, .limited: "clock.badge.exclamationmark"
        case .unknown: "questionmark.circle"
        case .unsupported, .unavailable: "play.slash"
        case .failed: "exclamationmark.triangle"
        }
    }

    private func noticeText(_ notice: MobileSourceNotice) -> String {
        if case .coverage(let caveat) = notice { return coverageText(caveat) }
        return MobileLocalization.string(notice.message ?? "", locale: locale)
    }

    private func coverageText(_ caveat: StreamListCaveat) -> String {
        var parts: [String] = []
        if let since = caveat.staleSince {
            let relative = RelativeDateTimeFormatter()
            relative.locale = locale
            relative.unitsStyle = .full
            parts.append(MobileLocalization.format(
                "This list is from %@.", locale: locale,
                relative.localizedString(for: since, relativeTo: .now)
            ))
        }
        if caveat.unansweredSources > 0 {
            parts.append(MobileLocalization.format(
                caveat.unansweredSources == 1
                    ? "%lld source didn’t answer, so this list may be short."
                    : "%lld sources didn’t answer, so this list may be short.",
                locale: locale, Int64(caveat.unansweredSources)
            ))
        }
        if caveat.failedAddons > 0 {
            parts.append(MobileLocalization.format(
                caveat.failedAddons == 1
                    ? "%lld plugin didn’t answer, so this list may be short."
                    : "%lld plugins didn’t answer, so this list may be short.",
                locale: locale, Int64(caveat.failedAddons)
            ))
        }
        if caveat.lateSources > 0 {
            parts.append(MobileLocalization.format(
                caveat.lateSources == 1
                    ? "%lld source was still answering when this list appeared."
                    : "%lld sources were still answering when this list appeared.",
                locale: locale, Int64(caveat.lateSources)
            ))
        }
        return parts.joined(separator: " ")
    }
}

enum MobilePlaybackRecoveryPresentation: Equatable {
    case authorityLost
    case superseded
    case switchingRelease
    case finalReceiptFailure(String, retryAvailable: Bool)
    case handoffFailure(String, retryAvailable: Bool)
    case playingElsewhere(MobilePlaybackElsewhereNotice)
    case stillWatching
    case finished(hasNext: Bool)
    case playbackFailure(String)
    /// Every source this play had was tried and none could be delivered (`EndReason.isTitleUnavailable`).
    case titleUnavailable(title: String, canAddToWatchlist: Bool)
}

/// Owns the exact timing authority captured while the track sheet is still live. Passing this value into the
/// second sheet keeps SwiftUI from constructing an empty presentation if selection or playback retires between
/// the first sheet closing and the timing editor being presented.
@MainActor
struct MobileSubtitleTimingPresentation: Identifiable {
    let session: MobileNativePlayerSession
    let lease: MobileNativePlayerSession.SubtitleTimingLease
    nonisolated let id: UUID

    init?(session: MobileNativePlayerSession, ownsSession: () -> Bool) {
        guard ownsSession(), let lease = session.subtitleTimingLease() else { return nil }
        self.session = session
        self.lease = lease
        self.id = lease.id
    }

    func validated(ownsSession: () -> Bool) -> MobileSubtitleTimingPresentation? {
        ownsSession() && session.subtitleTimingOffset(for: lease) != nil ? self : nil
    }
}

/// The production player recovery overlay is also hosted directly by the deterministic UI fixture. That keeps
/// localization, focusable actions, accessibility order and stale-presentation replacement under one real view.
struct MobilePlaybackRecoveryOverlay: View {
    let presentation: MobilePlaybackRecoveryPresentation
    let onDone: () -> Void
    let onRetry: () -> Void
    let onContinue: () -> Void
    /// The title end state's "Choose a source" (the release picker) and "Add to Watchlist".
    var onChooseSource: () -> Void = {}
    var onAddToWatchlist: () -> Void = {}
    @Environment(\.locale) private var locale

    var body: some View {
        ZStack {
            Color.black.opacity(0.72).ignoresSafeArea().contentShape(Rectangle())
            card
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityAddTraits(.isModal)
    }

    @ViewBuilder private var card: some View {
        switch presentation {
        case .authorityLost:
            recoveryCard(identifier: "mobile_playback_authority_lost") {
                ContentUnavailableView(
                    "Profile changed", systemImage: "person.crop.circle.badge.exclamationmark",
                    description: Text("Playback stopped before another profile could use this source.")
                )
                doneButton
            }
        case .superseded:
            recoveryCard(identifier: "mobile_playback_superseded") {
                ContentUnavailableView(
                    "Playback changed", systemImage: "play.slash",
                    description: Text("A newer viewing was saved. Den left it unchanged and stopped this player.")
                )
                doneButton
            }
        case .switchingRelease:
            ProgressView("Switching Release…")
                .controlSize(.large)
                .tint(.white)
                .foregroundStyle(.white)
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
                .background(.black.opacity(0.72), in: Capsule())
                .accessibilityIdentifier("mobile_switching_release")
        case .finalReceiptFailure(let message, let retryAvailable):
            recoveryCard(identifier: "mobile_final_progress_failed") {
                recoveryText(title: "Progress not saved", message: localized(message))
                HStack {
                    doneButton.buttonStyle(.bordered)
                    Button("Try Again", action: onRetry).buttonStyle(.borderedProminent)
                        .disabled(!retryAvailable)
                        .accessibilityIdentifier("mobile_recovery_retry")
                }
            }
        case .handoffFailure(let message, let retryAvailable):
            recoveryCard(identifier: "mobile_next_episode_failed") {
                recoveryText(title: "Next episode unavailable", message: localized(message))
                HStack {
                    doneButton.buttonStyle(.bordered)
                    Button("Try Again", action: onRetry).buttonStyle(.borderedProminent)
                        .disabled(!retryAvailable)
                        .accessibilityIdentifier("mobile_recovery_retry")
                }
            }
        case .playingElsewhere(let notice):
            recoveryCard(identifier: "mobile_playing_elsewhere") {
                recoveryText(title: "Playing somewhere else", message: notice.text(locale: locale))
                HStack {
                    doneButton.buttonStyle(.bordered)
                    Button("Resume Here", action: onContinue).buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("mobile_recovery_continue")
                }
            }
        case .stillWatching:
            recoveryCard(identifier: "mobile_still_watching") {
                recoveryText(title: "Still watching?", message: localized(
                    "Den paused before starting another episode."
                ))
                HStack {
                    doneButton.buttonStyle(.bordered)
                    Button("Continue", action: onContinue).buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("mobile_recovery_continue")
                }
            }
        case .finished(let hasNext):
            recoveryCard(identifier: "mobile_episode_finished") {
                recoveryText(
                    title: "Episode finished",
                    message: localized(hasNext ? "Continue when you’re ready." : "You’re all caught up.")
                )
                HStack {
                    doneButton.buttonStyle(.bordered)
                    if hasNext {
                        Button("Play Next Episode", action: onContinue).buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("mobile_recovery_continue")
                    }
                }
            }
        case .playbackFailure(let message):
            recoveryCard(identifier: "mobile_playback_failed") {
                ContentUnavailableView(
                    "Playback unavailable", systemImage: "exclamationmark.triangle",
                    // Runtime recovery keys are not visible to SwiftUI catalog extraction. Resolve them through
                    // the shared native-app catalog so visible and VoiceOver text use the profile locale.
                    description: Text(verbatim: AppLocalization.string(message, locale: locale))
                )
                doneButton
            }
        case .titleUnavailable(let title, let canAddToWatchlist):
            recoveryCard(identifier: "mobile_title_unavailable") {
                ContentUnavailableView(
                    "\(title) isn’t available to play right now", systemImage: "play.slash"
                )
                Button("Choose a source", action: onChooseSource).buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("mobile_recovery_choose_source")
                if canAddToWatchlist {
                    Button("Add to Watchlist", action: onAddToWatchlist).buttonStyle(.bordered)
                        .accessibilityIdentifier("mobile_recovery_add_to_watchlist")
                }
                Button("Done", action: onDone).buttonStyle(.bordered)
                    .accessibilityIdentifier("mobile_recovery_done")
            }
        }
    }

    private func recoveryCard<Content: View>(
        identifier: String, @ViewBuilder content: () -> Content
    ) -> some View {
        // The card is its own accessibility container: a bare identifier on a non-element stack is propagated onto
        // every child, replacing their own identifiers (the title, message and Done button the card is built from).
        VStack(spacing: 16, content: content)
            .foregroundStyle(.white).padding(30).background(.black.opacity(0.9))
            .clipShape(RoundedRectangle(cornerRadius: 18)).padding(24)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier)
    }

    private func recoveryText(title: LocalizedStringKey, message: String) -> some View {
        VStack(spacing: 16) {
            Text(title).font(.title.bold()).accessibilityIdentifier("mobile_recovery_title")
            Text(verbatim: message).accessibilityIdentifier("mobile_recovery_message")
        }
    }

    private var doneButton: some View {
        Button("Done", action: onDone)
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("mobile_recovery_done")
    }

    private func localized(_ key: String) -> String {
        MobileLocalization.string(key, locale: locale)
    }
}

// swiftlint:disable:next type_body_length
struct MobileNativePlayerView: View {
    let session: MobileNativePlayerSession
    let releaseSources: [MobilePlaybackSource]
    let isChoosingRelease: Bool
    let isLoadingReleases: Bool
    var releaseWait: SourceWaitPhase?
    let sourceNotice: MobileSourceNotice?
    let handoffFailure: String?
    let onClose: () -> Void
    let onChangeSource: () -> Void
    let onRetrySource: () -> Void
    let onSelectRelease: (MobilePlaybackSource) -> Void
    let onCancelRelease: () -> Void
    /// Read at every UIKit callback so a sheet captured by a replaced player cannot mutate its old session.
    var ownsSession: () -> Bool = { true }
    @State private var showsTracks = false
    @State private var subtitleTimingPresentation: MobileSubtitleTimingPresentation?
    @State private var chromeVisible = true
    @State private var chromeActivity = 0
    @State private var chromeInteractionActive = false
    @State private var sharePlayRequest = SharePlayActivationRequest()
    @State private var sharePlayNotice: SharePlayActivationNotice?
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.locale) private var locale

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            playbackSurface
            subtitleLayer
            if showsOpening {
                if session.isSwitchingDecoder {
                    // Opaque: what AVKit draws meanwhile is its failure glyph for the decode path being left.
                    ZStack {
                        Color.black.ignoresSafeArea()
                        ProgressView("Switching decoder…")
                            .controlSize(.large)
                            .tint(.white)
                            .foregroundStyle(.white)
                    }
                    .accessibilityIdentifier("mobile_player_opening")
                } else if session.isSwitchingRelease {
                    // The release before this one failed or was refused; say so instead of a bare spinner.
                    ProgressView("Switching Release…")
                        .controlSize(.large)
                        .tint(.white)
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("mobile_player_opening")
                } else {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                        .accessibilityLabel(Text("Loading"))
                        .accessibilityIdentifier("mobile_player_opening")
                }
            }
            MobileScreenMirrorReporter(
                target: .init(sessionID: session.id, owner: session.backend.systemPlayback)
            ) { mirrored in
                session.backend.systemPlayback?.setScreenMirrored(mirrored)
            }
            if let systemPlayback = session.backend.systemPlayback {
                MobileSystemPlaybackOverlay(owner: systemPlayback, chromeVisible: chromeVisible)
                    .id(MobileSystemPlaybackAuthority(sessionID: session.id, owner: systemPlayback))
            }
            playerChrome
                .opacity(chromeVisible && session.transportControlsAvailable ? 1 : 0)
                .allowsHitTesting(chromeVisible && session.transportControlsAvailable)
            bufferStatusLine
            subtitleFailureOverlay
            statusOverlay
        }
        .animation(.easeOut(duration: 0.22), value: chromeVisible)
        .simultaneousGesture(TapGesture().onEnded { revealChrome() })
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showsTracks) { trackPicker }
        .sheet(item: $subtitleTimingPresentation) { presentation in
            MobileSubtitleTimingEditor(
                session: presentation.session, lease: presentation.lease, ownsSession: ownsSession
            )
            .presentationDetents([.medium])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: releasePickerPresented) {
            releasePicker
        }
        .alert(
            MobileLocalization.string("Getting the source ready… no progress yet", locale: locale),
            isPresented: Binding(get: { session.preparing?.offersActions == true }, set: { _ in })
        ) {
            Button(MobileLocalization.string("Try another source", locale: locale)) { session.tryAnotherSource() }
                .accessibilityIdentifier("mobile_try_another_source")
            Button(MobileLocalization.string("Cancel", locale: locale), role: .cancel) { onClose() }
                .accessibilityIdentifier("mobile_cancel_preparing")
        }
        .alert(sharePlayNoticeTitle, isPresented: sharePlayNoticeBinding) {
            Button(MobileLocalization.string("Retry", locale: locale)) { startSharePlay() }
                .accessibilityIdentifier("mobile_shareplay_retry")
            Button(MobileLocalization.string("Cancel", locale: locale), role: .cancel) {
                sharePlayNotice = nil
            }
        } message: {
            Text(verbatim: sharePlayNoticeMessage)
        }
        .onAppear { DenImagePipeline.logCacheSizes("at player open") }
        .onDisappear {
            sharePlayRequest.cancel()
            sharePlayNotice = nil
            DenImagePipeline.logCacheSizes("at player close")
        }
        .onChange(of: session.id) { _, _ in
            sharePlayRequest.cancel()
            sharePlayNotice = nil
            showsTracks = false
            subtitleTimingPresentation = nil
        }
        .onChange(of: session.transportControlsAvailable) { _, available in
            if !available {
                showsTracks = false
                subtitleTimingPresentation = nil
            }
        }
        .onChange(of: session.autoSkipPrompt) { previous, prompt in
            guard previous == nil || prompt == nil else { return }
            guard session.transportControlsAvailable else { return }
            showChrome()
            guard let prompt else { return }
            AccessibilityNotification.Announcement(
                prompt.segment.kind.localizedSkipLabel(locale: locale) + ". "
                    + SkipControlLocalization.automaticValue(prompt.secondsRemaining, locale: locale) + ". "
                    + SkipControlLocalization.automaticHint(locale: locale)
            ).post()
        }
        .task(id: chromeActivity) {
            guard chromeVisible else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard !Task.isCancelled, !chromeInteractionActive, session.autoSkipPrompt == nil else { return }
            chromeVisible = false
        }
    }

    private var releasePickerPresented: Binding<Bool> {
        Binding(
            get: { isChoosingRelease },
            set: { if !$0 { onCancelRelease() } }
        )
    }

    /// Kept as a concrete picker boundary so the composed active-player Retry route is regression-testable.
    var releasePicker: MobileSourcePicker {
        MobileSourcePicker(
            sources: releaseSources, isLoading: isLoadingReleases, wait: releaseWait,
            notice: sourceNotice, onRetry: onRetrySource, onSelect: onSelectRelease
        )
    }

    var playerChromeMounts: MobilePlayerChromeMounts {
        MobilePlayerChromeMounts(usesAether: session.backend.aetherEngine != nil)
    }

    private var playerChrome: some View {
        let mounts = playerChromeMounts
        return VStack(spacing: 0) {
            playerHeader
            Spacer(minLength: 16)
            if mounts.skipActions {
                softwareActions
            }
            if mounts.universalTransport {
                universalTransport
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var subtitleLayer: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 16)
            externalSubtitleOverlay
            if subtitleControlClearance > 0 {
                Color.clear.frame(height: subtitleControlClearance)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .allowsHitTesting(false)
    }

    private var subtitleControlClearance: CGFloat {
        if session.autoSkipPrompt != nil { return 128 }
        if session.activeSkip != nil { return 100 }
        return session.backend.aetherEngine == nil ? 0 : 52
    }

    private func revealChrome() {
        session.cancelPendingAutoSkip()
        showChrome()
    }

    private func showChrome() {
        chromeActivity &+= 1
        chromeVisible = true
    }

    @ViewBuilder private var externalSubtitleOverlay: some View {
        if let subtitle = session.externalSubtitleText, !subtitle.isEmpty {
            Text(subtitle)
                .font(.title3)
                .multilineTextAlignment(.center)
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.black.opacity(reduceTransparency ? 1 : 0.58), in: .rect(cornerRadius: 6))
                .frame(maxWidth: 720)
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
        }
    }

    @ViewBuilder private var subtitleFailureOverlay: some View {
        if let error = session.subtitleLoadError,
           let trackName = session.failedExternalSubtitleName {
            VStack {
                HStack(spacing: 12) {
                    Image(systemName: "captions.bubble.fill")
                        .foregroundStyle(.yellow)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: MobileLocalization.string(error, locale: locale))
                            .font(.headline)
                        Text(verbatim: trackName)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Button { session.retryExternalSubtitle() } label: {
                        if session.pendingExternalSubtitleID != nil {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("Retrying subtitle")
                        } else {
                            Text("Retry")
                        }
                    }
                        .buttonStyle(.borderedProminent)
                        .disabled(!session.externalSubtitleRetryAvailable)
                        .accessibilityIdentifier("mobile_subtitle_retry")
                        .accessibilityHint("Try again")
                }
                .padding(12)
                .frame(maxWidth: 720)
                .background(.regularMaterial, in: .rect(cornerRadius: 12))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("mobile_subtitle_failure")
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 72)
        }
    }

    private var playerHeader: some View {
        HStack(spacing: 12) {
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .contentShape(Rectangle())
            .accessibilityIdentifier("mobile_player_close")
            .accessibilityLabel("Done")
            .accessibilityHint("Stops playback and saves your position")

            title
                .frame(maxWidth: .infinity, alignment: .leading)

            // AVKit's own controls are off (`MobileAVPlayerSurfacePool`), and with them went its AirPlay button.
            AirPlayRouteButton()
                .frame(width: 44, height: 44)
                .accessibilityLabel("AirPlay")
            if let systemPlayback = session.backend.systemPlayback {
                MobilePictureInPictureButton(owner: systemPlayback)
            }

            Menu {
                if session.nextEpisode != nil {
                    Button("Play Next Episode", systemImage: "forward.end.fill") {
                        session.requestNextEpisode()
                    }
                }
                Button("Change Release", systemImage: "rectangle.stack", action: onChangeSource)
                Button("Audio & Subtitles", systemImage: "captions.bubble") { showsTracks = true }
                    .disabled(!hasTracks)
                if DenSharePlayCenter.isEnabled {
                    Button("Watch Together", systemImage: "shareplay") { startSharePlay() }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 19, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Playback options")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 4)
        .background {
            LinearGradient(
                colors: [.black.opacity(0.72), .black.opacity(0)],
                startPoint: .top, endPoint: .bottom
            )
            .padding(.horizontal, -20)
            .padding(.top, -16)
            .padding(.bottom, -24)
            .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var softwareActions: some View {
        if let skip = session.activeSkip {
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                VStack(spacing: 3) {
                    Button(skip.kind.localizedSkipLabel(locale: locale)) { session.skipActiveSegment() }
                        .buttonStyle(PlayerPillButtonStyle(prominent: true))
                        .accessibilityIdentifier("mobile_skip_action")
                        .accessibilityValue(autoSkipAccessibilityValue ?? "")
                        .accessibilityHint(session.autoSkipPrompt == nil
                            ? SkipControlLocalization.seekHint(locale: locale)
                            : SkipControlLocalization.automaticHint(locale: locale))
                    if let prompt = session.autoSkipPrompt {
                        Text(verbatim: SkipControlLocalization.countdown(
                            prompt.secondsRemaining, locale: locale
                        ))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white)
                            .accessibilityHidden(true)
                    }
                }
                if session.autoSkipPrompt != nil {
                    Button(SkipControlLocalization.keepWatching(locale: locale)) {
                        session.cancelPendingAutoSkip()
                    }
                    .buttonStyle(PlayerPillButtonStyle(prominent: false))
                    .accessibilityIdentifier("mobile_auto_skip_cancel")
                    .accessibilityHint(SkipControlLocalization.cancelHint(locale: locale))
                }
            }
            .padding(.bottom, 10)
        }
    }

    private var autoSkipAccessibilityValue: String? {
        session.autoSkipPrompt.map {
            SkipControlLocalization.automaticValue($0.secondsRemaining, locale: locale)
        }
    }

    private var universalTransport: some View {
        MobileUniversalTransport(
            session: session, revealChrome: revealChrome,
            setChromeInteraction: { chromeInteractionActive = $0 }
        )
    }

    @ViewBuilder private var playbackSurface: some View {
        if let engine = session.backend.aetherEngine {
            AetherPlayerSurface(engine: engine)
            .ignoresSafeArea()
            .accessibilityIdentifier("mobile_native_player")
        } else {
            MobileAVPlayerController(
                player: session.backend.player,
                subtitleText: session.externalSubtitleText,
                usesHighContrastSubtitles: colorSchemeContrast == .increased || reduceTransparency
            )
            .ignoresSafeArea()
            .accessibilityIdentifier("mobile_native_player")
        }
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            wideControls
            compactControls
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.black.opacity(reduceTransparency ? 0.94 : 0.68))
    }

    private var wideControls: some View {
        HStack(spacing: 12) {
            closeButton(labelStyle: .titleAndIcon)
            Spacer(minLength: 8)
            title
            Spacer(minLength: 8)
            skipButton
            if session.nextEpisode != nil {
                Button { session.requestNextEpisode() } label: {
                    Label("Next", systemImage: "forward.end.fill")
                }
                .buttonStyle(.borderedProminent)
                .accessibilityHint("Plays the next episode")
            }
            releaseButton
            tracksButton
        }
    }

    private var compactControls: some View {
        HStack(spacing: 8) {
            closeButton(labelStyle: .iconOnly)
            title
                .frame(maxWidth: .infinity)
            skipButton
            Menu {
                if session.nextEpisode != nil {
                    Button("Play Next Episode", systemImage: "forward.end.fill") {
                        session.requestNextEpisode()
                    }
                }
                Button("Change Release", systemImage: "rectangle.stack", action: onChangeSource)
                Button("Audio & Subtitles", systemImage: "captions.bubble") { showsTracks = true }
                    .disabled(!hasTracks)
                if DenSharePlayCenter.isEnabled {
                    Button("Watch Together", systemImage: "shareplay") { startSharePlay() }
                }
            } label: {
                Image(systemName: "ellipsis.circle.fill")
                    .font(.title2)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Playback options")
        }
    }

    private var title: some View {
        Text(session.episode?.label ?? session.item.title)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .font(.headline)
            .foregroundStyle(.white)
            .accessibilityAddTraits(.isHeader)
    }

    private func startSharePlay() {
        let owner = session
        let started = sharePlayRequest.start(
            activate: {
                await DenSharePlayCenter.shared.activate(
                    DenWatchActivity(identifier: owner.item.identifier, title: owner.item.title, episode: owner.episode)
                )
            },
            stillOwnsPlayer: {
                owner.retainsPlaybackAuthority && owner.transportControlsAvailable
            },
            receive: { sharePlayNotice = SharePlayActivationNotice($0) }
        )
        if started { sharePlayNotice = nil }
    }

    private var sharePlayNoticeBinding: Binding<Bool> {
        Binding(
            get: { sharePlayNotice != nil },
            set: { if !$0 { sharePlayNotice = nil } }
        )
    }

    private var sharePlayNoticeTitle: String {
        MobileLocalization.string(
            sharePlayNotice == .failed ? "Couldn’t start Watch Together" : "Watch Together unavailable",
            locale: locale
        )
    }

    private var sharePlayNoticeMessage: String {
        let key = switch sharePlayNotice {
        case .unavailable: "Start or join a FaceTime call, then try again."
        case .failed: "Den couldn’t start Watch Together. Try again."
        case nil: ""
        }
        return MobileLocalization.string(key, locale: locale)
    }

    @ViewBuilder private var skipButton: some View {
        if let skip = session.activeSkip {
            Button(skip.kind.localizedSkipLabel(locale: locale)) { session.skipActiveSegment() }
                .buttonStyle(.borderedProminent)
                .frame(minHeight: 44)
                .accessibilityHint(SkipControlLocalization.seekHint(locale: locale))
        }
    }

    private func closeButton(labelStyle: LabelStyleOption) -> some View {
        Button(action: onClose) {
            Group {
                if labelStyle == .iconOnly {
                    Image(systemName: "xmark.circle.fill")
                } else {
                    Label("Done", systemImage: "xmark.circle.fill")
                }
            }
            .frame(minWidth: 44, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityLabel("Done")
        .accessibilityHint("Stops playback and saves your position")
    }

    private var releaseButton: some View {
        Button(action: onChangeSource) {
            Label("Release", systemImage: "rectangle.stack").frame(minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityHint("Stops this release and lets you choose another")
    }

    private var tracksButton: some View {
        Button { showsTracks = true } label: {
            Label("Languages", systemImage: "captions.bubble").frame(minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!hasTracks)
        .accessibilityHint("Choose audio and subtitle tracks")
    }

    private var hasTracks: Bool {
        !session.audioTracks.isEmpty || !session.subtitleTracks.isEmpty || !session.externalSubtitles.isEmpty
    }

    /// "12 s ready · Downloading at 9 Mbps — this release needs 25 Mbps" over the top of the picture, either half
    /// alone when only it applies (`PlaybackSession.bufferStatus`, the line tvOS shows). Never interactive.
    @ViewBuilder private var bufferStatusLine: some View {
        if !blocksPlaybackControls, let line = playerStatusLine {
            VStack {
                Text(verbatim: line)
                    .font(.footnote)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(.top, 12)
                    .accessibilityIdentifier("mobile_player_buffer_status")
                Spacer()
            }
            .allowsHitTesting(false)
        }
    }

    private var playerStatusLine: String? {
        let line = [session.preparing.map { Self.preparingText($0, locale: locale) },
                    session.hearthHealthNotice,
                    session.bufferStatus.flatMap { Self.bufferStatusText($0, locale: locale) }]
            .compactMap { $0 }.joined(separator: "\n")
        return line.isEmpty ? nil : line
    }

    /// A reported percentage while a source prepares; never "0%", which reads as a broken counter.
    static func preparingText(_ preparing: SourceAvailability.Preparing, locale: Locale) -> String {
        preparing.percent.map { MobileLocalization.format("Preparing source… %lld%%", locale: locale, Int64($0)) }
            ?? MobileLocalization.string("Getting the source ready… no progress yet", locale: locale)
    }

    static func bufferStatusText(_ status: PlaybackSession.BufferStatus, locale: Locale) -> String? {
        let holding = status.holding ? MobileLocalization.string("Buffering before resuming", locale: locale) : nil
        let ready = status.readyMinutes.map { MobileLocalization.format("%lld min ready", locale: locale, Int64($0)) }
            ?? status.readySeconds.map { MobileLocalization.format("%lld s ready", locale: locale, Int64($0)) }
        let through = status.playsThroughInMinutes.map {
            MobileLocalization.format("plays through without stopping in ~%lld min", locale: locale, Int64($0))
        }
        let rate = status.shortfall.map {
            MobileLocalization.format("Downloading at %lld Mbps — this release needs %lld Mbps", locale: locale,
                                      Int64($0.arrivingMbps), Int64($0.neededMbps))
        }
        let parts = [holding, ready, through, rate].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    @ViewBuilder private var statusOverlay: some View {
        if blocksPlaybackControls, let recoveryPresentation {
            MobilePlaybackRecoveryOverlay(
                presentation: recoveryPresentation,
                onDone: onClose,
                onRetry: {
                    switch recoveryPresentation {
                    case .finalReceiptFailure: session.retryFinalReceipt()
                    case .handoffFailure: session.retryHandoff()
                    default: break
                    }
                },
                onContinue: {
                    if case .playingElsewhere = recoveryPresentation {
                        session.resumeAfterRemotePause()
                    } else {
                        session.requestNextEpisode()
                    }
                },
                onChooseSource: onChangeSource,
                onAddToWatchlist: { Task { await session.addToWatchlist() } }
            )
        }
    }

    /// The source is still opening: nothing has been drawn and the playhead hasn't moved, whatever the engine's
    /// state claims. Without it the viewer sees a black picture at 0:00 and cannot tell opening from broken.
    /// A decoder switch covers a source that has already started, until the new path shows its first frame.
    var showsOpening: Bool {
        session.transportControlsAvailable
            && (session.isSwitchingDecoder || (!session.hasStarted && session.phase != .paused))
            && !blocksPlaybackControls
    }

    private var blocksPlaybackControls: Bool {
        if session.phase == .authorityLost || session.phase == .superseded || session.phase == .retired {
            return true
        }
        if case .failed = session.phase { return true }
        return isLoadingReleases && !isChoosingRelease
            || session.finalReceiptFailure != nil
            || handoffFailure != nil
            || session.playElsewhereNotice != nil
            || session.showsStillWatching
    }

    private var recoveryPresentation: MobilePlaybackRecoveryPresentation? {
        if session.phase == .authorityLost {
            .authorityLost
        } else if session.phase == .superseded {
            .superseded
        } else if isLoadingReleases && !isChoosingRelease {
            .switchingRelease
        } else if let finalReceiptFailure = session.finalReceiptFailure {
            .finalReceiptFailure(finalReceiptFailure, retryAvailable: session.finalReceiptRetryAvailable)
        } else if let handoffFailure {
            .handoffFailure(handoffFailure, retryAvailable: session.handoffRetryAvailable)
        } else if let notice = session.playElsewhereNotice {
            .playingElsewhere(notice)
        } else if session.showsStillWatching {
            .stillWatching
        } else { switch session.phase {
        case .retired:
            .finished(hasNext: session.nextEpisode != nil)
        case .failed(let message):
            if session.endReason?.isTitleUnavailable == true {
                .titleUnavailable(title: session.item.title, canAddToWatchlist: !session.isInWatchlist)
            } else {
                .playbackFailure(message)
            }
        case .superseded, .authorityLost:
            nil // Rendered with highest priority above receipt/handoff recovery.
        case .preparing, .playing, .paused:
            nil
        } }
    }

    private var trackPicker: some View {
        NavigationStack {
            List {
                if !session.audioTracks.isEmpty {
                    Section("Audio") {
                        let rows = TrackMenuPresentation.audioRows(session.audioTracks, locale: locale)
                        ForEach(Array(zip(session.audioTracks, rows)), id: \.0.id) { track, row in
                            Button { session.select(track); showsTracks = false } label: {
                                trackLabel(row.title, detail: row.detail,
                                           selected: session.selectedAudioTrackID == track.id)
                            }
                        }
                    }
                }
                Section("Subtitles") {
                    let systemLimits = DenSystemPlaybackSubtitleLimits(
                        hasExternalSidecar: !session.externalSubtitles.isEmpty,
                        hasBitmap: session.subtitleTracks.contains(where: \.isBitmapSubtitle),
                        subtitleChangedAfterLoad: session.subtitleSelectionChangedAfterLoad
                            && session.selectedSubtitleTrackID != nil
                    )
                    Button { session.turnSubtitlesOff(); showsTracks = false } label: {
                        trackLabel("Off", selected: session.subtitlesAreOff)
                    }
                        .accessibilityHint("Disables subtitles for this playback")
                    let subtitleRows = TrackMenuPresentation.subtitleRows(session.subtitleTracks, locale: locale)
                    ForEach(Array(zip(session.subtitleTracks, subtitleRows)), id: \.0.id) { track, row in
                        Button { session.select(track); showsTracks = false } label: {
                            trackLabel(row.title, detail: row.detail,
                                       selected: session.selectedSubtitleTrackID == track.id)
                        }
                    }
                    let externalTitles = TrackMenuPresentation.externalTitles(
                        languages: session.externalSubtitles.map(\.language), locale: locale
                    )
                    ForEach(Array(zip(session.externalSubtitles, externalTitles)), id: \.0.id) { subtitle, title in
                        Button { session.selectExternalSubtitle(subtitle); showsTracks = false } label: {
                            trackLabel(title, detail: subtitle.detail,
                                       selected: session.selectedExternalSubtitleID == subtitle.id)
                        }
                    }
                    MobileSubtitleLimitsNotices(limits: systemLimits)
                    if let error = session.subtitleLoadError {
                        Text(verbatim: MobileLocalization.string(error, locale: locale))
                            .font(.footnote).foregroundStyle(.red)
                    }
                    if session.subtitleTimingAvailable {
                        Button {
                            guard let presentation = MobileSubtitleTimingPresentation(
                                session: session, ownsSession: ownsSession
                            ) else { return }
                            showsTracks = false
                            DispatchQueue.main.async {
                                subtitleTimingPresentation = presentation.validated(ownsSession: ownsSession)
                            }
                        } label: {
                            Label("Adjust subtitle timing", systemImage: "arrow.left.and.right")
                        }
                        Button("Reset timing") { session.resetSubtitleTiming() }
                            .disabled(session.subtitleTimingOffset == 0)
                    }
                }
            }
            .navigationTitle("Audio & Subtitles")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showsTracks = false }
                }
            }
            .accessibilityIdentifier("mobile_track_picker")
        }
        .presentationDetents([.medium, .large])
    }

    private func trackLabel(_ label: String, detail: String? = nil, selected: Bool) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(verbatim: label)
                if let detail, !detail.isEmpty {
                    Text(verbatim: detail).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if selected { Image(systemName: "checkmark") }
        }
        .accessibilityValue(selected ? "Selected" : "Not selected")
    }
}

private struct MobileSubtitleLimitsNotices: View {
    let limits: DenSystemPlaybackSubtitleLimits

    @ViewBuilder var body: some View {
        if limits.externalSidecarStaysInApp {
            notice(
                "External subtitles stay in Den. Use an embedded subtitle track for Picture in Picture or AirPlay.",
                systemImage: "airplayvideo.badge.exclamationmark"
            )
        }
        if limits.recordedBitmapUsesNativeText && limits.liveBitmapStaysInApp {
            notice(
                "Native Picture in Picture and AirPlay convert recorded bitmap subtitles to text; live bitmap subtitles stay in Den.",
                systemImage: "captions.bubble.fill"
            )
        }
        if limits.laterSubtitleSelectionMayStayInApp {
            notice(
                "A subtitle changed during playback may stay in Den until the next playback.",
                systemImage: "captions.bubble.fill"
            )
        }
    }

    private func notice(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

private struct MobilePictureInPictureButton: View {
    @ObservedObject var owner: DenSystemPlaybackOwner

    var body: some View {
        if owner.isPictureInPictureAvailable {
            Button { owner.startPictureInPicture() } label: {
                Image(systemName: "pip.enter")
                    .font(.system(size: 19, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Picture in Picture")
            .accessibilityHint("Keeps the video visible over other apps")
            .accessibilityIdentifier("mobile_picture_in_picture")
        }
    }
}

private struct MobileSystemPlaybackOverlay: View {
    @ObservedObject var owner: DenSystemPlaybackOwner
    let chromeVisible: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        VStack {
            if owner.airPlayPictureStaysLocal {
                Label(
                    MobileLocalization.string(
                        "AirPlay is playing audio only. Video stays on this device.", locale: locale
                    ),
                    systemImage: "airplayaudio"
                )
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.black.opacity(0.84), in: Capsule())
                .accessibilityIdentifier("mobile_airplay_audio_only_notice")
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer()
        }
        .padding(.top, chromeVisible ? 76 : 16)
        .padding(.horizontal, 20)
        .animation(.easeOut(duration: 0.2), value: owner.airPlayPictureStaysLocal)
        .allowsHitTesting(false)
        .onChange(of: owner.airPlayPictureStaysLocal) { _, active in
            guard active else { return }
            AccessibilityNotification.Announcement(
                MobileLocalization.string(
                    "AirPlay is playing audio only. Video stays on this device.", locale: locale
                )
            ).post()
        }
        .alert(
            Text(verbatim: MobileLocalization.string("Picture in Picture couldn’t start", locale: locale)),
            isPresented: Binding(
                get: { owner.pictureInPictureFailure != nil },
                set: { if !$0 { owner.dismissPictureInPictureFailure() } }
            )
        ) {
            Button(MobileLocalization.string("Retry", locale: locale)) {
                owner.retryPictureInPicture()
            }
            Button(MobileLocalization.string("Dismiss", locale: locale), role: .cancel) {
                owner.dismissPictureInPictureFailure()
            }
        } message: {
            Text(verbatim: MobileLocalization.string(
                "Try again, or keep watching in Den.", locale: locale
            ))
        }
    }
}

struct MobileSystemPlaybackAuthority: Hashable {
    let sessionID: UUID
    let ownerID: ObjectIdentifier?

    init(sessionID: UUID, owner: DenSystemPlaybackOwner?) {
        self.sessionID = sessionID
        ownerID = owner.map(ObjectIdentifier.init)
    }

    init(sessionID: UUID, ownerID: ObjectIdentifier?) {
        self.sessionID = sessionID
        self.ownerID = ownerID
    }
}

/// The 4 Hz playhead is intentionally observed below the full-screen player. A tick redraws only this compact
/// transport instead of rebuilding the video surface, subtitle layer, menus, sheets, and status overlays.
private struct MobileUniversalTransport: View {
    let session: MobileNativePlayerSession
    let revealChrome: () -> Void
    let setChromeInteraction: (Bool) -> Void
    @State private var scrubPosition = 0.0
    @State private var isScrubbing = false

    var body: some View {
        HStack(spacing: 2) {
            Button { session.seek(to: max(0, session.progress.time - 10)) } label: {
                Image(systemName: "gobackward.10")
            }
            .buttonStyle(PlayerTransportButtonStyle(size: 40))
            .accessibilityLabel("Back 10 Seconds")
            Button { session.togglePlayback() } label: {
                Image(systemName: session.phase == .playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 20, weight: .semibold))
            }
            .buttonStyle(PlayerTransportButtonStyle(size: 42))
            .accessibilityLabel(session.phase == .playing ? "Pause" : "Play")
            Button { session.seek(to: min(session.progress.duration, session.progress.time + 10)) } label: {
                Image(systemName: "goforward.10")
            }
            .buttonStyle(PlayerTransportButtonStyle(size: 40))
            .accessibilityLabel("Forward 10 Seconds")
            if session.nextEpisode != nil {
                Button { session.requestNextEpisode() } label: { Image(systemName: "forward.end.fill") }
                    .buttonStyle(PlayerTransportButtonStyle(size: 40))
                    .accessibilityLabel("Next Episode")
                    .accessibilityHint("Plays the next episode")
            }
            Text(Timecode.string(isScrubbing ? scrubPosition : session.progress.time))
                .frame(minWidth: 42, alignment: .trailing)
            CompactPlayerSlider(
                value: $scrubPosition, upperBound: max(1, session.progress.duration),
                onEditingChanged: { editing in
                    isScrubbing = editing
                    setChromeInteraction(editing)
                    revealChrome()
                    if !editing { session.seek(to: scrubPosition) }
                }
            )
            .frame(height: 28)
            .accessibilityLabel("Playback position")
            Text("−" + Timecode.string(max(0, session.progress.duration - session.progress.time)))
                .frame(minWidth: 48, alignment: .leading)
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.9), radius: 3, y: 1)
        .frame(maxWidth: 760)
        .onAppear { scrubPosition = session.progress.time }
        .onChange(of: session.progress.time) { _, time in
            if !isScrubbing { scrubPosition = time }
        }
    }
}

/// The system AirPlay picker, in the player's own chrome.
private struct AirPlayRouteButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.prioritizesVideoDevices = true
        return picker
    }

    func updateUIView(_ picker: AVRoutePickerView, context: Context) {}
}

private struct PlayerTransportButtonStyle: ButtonStyle {
    var size: CGFloat = 44

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 19, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            // The whole frame is the target, not just the glyph's drawn pixels: without it a tap beside the
            // 19 pt symbol landed on nothing and play/pause, ±10 s and next read as broken.
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct CompactPlayerSlider: UIViewRepresentable {
    @Binding var value: Double
    let upperBound: Double
    let onEditingChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ThinPlayerSlider {
        let slider = ThinPlayerSlider()
        slider.minimumValue = 0
        slider.minimumTrackTintColor = .white
        slider.maximumTrackTintColor = UIColor.white.withAlphaComponent(0.28)
        slider.setThumbImage(Self.thumbImage, for: .normal)
        slider.setThumbImage(Self.thumbImage, for: .highlighted)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.began(_:)), for: .touchDown)
        slider.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        slider.addTarget(
            context.coordinator, action: #selector(Coordinator.ended(_:)),
            for: [.touchUpInside, .touchUpOutside, .touchCancel]
        )
        return slider
    }

    func updateUIView(_ slider: ThinPlayerSlider, context: Context) {
        context.coordinator.parent = self
        slider.maximumValue = Float(max(1, upperBound))
        if !slider.isTracking { slider.value = Float(min(max(value, 0), upperBound)) }
    }

    @MainActor final class Coordinator: NSObject {
        var parent: CompactPlayerSlider
        init(_ parent: CompactPlayerSlider) { self.parent = parent }

        @objc func began(_ slider: UISlider) { parent.onEditingChanged(true) }
        @objc func changed(_ slider: UISlider) { parent.value = Double(slider.value) }
        @objc func ended(_ slider: UISlider) {
            parent.value = Double(slider.value)
            parent.onEditingChanged(false)
        }
    }

    private static let thumbImage: UIImage = {
        let size = CGSize(width: 12, height: 12)
        return UIGraphicsImageRenderer(size: size).image { context in
            UIColor.white.setFill()
            context.cgContext.fillEllipse(in: CGRect(origin: .zero, size: size))
        }
    }()
}

private final class ThinPlayerSlider: UISlider {
    override func trackRect(forBounds bounds: CGRect) -> CGRect {
        let original = super.trackRect(forBounds: bounds)
        return CGRect(x: original.minX, y: original.midY - 1, width: original.width, height: 2)
    }
}

private struct PlayerPillButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
            .background(.black.opacity(prominent ? 0.76 : 0.54), in: Capsule())
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.76 : 1)
    }
}

private enum LabelStyleOption { case titleAndIcon, iconOnly }

/// Retains one fully-loaded AVKit surface between presentations. Constructing AVPlayerViewController and forcing
/// its overlay hierarchy to load inside `fullScreenCover` was the largest part of the measured open hitch. Home
/// prewarms this after first content; a Play tap then attaches only the session player and lightweight SwiftUI
/// chrome. Keeping one surface also avoids rebuilding PiP/Now Playing plumbing on every release change.
@MainActor
final class MobileAVPlayerSurfacePool {
    static let shared = MobileAVPlayerSurfacePool()

    private var storedController: AVPlayerViewController?
    private let subtitle = UILabel()

    func prewarm() { _ = controller() }

    func prepared(player: AVPlayer, subtitleText: String?, highContrast: Bool) -> AVPlayerViewController {
        let controller = controller()
        if controller.player !== player { controller.player = player }
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        subtitle.text = subtitleText
        subtitle.isHidden = subtitleText?.isEmpty != false
        subtitle.font = .preferredFont(forTextStyle: .title3)
        subtitle.backgroundColor = highContrast ? .black : UIColor.black.withAlphaComponent(0.55)
        return controller
    }

    func detach(_ controller: AVPlayerViewController) {
        guard storedController === controller else { return }
        controller.player = nil
        subtitle.text = nil
        subtitle.isHidden = true
    }

    private func controller() -> AVPlayerViewController {
        if let storedController { return storedController }
        let controller = AVPlayerViewController()
        controller.showsPlaybackControls = false
        controller.allowsPictureInPicturePlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.updatesNowPlayingInfoCenter = true
        controller.loadViewIfNeeded()
        controller.view.backgroundColor = .black

        subtitle.translatesAutoresizingMaskIntoConstraints = false
        subtitle.textAlignment = .center
        subtitle.numberOfLines = 0
        subtitle.textColor = .white
        subtitle.adjustsFontForContentSizeCategory = true
        subtitle.layer.cornerRadius = 6
        subtitle.layer.masksToBounds = true
        subtitle.layer.shadowColor = UIColor.black.cgColor
        subtitle.layer.shadowOpacity = 1
        subtitle.layer.shadowRadius = 3
        subtitle.layer.shadowOffset = .zero
        if let overlay = controller.contentOverlayView {
            overlay.addSubview(subtitle)
            NSLayoutConstraint.activate([
                subtitle.leadingAnchor.constraint(greaterThanOrEqualTo: overlay.leadingAnchor, constant: 24),
                subtitle.trailingAnchor.constraint(lessThanOrEqualTo: overlay.trailingAnchor, constant: -24),
                subtitle.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
                subtitle.bottomAnchor.constraint(equalTo: overlay.safeAreaLayoutGuide.bottomAnchor, constant: -54),
            ])
        }
        storedController = controller
        return controller
    }
}

/// Reports only an actual mirrored receiver for this player's scene. `isCaptured` and
/// `sceneCaptureState` also become active for screen recording, where the software picture still stays
/// local and the AirPlay audio-only notice must remain truthful.
struct MobileScreenMirrorReceiver {
    let identity: ObjectIdentifier
    let mirroredSource: ObjectIdentifier?

    init(_ receiver: AnyObject, mirroredSource: AnyObject?) {
        identity = ObjectIdentifier(receiver)
        self.mirroredSource = mirroredSource.map(ObjectIdentifier.init)
    }
}

struct MobileScreenMirrorReading: Equatable {
    let isMirrored: Bool

    init(source: AnyObject?, receivers: [MobileScreenMirrorReceiver]) {
        guard let source else {
            isMirrored = false
            return
        }
        let sourceID = ObjectIdentifier(source)
        isMirrored = receivers.contains {
            $0.identity != sourceID && $0.mirroredSource == sourceID
        }
    }
}

struct MobileScreenMirrorReportState {
    private(set) var target: MobileSystemPlaybackAuthority?
    private(set) var lastValue: Bool?

    mutating func changedValue(
        for reading: MobileScreenMirrorReading,
        target nextTarget: MobileSystemPlaybackAuthority
    ) -> Bool? {
        if target != nextTarget {
            target = nextTarget
            lastValue = nil
        }
        guard reading.isMirrored != lastValue else { return nil }
        lastValue = reading.isMirrored
        return reading.isMirrored
    }
}

enum MobileScreenMirrorSceneUpdates {
    static let notification = Notification.Name("MobileScreenMirrorSceneEffectiveGeometryDidChange")

    static func deliver(_ scene: AnyObject, center: NotificationCenter = .default) {
        center.post(name: notification, object: scene)
    }
}

private struct MobileScreenMirrorReporter: UIViewRepresentable {
    let target: MobileSystemPlaybackAuthority
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> MobileScreenMirrorReporterView {
        MobileScreenMirrorReporterView(target: target, onChange: onChange)
    }

    func updateUIView(_ view: MobileScreenMirrorReporterView, context: Context) {
        view.update(target: target, onChange: onChange)
    }
}

@MainActor
final class MobileScreenMirrorReporterView: UIView {
    private var target: MobileSystemPlaybackAuthority
    private var onChange: (Bool) -> Void
    private let notificationCenter: NotificationCenter
    private let injectedSceneProvider: (() -> AnyObject?)?
    private let injectedReadingProvider: (() -> MobileScreenMirrorReading)?
    private var reportState = MobileScreenMirrorReportState()

    init(
        target: MobileSystemPlaybackAuthority,
        onChange: @escaping (Bool) -> Void,
        notificationCenter: NotificationCenter = .default,
        sceneProvider: (() -> AnyObject?)? = nil,
        readingProvider: (() -> MobileScreenMirrorReading)? = nil
    ) {
        self.target = target
        self.onChange = onChange
        self.notificationCenter = notificationCenter
        injectedSceneProvider = sceneProvider
        injectedReadingProvider = readingProvider
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        // Scene capture is the supported mounted signal for recording, AirPlay and mirroring. Re-read the
        // receiver topology on each transition so recording alone remains distinct from a mirrored receiver.
        registerForTraitChanges(
            [UITraitSceneCaptureState.self], action: #selector(sceneCaptureStateDidChange)
        )
        notificationCenter.addObserver(
            self, selector: #selector(sceneGeometryDidChange(_:)),
            name: MobileScreenMirrorSceneUpdates.notification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        notificationCenter.removeObserver(self)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        report()
    }

    func update(target: MobileSystemPlaybackAuthority, onChange: @escaping (Bool) -> Void) {
        let targetChanged = self.target != target
        self.target = target
        self.onChange = onChange
        // Ordinary SwiftUI renders can call update many times per frame of player state. Screen attachment is
        // event-driven below; only a new session/owner needs an immediate fresh inventory and initial value.
        if targetChanged { report() }
    }

    @objc func report() {
        let reading = injectedReadingProvider?() ?? Self.reading(for: window?.windowScene)
        if let changed = reportState.changedValue(for: reading, target: target) {
            onChange(changed)
        }
    }

    @objc func sceneCaptureStateDidChange() {
        report()
    }

    @objc private func sceneGeometryDidChange(_ notification: Notification) {
        guard let deliveredScene = notification.object as AnyObject?,
              let currentScene = injectedSceneProvider?() ?? window?.windowScene,
              deliveredScene === currentScene else { return }
        report()
    }

    private static func reading(for scene: UIWindowScene?) -> MobileScreenMirrorReading {
        MobileScreenMirrorReading(
            source: scene?.screen,
            receivers: attachedScreens().map {
                MobileScreenMirrorReceiver($0, mirroredSource: $0.mirrored)
            }
        )
    }

    /// `connectedScenes` is not a receiver inventory: default mirroring does not create an app-owned scene.
    /// UIKit has no complete nondeprecated replacement for this public class getter, so call that getter
    /// dynamically and keep the deprecated API out of ordinary source/build warnings.
    private static func attachedScreens() -> [UIScreen] {
        let selector = NSSelectorFromString("screens")
        guard let raw = (UIScreen.self as AnyObject).perform(selector)?.takeUnretainedValue(),
              let screens = raw as? [UIScreen] else { return [] }
        return screens
    }
}

private struct MobileAVPlayerController: UIViewControllerRepresentable {
    let player: AVPlayer
    let subtitleText: String?
    let usesHighContrastSubtitles: Bool

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        MobileAVPlayerSurfacePool.shared.prepared(
            player: player, subtitleText: subtitleText, highContrast: usesHighContrastSubtitles
        )
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        _ = MobileAVPlayerSurfacePool.shared.prepared(
            player: player, subtitleText: subtitleText, highContrast: usesHighContrastSubtitles
        )
    }

    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: ()) {
        MobileAVPlayerSurfacePool.shared.detach(controller)
    }
}
