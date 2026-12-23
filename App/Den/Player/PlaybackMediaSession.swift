import AppIntents
import DenKit
import Foundation
import NowPlaying
import Observation

private final class PlaybackMediaSessionLocalizationToken: NSObject {}

/// The entity attached to Now Playing content. This gives Siri and Apple Intelligence a stable Den identity
/// for the item currently playing; it does not claim the partner-only Apple TV catalog entitlement.
struct DenPlayingEntity: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Den Title")
    static let defaultQuery = Query()

    let id: String
    let title: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }

    struct Query: EntityQuery {
        func entities(for identifiers: [String]) async throws -> [DenPlayingEntity] {
            identifiers.map { DenPlayingEntity(id: $0, title: "Den") }
        }
    }
}

/// Declarative tvOS 27 Now Playing publisher. PlayerModel remains the sole transport authority; this object
/// mirrors it to the system and routes every system command back through its idempotent methods.
///
/// One session for the app's lifetime, handed from play to play (`begin` / `end`); between plays it publishes no
/// content. A released `MediaSession` unregisters from MediaRemote in its main-actor deinit, and that release ran
/// in the middle of every player close, followed by a ~750 ms main-thread block on the Apple TV.
@MainActor
@Observable
final class PlaybackMediaSession: MediaSessionRepresentable {
    enum PrimaryActivationState: Equatable {
        case idle
        case activating
        case ready
        case failed
    }

    struct Item: Equatable {
        let id: String
        let showTitle: String
        let episodeTitle: String?
        let artworkURL: URL?
    }

    static let shared = PlaybackMediaSession()

    let id = "den-playback"
    /// What is playing; nil between plays, when the session publishes nothing.
    var item: Item?
    var state: PlaybackState = .idle
    var elapsed: TimeInterval = 0
    /// When `elapsed` was read off the player — the snapshot's timestamp, which the system extrapolates from.
    var elapsedAt = Date.now
    var duration: TimeInterval = 0
    /// The current play's system-control availability. A failure remains durable after its notice is dismissed,
    /// while a replacement play gets a fresh generation and cannot inherit or publish the old outcome.
    private(set) var primaryActivationState: PrimaryActivationState = .idle
    private(set) var primaryActivationFailureDismissed = false
    /// How far the player may run from the system's extrapolation before the position is published again.
    static let driftTolerance: TimeInterval = 1

    @ObservationIgnored private weak var model: PlayerModel?
    /// Observed, unlike `model`: the Next command's enabled state is read from it.
    private var nextEpisode: (() -> Void)?
    @ObservationIgnored private var session: MediaSession<PlaybackMediaSession>?
    @ObservationIgnored private var activationGeneration: UInt64 = 0
    @ObservationIgnored private var activationTask: Task<Void, Never>?
    @ObservationIgnored private let audioSettled: @MainActor () async -> Void
    @ObservationIgnored private let activationOverride: (@MainActor () async throws -> Void)?
    private var primaryActivationPresentationActive = true

    private init(
        audioSettled: @escaping @MainActor () async -> Void = { await PlaybackAudioSession.settled() },
        activation: (@MainActor () async throws -> Void)? = nil
    ) {
        self.audioSettled = audioSettled
        activationOverride = activation
    }

    /// A session already handed `model`, for tests that only exercise `update(from:)`.
    convenience init(item: Item, model: PlayerModel, nextEpisode: (() -> Void)?) {
        self.init()
        self.item = item
        self.model = model
        self.nextEpisode = nextEpisode
    }

    /// Production-owner seam: tests control the two real asynchronous boundaries while exercising the same
    /// generation, cancellation, state and retry path as the app. The system session itself is never substituted
    /// in production and remains retained for the app lifetime.
    convenience init(
        item: Item,
        model: PlayerModel,
        nextEpisode: (() -> Void)?,
        audioSettled: @escaping @MainActor () async -> Void,
        activation: @escaping @MainActor () async throws -> Void
    ) {
        self.init(audioSettled: audioSettled, activation: activation)
        self.item = item
        self.model = model
        self.nextEpisode = nextEpisode
    }

    /// Publish `model` as what is playing, and ask to be the app's primary session once the audio session is up.
    func begin(item: Item, model: PlayerModel, nextEpisode: (() -> Void)?, presentationActive: Bool) {
        activationGeneration &+= 1
        activationTask?.cancel()
        activationTask = nil
        self.item = item
        self.model = model
        self.nextEpisode = nextEpisode
        state = .idle
        elapsed = 0
        elapsedAt = .now
        duration = 0
        primaryActivationFailureDismissed = false
        // This singleton survives both the player and its scene observer. Seed each generation from the new
        // player's current phase so an inactive retired player cannot leave a later active play's notice hidden.
        primaryActivationPresentationActive = presentationActive
        primaryActivationState = .activating
        startActivation(for: model, generation: activationGeneration)
    }

    /// Stop publishing `model`. A later play has already taken the session over when the model differs.
    func end(for model: PlayerModel?) {
        guard self.model === model else { return }
        activationGeneration &+= 1
        activationTask?.cancel()
        activationTask = nil
        self.model = nil
        nextEpisode = nil
        item = nil
        state = .idle
        primaryActivationState = .idle
        primaryActivationFailureDismissed = false
    }

    var content: (any MediaContentRepresentable)? {
        guard let item else { return nil }
        let mediaDuration: MediaDuration? = duration > 0 ? .finite(duration) : nil
        let artwork = item.artworkURL.map(Self.artwork(for:))
        let entity = EntityIdentifier(for: DenPlayingEntity(id: item.id, title: item.showTitle))
        if let episodeTitle = item.episodeTitle {
            var content = TVShowContent(id: item.id, episodeTitle: episodeTitle,
                                        showName: item.showTitle, duration: mediaDuration, artwork: artwork)
            content.appEntityIdentifiers = [entity]
            return content
        }
        var content = MovieContent(id: item.id, title: item.showTitle,
                                   duration: mediaDuration, artwork: artwork)
        content.appEntityIdentifiers = [entity]
        return content
    }

    var playbackSnapshot: MediaPlaybackSnapshot? {
        let snapshotState: MediaPlaybackSnapshot.PlaybackState = switch state {
        case .playing: .playing()
        case .paused: .paused
        case .loading, .buffering: .buffering
        case .idle, .ended, .failed: .stopped
        }
        return MediaPlaybackSnapshot(state: snapshotState, elapsedTime: elapsed, timestamp: elapsedAt)
    }

    var commands: [MediaCommand] {
        [
            .play { @MainActor [weak self] in self?.model?.play() },
            .pause { @MainActor [weak self] in self?.model?.pause() },
            .togglePlayPause { @MainActor [weak self] in self?.model?.togglePlayPause() },
            .seekToPosition { @MainActor [weak self] position in self?.model?.seek(toSeconds: position) },
            .skipForward(preferredIntervals: [10]) { @MainActor [weak self] interval in
                self?.model?.skip(by: interval)
            },
            .skipBackward(preferredIntervals: [10]) { @MainActor [weak self] interval in
                self?.model?.skip(by: -interval)
            },
            .next { @MainActor [weak self] in self?.nextEpisode?() }.enabled(nextEpisode != nil)
        ]
    }

    var presentsPrimaryActivationFailure: Bool {
        primaryActivationState == .failed && !primaryActivationFailureDismissed
            && primaryActivationPresentationActive
    }

    func retryPrimaryActivation() {
        guard primaryActivationState == .failed, activationTask == nil, let model else { return }
        primaryActivationFailureDismissed = false
        primaryActivationState = .activating
        startActivation(for: model, generation: activationGeneration)
    }

    func dismissPrimaryActivationFailure() {
        guard primaryActivationState == .failed else { return }
        primaryActivationFailureDismissed = true
    }

    /// SwiftUI also writes `false` when an alert is removed because its scene became inactive. That is not a viewer
    /// dismissal; only an active presentation's close retires the notice for this play.
    func setPrimaryActivationFailurePresented(_ presented: Bool) {
        if !presented && primaryActivationPresentationActive { dismissPrimaryActivationFailure() }
    }

    /// The failed outcome belongs to the play, not the scene transition. Hide its presentation while the app is
    /// inactive, then offer the same bounded recovery again on return unless the viewer dismissed it explicitly.
    func setPrimaryActivationPresentationActive(_ active: Bool) {
        primaryActivationPresentationActive = active
    }

    static func primaryActivationTitle(locale: Locale) -> String {
        localized("Now Playing unavailable", locale: locale)
    }

    static func primaryActivationMessage(locale: Locale) -> String {
        localized(
            "Playback will continue, but Now Playing, Siri, and system controls may be unavailable.",
            locale: locale
        )
    }

    static func localizedAction(_ key: String, locale: Locale) -> String {
        localized(key, locale: locale)
    }

    private func startActivation(for model: PlayerModel, generation: UInt64) {
        guard activationTask == nil else { return }
        activationTask = Task { @MainActor [weak self, weak model] in
            guard let self, let model else { return }
            await audioSettled()
            guard ownsActivation(model: model, generation: generation), !Task.isCancelled else { return }
            do {
                try await requestPrimaryActivation()
                guard ownsActivation(model: model, generation: generation), !Task.isCancelled else { return }
                primaryActivationState = .ready
            } catch {
                guard ownsActivation(model: model, generation: generation), !Task.isCancelled else { return }
                primaryActivationState = .failed
                DenLog.shared.warning(.player, "Now Playing session activation failed")
            }
            guard ownsActivation(model: model, generation: generation) else { return }
            activationTask = nil
        }
    }

    private func ownsActivation(model: PlayerModel, generation: UInt64) -> Bool {
        activationGeneration == generation && self.model === model && item != nil
    }

    private func requestPrimaryActivation() async throws {
        if let activationOverride {
            try await activationOverride()
            return
        }
        let session = self.session ?? MediaSession(self)
        self.session = session
        guard !session.isApplicationPrimary else { return }
        try await session.requestToBecomeApplicationPrimary()
    }

    /// Mirror the player. A snapshot carries its timestamp and the system advances a playing position from
    /// it, so a position still on that line is not news: publishing it on every progress tick made the
    /// system rebuild the Now Playing content four times a second. A state change, a seek or a stall (the
    /// playhead leaving the line by more than `driftTolerance`) still publishes at once.
    func update(from model: PlayerModel, now: Date = .now) {
        let time = model.progress.time
        let extrapolated = state == .playing ? elapsed + now.timeIntervalSince(elapsedAt) : elapsed
        if model.state != state || abs(time - extrapolated) > Self.driftTolerance {
            elapsed = time
            elapsedAt = now
        }
        // Observation reports a write even when the value is the same, so unchanged values aren't written.
        if model.state != state { state = model.state }
        if model.progress.duration != duration { duration = model.progress.duration }
    }

    private static func artwork(for url: URL) -> Artwork {
        Artwork(id: url.absoluteString) { _ in
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let response = response as? HTTPURLResponse,
                  200 ..< 300 ~= response.statusCode else {
                throw URLError(.badServerResponse)
            }
            return try ArtworkRepresentation(data: data)
        }
    }

    private static func localized(_ key: String, locale: Locale) -> String {
        let bundle = Bundle(for: PlaybackMediaSessionLocalizationToken.self)
        let language = locale.language.languageCode?.identifier ?? locale.identifier
        guard let path = bundle.path(forResource: language, ofType: "lproj"),
              let languageBundle = Bundle(path: path) else { return key }
        return languageBundle.localizedString(forKey: key, value: key, table: nil)
    }
}
