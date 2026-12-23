import AVFoundation
import Combine
import Foundation
import GroupActivities
import Observation

/// The one SharePlay activity, used by Apple TV and iPhone so either can join the other's session. The wire
/// shape (type name, field names, `den://media` fallback) is what shipped on tvOS; do not rename a field.
public struct DenWatchActivity: GroupActivity, Equatable, Sendable {
    public let tmdbID: Int
    public let mediaType: String
    public let title: String
    public let episodeTitle: String?
    public let season: Int?
    public let episode: Int?

    public init(
        tmdbID: Int, mediaType: String, title: String,
        episodeTitle: String? = nil, season: Int? = nil, episode: Int? = nil
    ) {
        self.tmdbID = tmdbID
        self.mediaType = mediaType
        self.title = title
        self.episodeTitle = episodeTitle
        self.season = season
        self.episode = episode
    }

    public init(identifier: MediaIdentifier, title: String, episode: EpisodeCoord? = nil) {
        self.init(
            tmdbID: identifier.id.rawValue, mediaType: identifier.mediaType.rawValue, title: title,
            season: episode?.season, episode: episode?.episode
        )
    }

    public var metadata: GroupActivityMetadata {
        get async {
            var metadata = GroupActivityMetadata()
            metadata.type = .watchTogether
            metadata.title = episodeTitle.map { "\(title) · \($0)" } ?? title
            metadata.fallbackURL = identifier.flatMap { DenContentLink.mediaURL($0, title: title) }
            metadata.supportsContinuationOnTV = true
            return metadata
        }
    }

    public var identifier: MediaIdentifier? {
        guard let type = MediaType(rawValue: mediaType), type != .person else { return nil }
        return MediaIdentifier(tmdbID, type)
    }

    /// The exact episode a series activity names, or nil for a film or an incomplete coordinate.
    public var episodeCoordinate: EpisodeCoord? {
        guard identifier?.mediaType == .tv, let season, let episode else { return nil }
        return EpisodeCoord(season: season, episode: episode)
    }
}

/// What the centre needs from a `GroupSession`, so the coordination rules run without a live FaceTime call.
@MainActor
protocol SharePlaySession: AnyObject {
    var activity: DenWatchActivity { get }
    var activityUpdates: AnyPublisher<DenWatchActivity, Never> { get }
    /// Fires once when the session ends (leave, end for everyone, or system teardown).
    var invalidations: AnyPublisher<Void, Never> { get }
    func join()
    func leave()
    func coordinate(_ player: AVPlayer)
    func setActivity(_ activity: DenWatchActivity)
}

@MainActor
private final class SystemSharePlaySession: SharePlaySession {
    private let session: GroupSession<DenWatchActivity>

    init(_ session: GroupSession<DenWatchActivity>) { self.session = session }

    var activity: DenWatchActivity { session.activity }
    var activityUpdates: AnyPublisher<DenWatchActivity, Never> {
        session.$activity.receive(on: DispatchQueue.main).eraseToAnyPublisher()
    }
    var invalidations: AnyPublisher<Void, Never> {
        session.$state.receive(on: DispatchQueue.main)
            .compactMap { state -> Void? in
                if case .invalidated = state { () } else { nil }
            }
            .eraseToAnyPublisher()
    }
    func join() { session.join() }
    func leave() { session.leave() }
    func coordinate(_ player: AVPlayer) { player.playbackCoordinator.coordinateWithSession(session) }
    func setActivity(_ activity: DenWatchActivity) { session.activity = activity }
}

/// Which session currently owns the centre. A late event from a replaced session must not clear its replacement.
struct SharePlaySessionAuthority {
    struct Claim: Equatable { let id: UUID; let generation: UInt64 }
    private(set) var current: Claim?
    private var generation: UInt64 = 0

    mutating func replace(id: UUID = UUID()) -> Claim {
        generation &+= 1
        let claim = Claim(id: id, generation: generation)
        current = claim
        return claim
    }

    func owns(_ claim: Claim) -> Bool { current == claim }

    mutating func retire(_ claim: Claim) {
        if current == claim { current = nil }
    }
}

/// App-lifetime SharePlay owner for both apps. The activity carries only stable catalog coordinates; each
/// participant applies its own profile policy and resolves its own source instead of sharing expiring URLs.
///
/// Each app hands in a publisher of its engine's current `AVPlayer` through `follow`. The centre coordinates
/// every player it publishes, including the ones AetherEngine swaps in as it changes decode path, so the
/// group stays in step across a swap and for a session that is adopted after playback began.
@MainActor
@Observable
public final class DenSharePlayCenter {
    public static let shared = DenSharePlayCenter()

    public typealias Activation = @MainActor (DenWatchActivity) async -> SharePlayActivationOutcome
    /// Called with every activity a joined session carries. `isCurrent` turns false once that session, its
    /// replacement or the activity itself has moved on, so a slow handler can stop before it takes over playback.
    public typealias ActivityHandler = @MainActor (
        DenWatchActivity, @escaping @MainActor () -> Bool
    ) async -> Void

    /// The activity of the joined session; nil when no session is joined.
    public private(set) var activity: DenWatchActivity?
    @ObservationIgnored private(set) var session: (any SharePlaySession)?
    @ObservationIgnored private var sessionAuthority = SharePlaySessionAuthority()
    @ObservationIgnored private var sessionTask: Task<Void, Never>?
    @ObservationIgnored private var activityTask: Task<Void, Never>?
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private var followToken: UUID?
    @ObservationIgnored private var activityHandler: ActivityHandler?
    @ObservationIgnored private let activationOverride: Activation?

    public init(activation: Activation? = nil) {
        activationOverride = activation
    }

    public static let isEnabled = SharePlayAvailability.isEnabled()

    public func start(activityHandler: ActivityHandler? = nil) {
        if let activityHandler { self.activityHandler = activityHandler }
        guard Self.isEnabled, sessionTask == nil else { return }
        sessionTask = Task { [weak self] in
            for await session in DenWatchActivity.sessions() {
                guard let self, !Task.isCancelled else { return }
                adopt(SystemSharePlaySession(session))
            }
        }
    }

    public func activate(_ activity: DenWatchActivity) async -> SharePlayActivationOutcome {
        if let activationOverride { return await activationOverride(activity) }
        guard Self.isEnabled else { return .unavailable }
        switch await activity.prepareForActivation() {
        case .activationPreferred:
            do {
                guard try await activity.activate() else {
                    DenLog.shared.warning(.player, "SharePlay activation returned without starting")
                    return .failed
                }
                return .started
            } catch {
                DenLog.shared.warning(.player, "SharePlay activation failed: \(DenLog.errorClass(error))")
                return .failed
            }
        case .activationDisabled:
            DenLog.shared.info(.player, "SharePlay is unavailable for the current FaceTime session")
            return .unavailable
        case .cancelled:
            return .cancelled
        @unknown default:
            DenLog.shared.warning(.player, "SharePlay activation returned an unknown preparation result")
            return .failed
        }
    }

    /// Coordinates `players` (and every later value, nil while the engine renders through its own software
    /// pipeline) with the group session. Following replaces any earlier follower; cancelling the returned token
    /// stops following, and cancelling a superseded one leaves its replacement untouched.
    public func follow(_ players: AnyPublisher<AVPlayer?, Never>) -> AnyCancellable {
        start()
        let token = UUID()
        followToken = token
        player = nil
        let subscription = players.sink { [weak self] player in
            guard let self, followToken == token else { return }
            self.player = player
            if let player { session?.coordinate(player) }
        }
        return AnyCancellable { [weak self] in
            subscription.cancel()
            Task { @MainActor [weak self] in
                guard let self, followToken == token else { return }
                followToken = nil
                player = nil
            }
        }
    }

    public func updateIfSharing(_ activity: DenWatchActivity) {
        guard let session, self.activity != activity else { return }
        self.activity = activity
        session.setActivity(activity)
    }

    func adopt(_ replacement: any SharePlaySession) {
        let claim = sessionAuthority.replace()
        activityTask?.cancel()
        subscriptions.removeAll()
        if let session, session !== replacement { session.leave() }
        session = replacement
        activity = replacement.activity
        replacement.join()
        if let player { replacement.coordinate(player) }
        consume(replacement.activity, session: replacement, claim: claim)

        replacement.activityUpdates
            .sink { [weak self, weak replacement] activity in
                guard let self, let replacement, session === replacement else { return }
                self.activity = activity
                consume(activity, session: replacement, claim: claim)
            }
            .store(in: &subscriptions)
        replacement.invalidations
            .sink { [weak self, weak replacement] in
                guard let self, let replacement, session === replacement,
                      sessionAuthority.owns(claim) else { return }
                activityTask?.cancel()
                activityTask = nil
                session = nil
                activity = nil
                sessionAuthority.retire(claim)
                subscriptions.removeAll()
            }
            .store(in: &subscriptions)
    }

    private func consume(
        _ activity: DenWatchActivity, session expectedSession: any SharePlaySession,
        claim: SharePlaySessionAuthority.Claim
    ) {
        guard let activityHandler else { return }
        activityTask?.cancel()
        activityTask = Task { [weak self, weak expectedSession] in
            guard let self, let expectedSession else { return }
            await activityHandler(activity) { [weak self, weak expectedSession] in
                guard let self, let expectedSession else { return false }
                return !Task.isCancelled && session === expectedSession
                    && sessionAuthority.owns(claim) && expectedSession.activity == activity
            }
        }
    }
}
