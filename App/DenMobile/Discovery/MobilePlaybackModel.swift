import DenKit
import DenLibraryClient
import Foundation
import Observation
import UIKit

/// Touch presentation state for household playback dispatch. Capability lookup and key use remain in the shared
/// session; this model owns only transient feedback and fences it to the detail's captured content authority.
@MainActor
@Observable
final class MobilePlaybackModel {
    struct ContentExpectation {
        let item: MediaItem
        let episode: EpisodeCoord?
    }

    struct PlaybackCoordinates {
        let identifier: MediaIdentifier
        let title: String
        let season: Int?
        let episode: Int?
    }

    struct DispatchContext {
        let state: MobileAppState
        let library: LibraryModel
        let authority: MobileContentContext
        let presentation: LibraryModel.PresentationLease
    }

    enum Phase: Equatable {
        case idle
        case sending(targetID: String)
        /// The request is in the TV's queue; nothing more is known.
        case sent(targetName: String)
        /// What the TV itself reported about this request (play-results-v1). Only `playing` is confirmation.
        case preparing(targetName: String)
        case playing(targetName: String)
        case refused(targetName: String, reason: PlayResultReason)
        /// A TV that reports results said nothing final within the play window. Not a failure.
        case unconfirmed(targetName: String)
        case controlling(ControlIntent)
        case controlled(String)
        case failed
    }

    enum ControlIntent: Equatable {
        case play
        case pause
        case skip(seconds: Int)

        var action: PlaybackTransportPush.Action {
            switch self {
            case .play: .play
            case .pause: .pause
            case .skip: .skip
            }
        }

        var offsetSeconds: Double? {
            if case .skip(let seconds) = self { return Double(seconds) }
            return nil
        }

        var confirmation: String {
            switch self {
            case .play: "Play sent"
            case .pause: "Pause sent"
            case .skip(let seconds) where seconds < 0: "Skipped back \(-seconds) seconds"
            case .skip(let seconds): "Skipped ahead \(seconds) seconds"
            }
        }
    }

    private(set) var phase: Phase = .idle
    private var generation: UInt64 = 0

    var isBusy: Bool {
        switch phase {
        case .sending, .controlling: true
        case .idle, .sent, .preparing, .playing, .refused, .unconfirmed, .controlled, .failed: false
        }
    }

    /// The send a "Try again" repeats, as a fresh request.
    private struct Dispatch {
        let item: MediaItem
        let episode: EpisodeCoord?
        let target: LibraryDeviceDirectory.Device
        let session: PairedLibrarySession
        let context: DispatchContext
    }

    private var lastDispatch: Dispatch?
    private var watching: Task<Void, Never>?

    /// Starts an operation: a newer one retires the previous one's result watch and its late publications.
    private func beginOperation() -> UInt64 {
        generation &+= 1
        watching?.cancel()
        watching = nil
        return generation
    }

    /// `followsResults`: the caller shows this send's outcome, so the TV's own report on it is worth reading.
    func send(
        item: MediaItem,
        episode: EpisodeCoord? = nil,
        target: LibraryDeviceDirectory.Device,
        session: PairedLibrarySession,
        context: DispatchContext,
        followsResults: Bool = true
    ) async {
        let expectedGeneration = beginOperation()
        guard context.authority.isCurrent(in: context.state, library: context.library),
              context.library.permitsPresentation(context.presentation, for: item.identifier),
              context.state.pairedLibrarySession === session,
              session.playTargets.contains(where: { $0.id == target.id }),
              Self.hasExactDispatchCoordinates(item: item, episode: episode) else {
            phase = .failed
            return
        }
        phase = .sending(targetID: target.id)
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            phase = .failed
            return
        }
        let requestID = PlayResultWatcher.newRequestID()
        let result = await session.sendPlay(
            PlayPush(tmdbId: item.tmdbID.rawValue, mediaType: item.mediaType, title: title,
                     season: item.mediaType == .tv ? episode?.season : nil,
                     episode: item.mediaType == .tv ? episode?.episode : nil),
            to: target.id, requestID: requestID, from: context.library, whilePresenting: context.presentation
        )
        guard generation == expectedGeneration, !Task.isCancelled,
              context.authority.isCurrent(in: context.state, library: context.library),
              context.library.permitsPresentation(context.presentation, for: item.identifier),
              context.state.pairedLibrarySession === session else { return }
        switch result {
        case .sent:
            let targetName = Self.name(for: target)
            phase = .sent(targetName: targetName)
            announce("Sent to \(targetName)")
            guard followsResults, session.reportsPlayResults(targetID: target.id) else { return }
            let dispatch = Dispatch(item: item, episode: episode, target: target, session: session, context: context)
            lastDispatch = dispatch
            follow(requestID: requestID, dispatch, targetName: targetName, generation: expectedGeneration)
        case .failed, .unavailable:
            phase = .failed
            announce("Couldn’t send to TV")
        }
    }

    /// Repeats the last send as a new request: an expired, failed or unconfirmed one is never sent again as itself.
    func retry() async {
        guard let last = lastDispatch else { return }
        await send(item: last.item, episode: last.episode, target: last.target, session: last.session,
                   context: last.context)
    }

    /// Shows what the TV reports about request `requestID` until it plays, the play window ends, or this model or the
    /// content authority it was sent under moves on.
    private func follow(requestID: String, _ dispatch: Dispatch, targetName: String, generation expected: UInt64) {
        let context = dispatch.context
        let owned: @MainActor () -> Bool = { [weak self] in
            guard let self, self.generation == expected, !Task.isCancelled,
                  context.authority.isCurrent(in: context.state, library: context.library),
                  context.library.permitsPresentation(context.presentation, for: dispatch.item.identifier),
                  context.state.pairedLibrarySession === dispatch.session else { return false }
            return true
        }
        watching = Task { [weak self] in
            let ended = await dispatch.session.watchPlayResults(
                requestID: requestID, targetID: dispatch.target.id, from: context.library
            ) { result in
                guard owned() else { return }
                self?.publish(result, targetName: targetName)
            }
            guard ended, owned() else { return }
            switch self?.phase {
            case .sent, .preparing: self?.phase = .unconfirmed(targetName: targetName)
            default: break
            }
        }
    }

    private func publish(_ result: PlayResult, targetName: String) {
        switch result.state {
        case .preparing: phase = .preparing(targetName: targetName)
        case .playing: phase = .playing(targetName: targetName)
        case .failed: phase = .refused(targetName: targetName, reason: result.reason ?? .failed)
        }
        announce(Self.announcement(phase))
    }

    private static func announcement(_ phase: Phase) -> String {
        switch phase {
        case .preparing(let name): "Preparing source on \(name)"
        case .playing(let name): "Playing on \(name)"
        case .refused(let name, _): "\(name) didn’t start it"
        default: ""
        }
    }

    func control(
        _ intent: ControlIntent,
        playback: PairedLibrarySession.RemotePlayback,
        expected: ContentExpectation,
        session: PairedLibrarySession,
        context: DispatchContext
    ) async {
        let expectedGeneration = beginOperation()
        guard context.authority.isCurrent(in: context.state, library: context.library),
              context.library.permitsPresentation(
                  context.presentation, for: expected.item.identifier
              ),
              context.state.pairedLibrarySession === session,
              session.library === context.library,
              session.remotePlayback == playback,
              playback.isControllable(),
              playback.isLive() || intent == .play,
              Self.matches(playback, item: expected.item, episode: expected.episode) else {
            phase = .failed
            return
        }
        phase = .controlling(intent)
        let result = await session.sendTransport(
            intent.action, offsetSeconds: intent.offsetSeconds,
            for: playback, from: context.library, whilePresenting: context.presentation
        )
        // A sent command is already applied to `remotePlayback`; the Live Activity shows it now too.
        if result == .sent { await MobileRemoteActivityCoordinator.shared.synchronize(state: context.state) }
        guard generation == expectedGeneration, !Task.isCancelled,
              context.authority.isCurrent(in: context.state, library: context.library),
              context.library.permitsPresentation(
                  context.presentation, for: expected.item.identifier
              ),
              context.state.pairedLibrarySession === session,
              let current = session.remotePlayback,
              current.target.id == playback.target.id,
              Self.matches(current, item: expected.item, episode: expected.episode) else { return }
        switch result {
        case .sent:
            phase = .controlled(intent.confirmation)
            announce(intent.confirmation)
        case .failed, .unavailable:
            phase = .failed
            announce("Couldn’t control the TV")
        }
    }

    /// Move the exact playback receipt to another target. Reusing the receipt matters for episodes: rebuilding a
    /// series-level Play from the detail item would erase season/episode and make every later control fail closed.
    func switchTarget(
        playback current: PairedLibrarySession.RemotePlayback,
        expected: ContentExpectation,
        to target: LibraryDeviceDirectory.Device,
        session: PairedLibrarySession,
        context: DispatchContext
    ) async {
        let expectedGeneration = beginOperation()
        guard context.authority.isCurrent(in: context.state, library: context.library),
              context.library.permitsPresentation(
                  context.presentation, for: expected.item.identifier
              ),
              context.state.pairedLibrarySession === session,
              session.library === context.library,
              session.remotePlayback == current,
              current.isLive(),
              Self.matches(current, item: expected.item, episode: expected.episode),
              target.id != current.target.id,
              session.playTargets.contains(where: { $0.id == target.id }) else {
            phase = .failed
            return
        }
        phase = .sending(targetID: target.id)
        let result = await session.sendPlay(
            PlayPush(
                tmdbId: current.identifier.id.rawValue, mediaType: current.identifier.mediaType,
                title: current.title, season: current.season, episode: current.episode
            ),
            to: target.id, from: context.library, whilePresenting: context.presentation
        )
        guard generation == expectedGeneration, !Task.isCancelled,
              context.authority.isCurrent(in: context.state, library: context.library),
              context.library.permitsPresentation(
                  context.presentation, for: expected.item.identifier
              ),
              context.state.pairedLibrarySession === session else { return }
        switch result {
        case .sent:
            let targetName = Self.name(for: target)
            phase = .sent(targetName: targetName)
            announce("Sent to \(targetName)")
        case .failed, .unavailable:
            phase = .failed
            announce("Couldn’t switch TVs")
        }
    }

    func invalidate() {
        _ = beginOperation()
        lastDispatch = nil
        phase = .idle
    }

    static func name(for target: LibraryDeviceDirectory.Device) -> String {
        let name = Pairing.cleanLabel(target.name ?? "")
        if !name.isEmpty { return name }
        return target.kind == "tv" ? "TV" : "another device"
    }

    static func matches(_ playback: PairedLibrarySession.RemotePlayback, item: MediaItem,
                        episode: EpisodeCoord?) -> Bool {
        matches(
            PlaybackCoordinates(
                identifier: playback.identifier, title: playback.title,
                season: playback.season, episode: playback.episode
            ),
            item: item, episode: episode
        )
    }

    static func matches(_ playback: PlaybackCoordinates, item: MediaItem, episode: EpisodeCoord?) -> Bool {
        guard playback.identifier == item.identifier,
              playback.title == item.title.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        if item.mediaType == .tv {
            guard let episode else { return false }
            return playback.season == episode.season && playback.episode == episode.episode
        }
        return episode == nil && playback.season == nil && playback.episode == nil
    }

    static func hasExactDispatchCoordinates(item: MediaItem, episode: EpisodeCoord?) -> Bool {
        switch item.mediaType {
        case .tv: episode != nil
        case .movie: episode == nil
        case .person: false
        }
    }

    private func announce(_ message: String) {
        guard UIAccessibility.isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}
