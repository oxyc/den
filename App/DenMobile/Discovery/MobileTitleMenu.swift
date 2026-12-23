import DenKit
import DenLibraryClient
import Observation
import SwiftUI
import UIKit

enum MobileTitleMutationAction: Equatable, Sendable {
    case watchlist, seen, reaction, episodeSeen, seasonSeen, continueWatching, comingUp

    var failureMessageKey: String {
        switch self {
        case .watchlist: "Couldn’t update Watchlist. Your current state is still shown."
        case .seen: "Couldn’t update Seen. Your current state is still shown."
        case .reaction: "Couldn’t save your reaction. Your current reaction is still shown."
        case .episodeSeen: "Couldn’t update this episode. Its current state is still shown."
        case .seasonSeen: "Couldn’t update this season. Its current state is still shown."
        case .continueWatching: "Couldn’t remove this title from Continue Watching. It is still shown."
        case .comingUp: "Couldn’t remove this title from Coming Up. It is still shown."
        }
    }
}

/// Owns one card's mutation receipt. A newer attempt retires every older answer, and a Retry consumes the exact
/// failed desired-state operation once. The view still supplies the live authority check at both ends of the await.
@MainActor
@Observable
final class MobileTitleMutationOutcome {
    struct Failure: Identifiable, Equatable {
        let id: Int
        let action: MobileTitleMutationAction
    }

    private(set) var failure: Failure?
    private(set) var isSaving = false
    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var retryOperation: (@MainActor () async -> Bool)?
    @ObservationIgnored private var retryAuthority: (@MainActor () -> Bool)?

    /// Poster grids keep only an optional pointer-sized State value. The reference receipt is created for the few
    /// cards a viewer actually mutates, not for every card that merely exposes a menu.
    static func acquire(_ outcome: inout MobileTitleMutationOutcome?) -> MobileTitleMutationOutcome {
        if let outcome { return outcome }
        let created = MobileTitleMutationOutcome()
        outcome = created
        return created
    }

    func perform(action: MobileTitleMutationAction,
                 whileCurrent: @escaping @MainActor () -> Bool,
                 operation: @escaping @MainActor () async -> Bool) {
        start(action: action, whileCurrent: whileCurrent, operation: operation)
    }

    func retry() {
        guard !isSaving, let failed = failure,
              let operation = retryOperation, let authority = retryAuthority else { return }
        // Clear before starting, so a second activation of the alert button cannot enqueue the same Retry twice.
        failure = nil
        retryOperation = nil
        retryAuthority = nil
        start(action: failed.action, whileCurrent: authority, operation: operation)
    }

    func dismissFailure() {
        guard !isSaving else { return }
        failure = nil
        retryOperation = nil
        retryAuthority = nil
    }

    func retire() {
        sequence &+= 1
        task?.cancel()
        task = nil
        isSaving = false
        failure = nil
        retryOperation = nil
        retryAuthority = nil
    }

    private func start(action: MobileTitleMutationAction,
                       whileCurrent: @escaping @MainActor () -> Bool,
                       operation: @escaping @MainActor () async -> Bool) {
        sequence &+= 1
        let expected = sequence
        task?.cancel()
        failure = nil
        retryOperation = nil
        retryAuthority = nil
        guard whileCurrent() else { isSaving = false; return }
        isSaving = true
        task = Task { @MainActor [weak self] in
            let succeeded = await operation()
            guard let self, expected == sequence, !Task.isCancelled else { return }
            task = nil
            isSaving = false
            guard whileCurrent() else { return }
            guard !succeeded else { return }
            failure = Failure(id: expected, action: action)
            retryOperation = operation
            retryAuthority = whileCurrent
        }
    }
}

struct MobileTitleMutationAlertModifier: ViewModifier {
    let outcome: MobileTitleMutationOutcome?
    let locale: Locale

    func body(content: Content) -> some View {
        content.alert(
            MobileLocalization.string("Couldn’t save change", locale: locale),
            isPresented: Binding(
                get: { outcome?.failure != nil },
                set: { shown in if !shown { outcome?.dismissFailure() } }
            )
        ) {
            Button(MobileLocalization.string("Retry", locale: locale)) { outcome?.retry() }
                .accessibilityIdentifier("mobile_title_mutation_retry")
            Button(MobileLocalization.string("Cancel", locale: locale), role: .cancel) {
                outcome?.dismissFailure()
            }
        } message: {
            if let failure = outcome?.failure {
                Text(MobileLocalization.string(failure.action.failureMessageKey, locale: locale))
            }
        }
    }
}

extension View {
    func mobileTitleMutationAlert(
        _ outcome: MobileTitleMutationOutcome?, locale: Locale
    ) -> some View {
        modifier(MobileTitleMutationAlertModifier(outcome: outcome, locale: locale))
    }
}

/// A title card's long-press menu, with the poster as its preview, and the same actions for VoiceOver: the web
/// poster's ⋯ (`TitleMenu`), performed by the library, episode and playback calls the title page makes.
struct MobileTitleMenuModifier: ViewModifier {
    let state: MobileAppState
    let library: LibraryModel
    let item: MediaItem
    let context: MobileContentContext
    let allowsDiscovery: Bool
    let posterPath: String?
    let continueWatching: Bool
    /// The card is on the Coming up row.
    var comingUp = false
    /// The episode a series resumes at, from Continue Watching; nil for a film or a series not under way.
    let resume: EpisodeCoord?
    /// Shared with the card's badge so one mounted poster owns one exact-title observation identity.
    let record: LibraryRecord?
    @State private var outcome: MobileTitleMutationOutcome?
    @State private var confirmsSeriesReset = false
    @Environment(\.locale) private var locale
    @Environment(\.displayScale) private var displayScale
    private static let previewWidth: CGFloat = 260

    func body(content: Content) -> some View {
        content
            .contextMenu {
                actionButtons
            } preview: {
                MobileArtwork(
                    url: TMDBImage().poster(
                        posterPath, DenImagePipeline.posterSize(displayWidth: Self.previewWidth, displayScale: displayScale)
                    ),
                    title: item.title
                )
                    .aspectRatio(2 / 3, contentMode: .fit)
                    .frame(width: Self.previewWidth)
            }
            .accessibilityActions { actionButtons }
            .confirmationDialog("Mark every episode unwatched?", isPresented: $confirmsSeriesReset) {
                Button("Unwatch All Episodes", role: .destructive) { setSeen(false) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This clears progress for this series on every linked Den device.")
            }
            .mobileTitleMutationAlert(outcome, locale: locale)
            .onChange(of: context) { _, _ in retireOutcome() }
            .onChange(of: mutationAuthorityKey) { _, _ in retireOutcome() }
            .onChange(of: item.identifier) { _, _ in retireOutcome() }
            .onDisappear { retireOutcome() }
    }

    private var playbackSession: PairedLibrarySession? {
        state.playbackSession(for: library, context: context)
    }

    private var titleAdministrationSession: PairedLibrarySession? {
        state.titleAdministrationSession(for: library, context: context)
    }

    private var mutationAuthorityKey: String {
        _ = library.presentationRevision
        return "\(ObjectIdentifier(library)):\(context.authority):"
            + library.presentationAuthorityRevision(for: item.identifier)
    }

    private var actions: [TitleMenuAction] {
        var menu = TitleMenu(type: item.mediaType)
        menu.resume = resume
        menu.playTargets = playbackSession?.playTargets.map(\.id) ?? []
        menu.listed = record?.status.value == .watchlist
        menu.seen = record?.status.value == .watched
        menu.reaction = record?.reaction.value
        menu.continueWatching = continueWatching
        menu.comingUp = comingUp
        // The series' season layout comes from TMDB, which a Kid profile does not query.
        menu.canMarkSeriesSeen = allowsDiscovery
        return menu.actions
    }

    @ViewBuilder private var actionButtons: some View {
        ForEach(actions, id: \.self) { action in button(action) }
    }

    @ViewBuilder private func button(_ action: TitleMenuAction) -> some View {
        switch action {
        case .play(let resume):
            Button { play(resume) } label: {
                Label(resume.map {
                    MobileLocalization.format("Resume S%lld · E%lld", locale: locale,
                                              Int64($0.season), Int64($0.episode))
                } ?? MobileLocalization.string("Play", locale: locale), systemImage: "play.fill")
            }
        case .playOn(let device):
            if let target = playbackSession?.playTargets.first(where: { $0.id == device }) {
                Button { send(to: target) } label: {
                    Label(MobileLocalization.format("Play on %@", locale: locale, MobilePlaybackModel.name(for: target)),
                          systemImage: "tv")
                }
            }
        case .watchlist(let listed):
            Button { toggleWatchlist() } label: {
                Label(MobileLocalization.string(listed ? "Remove from Watchlist" : "Add to Watchlist", locale: locale),
                      systemImage: listed ? "bookmark.slash" : "bookmark")
            }
            .disabled(outcome?.isSaving == true)
        case .seen(let seen):
            Button {
                if seen, item.mediaType == .tv { confirmsSeriesReset = true } else { setSeen(!seen) }
            } label: {
                Label(MobileLocalization.string(seen ? "Mark Unseen" : "Mark Seen", locale: locale),
                      systemImage: seen ? "eye.slash" : "eye")
            }
            .disabled(outcome?.isSaving == true)
        case .reaction(let reaction, let selected):
            Button { react(selected ? nil : reaction) } label: {
                Label(MobileLocalization.string(Self.label(reaction), locale: locale),
                      systemImage: selected ? "checkmark" : Self.icon(reaction))
            }
            .disabled(outcome?.isSaving == true)
        case .removeFromContinueWatching, .removeFromComingUp:
            Button { action == .removeFromComingUp ? dismissFromComingUp() : dismissFromContinueWatching() } label: {
                Label(MobileLocalization.string(action == .removeFromComingUp ? "Remove from Coming Up"
                                                    : "Remove from Continue Watching", locale: locale),
                      systemImage: "xmark.circle")
            }
            .disabled(outcome?.isSaving == true)
        case .share:
            if MobileTitleShare.url(for: item) != nil {
                Button { share() } label: {
                    Label(MobileLocalization.string("Share", locale: locale), systemImage: "square.and.arrow.up")
                }
            }
        }
    }

    static func label(_ reaction: Reaction) -> String {
        switch reaction {
        case .dislike: "Not for Me"
        case .like: "Like"
        case .love: "Love"
        case .seen: "Seen"
        }
    }

    private static func icon(_ reaction: Reaction) -> String {
        switch reaction {
        case .dislike: "hand.thumbsdown"
        case .like: "hand.thumbsup"
        case .love: "heart"
        case .seen: "eye"
        }
    }

    private func play(_ resume: EpisodeCoord?) {
        guard let lease = library.presentationLease(for: item.identifier),
              library.permitsPresentation(lease) else { return }
        Task {
            await state.nativePlayback.begin(
                item: item, episode: resume, runtimeMinutes: nil, state: state,
                library: library, context: context, automaticallyChoose: true
            )
        }
    }

    private func share() {
        guard let lease = library.presentationLease(for: item.identifier),
              library.permitsPresentation(lease),
              context.isCurrent(in: state, library: library) else { return }
        MobileTitleShare.present(item)
    }

    private func send(to target: LibraryDeviceDirectory.Device) {
        guard let lease = library.presentationLease(for: item.identifier),
              library.permitsPresentation(lease), let session = playbackSession else { return }
        Task {
            await MobilePlaybackModel().send(
                item: item, episode: resume, target: target, session: session,
                context: .init(
                    state: state, library: library, authority: context, presentation: lease
                ),
                followsResults: false
            )
        }
    }

    private func write(_ action: MobileTitleMutationAction,
                       _ change: @escaping @MainActor (LibraryModel.PresentationLease) async -> Bool) {
        guard outcome?.isSaving != true, context.isCurrent(in: state, library: library),
              let presentation = library.presentationLease(for: item.identifier) else { return }
        let receipt = MobileTitleMutationOutcome.acquire(&outcome)
        receipt.perform(action: action, whileCurrent: {
            context.isCurrent(in: state, library: library)
                && library.permitsPresentation(presentation)
        }, operation: { await change(presentation) })
    }

    private func retireOutcome() {
        outcome?.retire()
        outcome = nil
    }

    private func toggleWatchlist() {
        let listed = !library.isInWatchlist(item.identifier)
        write(.watchlist) { presentation in
            await library.setWatchlist(item, listed: listed, whilePresenting: presentation)
        }
    }

    private func react(_ reaction: Reaction?) {
        write(.reaction) { presentation in
            await library.react(item, reaction, whilePresenting: presentation)
        }
    }

    private func dismissFromContinueWatching() {
        write(.continueWatching) { presentation in
            await MobileContinueWatching.dismiss(
                item.identifier, state: state, library: library, context: context,
                presentation: presentation
            )
        }
    }

    /// The same dismissal, then a pass that reads it back: off Coming up and every announcement until watched again.
    private func dismissFromComingUp() {
        write(.comingUp) { presentation in
            guard await MobileContinueWatching.dismiss(
                item.identifier, state: state, library: library, context: context,
                presentation: presentation
            ) else { return false }
            await state.checkNewEpisodes(library: library, context: context)
            return context.isCurrent(in: state, library: library)
        }
    }

    /// The title page's Seen: a film's own flag, or every aired episode of a series.
    private func setSeen(_ seen: Bool) {
        write(.seen) { presentation in
            guard item.mediaType == .tv else {
                return await library.setWatched(
                    item, watched: seen, whilePresenting: presentation
                )
            }
            let episodes = MobileEpisodePresentation()
            guard seen else {
                return await episodes.resetSeries(
                    state: state, library: library, item: item, context: context,
                    presentation: presentation
                )
            }
            do {
                let detail = try await state.discoveryClient.detail(item.identifier)
                return await episodes.markSeries(
                    state: state, library: library, detail: detail, context: context,
                    presentation: presentation
                )
            } catch {
                DenLog.shared.error(.library, "mark series seen from its card: its episodes couldn't load: \(error)")
                return false
            }
        }
    }
}

extension MobileAppState {
    /// The exact ready paired authority that may offer Browser administration, independent of online TV targets.
    func titleAdministrationSession(
        for library: LibraryModel, context: MobileContentContext
    ) -> PairedLibrarySession? {
        guard context.isCurrent(in: self, library: library), let session = pairedLibrarySession,
              self.library === library, session.library === library, session.status == .ready else { return nil }
        return session
    }

    /// The paired session this library can send a Play to a TV through, while `context` is still current.
    func playbackSession(for library: LibraryModel, context: MobileContentContext) -> PairedLibrarySession? {
        guard let session = titleAdministrationSession(for: library, context: context),
              !session.playTargets.isEmpty else { return nil }
        return session
    }
}

enum MobileContinueWatching {
    /// Off Continue Watching until it is played again. Nothing is marked watched and the trackers hear nothing.
    @MainActor
    static func dismiss(_ id: MediaIdentifier, state: MobileAppState, library: LibraryModel,
                        context: MobileContentContext,
                        presentation: LibraryModel.PresentationLease) async -> Bool {
        guard context.isCurrent(in: state, library: library),
              library.permitsPresentation(presentation) else { return false }
        if state.isContinuingLocally, state.localLibrary === library, let episodes = state.localEpisodes {
            do { _ = try await episodes.dismissFromContinueWatching(id) } catch {
                DenLog.shared.error(.library, "remove from Continue Watching failed: \(error)")
                return false
            }
            guard context.isCurrent(in: state, library: library),
                  library.permitsPresentation(presentation), state.localEpisodes === episodes else {
                return false
            }
            guard await episodes.continueEntry(for: id, library: []) == nil else { return false }
            await state.publishLocalEpisodeChanges(from: episodes)
            return context.isCurrent(in: state, library: library)
                && library.permitsPresentation(presentation)
        } else if let session = state.pairedLibrarySession, session.library === library,
                  let episodes = session.episodes {
            return await session.dismissFromContinueWatching(
                id, in: episodes, from: library, whilePresenting: presentation
            )
        }
        return false
    }
}

enum MobileTitleShare {
    /// The title's page on Den Web, which opens for anyone the link is sent to. Nil when the build names no Den Web.
    static func url(for item: MediaItem) -> URL? {
        KidTitleApprovalManagementHandoff.url(for: item.identifier)
    }

    /// The system share sheet for the title, from the frontmost window: a menu item or VoiceOver action can't host a
    /// `ShareLink` of its own.
    @MainActor
    static func present(_ item: MediaItem) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
              var top = scene.keyWindow?.rootViewController, let link = url(for: item) else { return }
        while let presented = top.presentedViewController { top = presented }
        let sheet = UIActivityViewController(activityItems: [link], applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = top.view
            popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        top.present(sheet, animated: true)
    }
}
