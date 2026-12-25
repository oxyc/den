import CryptoKit
import DenKit
import Foundation
import Observation

extension PairedLibrarySession {
    /// Send a now-or-never household playback request through a named TV's validated capability. Requiring the
    /// exact published library instance makes a retained detail destination fail closed after profile/library
    /// replacement; target and active-profile authority are rechecked immediately before capability use.
    public func sendPlay(
        _ push: PlayPush, to targetID: String, requestID: String? = nil, from expectedLibrary: LibraryModel,
        whilePresenting lease: LibraryModel.PresentationLease? = nil
    ) async
        -> PlayDispatchResult {
        guard active, !libraryKeyRotationInProgress, status == .ready,
              library === expectedLibrary, playDispatchCancel == nil,
              lease.map({ expectedLibrary.permitsPresentation($0, for: push.identifier) }) ?? true,
              playTargets.contains(where: { $0.id == targetID }) else { return .unavailable }
        let expectedGeneration = generation
        let expectedProfile = activeProfileAuthority
        let expectedMetadata = metadataAuthorityRevision
        playDispatchGeneration &+= 1
        let dispatchGeneration = playDispatchGeneration
        let settings = householdSettings
        let client = inboxClient
        let task = Task {
            guard !Task.isCancelled else { return false }
            return await settings.sendPlay(push, to: targetID, requestID: requestID, using: client)
        }
        playDispatchCancel = { task.cancel() }
        playDispatchTargetID = targetID
        let sent = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if playDispatchGeneration == dispatchGeneration {
            playDispatchCancel = nil
            playDispatchTargetID = nil
        }
        guard current(expectedGeneration), playDispatchGeneration == dispatchGeneration,
              !task.isCancelled, status == .ready,
              library === expectedLibrary, activeProfileAuthority == expectedProfile,
              metadataAuthorityRevision == expectedMetadata,
              lease.map({ expectedLibrary.permitsPresentation($0, for: push.identifier) }) ?? true,
              playTargets.contains(where: { $0.id == targetID }) else { return .unavailable }
        guard sent else { return .failed }
        remotePlayback = nil
        return .sent
    }

    /// Whether the TV reports what became of a request it takes (`<d>.control` 2 or more, play-results-v1 §6). For a
    /// TV that does not, a sender shows only its own states and never calls the play confirmed.
    public func reportsPlayResults(targetID: String) -> Bool {
        playTargets.first(where: { $0.id == targetID })?.controlVersion.map { $0 >= 2 } == true
    }

    /// Follow request `requestID`'s results from `targetID` until it plays, its window ends, or the library, profile or
    /// target it was sent under changes. Returns true when the wait ended without the TV's `playing`; a request this
    /// session no longer owns is never reported. The key is used here and never leaves the session.
    public func watchPlayResults(requestID: String, targetID: String, from expectedLibrary: LibraryModel,
                                 seen: @MainActor (PlayResult) -> Void) async -> Bool {
        guard reportsPlayResults(targetID: targetID), library === expectedLibrary else { return false }
        let expectedGeneration = generation
        let expectedProfile = activeProfileAuthority
        let member = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        let client = PlayResultClient(http: administrationHTTP, baseURL: administrationEdgeURL, member: { member })
        let owned: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.current(expectedGeneration) && self.status == .ready && self.library === expectedLibrary
                && self.activeProfileAuthority == expectedProfile
                && self.reportsPlayResults(targetID: targetID)
        }
        return await PlayResultWatcher.watch(
            requestID: requestID, isCurrent: owned,
            read: { address, after, wait in await client.read(address: address, after: after, wait: wait) },
            seen: { result in if owned() { seen(result) } }
        ) && owned()
    }

    /// Resolve the same den-edge-backed ratings and warning records as Web/Apple TV without lending the library
    /// membership proof to SwiftUI. The result is discarded if profile authority changes during either request.
    public func detailEnrichment(for imdb: IMDbID, from expectedLibrary: LibraryModel) async
        -> (ratings: Ratings?, warnings: ContentWarnings?) {
        guard active, status == .ready, library === expectedLibrary else { return (nil, nil) }
        let expectedGeneration = generation
        let expectedProfile = activeProfileAuthority
        let member = LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        let ratingsClient = RatingsClient(
            httpClient: administrationHTTP, baseURL: administrationEdgeURL, member: { member }
        )
        let warningsClient = DoesTheDogDieClient(
            httpClient: administrationHTTP, baseURL: administrationEdgeURL, member: { member }
        )
        async let ratings = try? ratingsClient.ratings(for: imdb)
        async let warnings = try? warningsClient.warnings(imdb: imdb)
        let answer = await (ratings, warnings)
        guard current(expectedGeneration), status == .ready, library === expectedLibrary,
              activeProfileAuthority == expectedProfile, !Task.isCancelled else { return (nil, nil) }
        return answer
    }

    // Dispatch ownership, post-await authority, and routed-target checks stay visible in one auditable transaction.
    // swiftlint:disable function_body_length
    /// Send a control only for the exact receipt currently published by this session. The caller supplies no media
    /// coordinates, preventing stale UI from retargeting a command; bounded skip validation is repeated by DenKit.
    public func sendTransport(_ action: PlaybackTransportPush.Action, offsetSeconds: Double? = nil,
                              for expectedPlayback: RemotePlayback, from expectedLibrary: LibraryModel,
                              whilePresenting lease: LibraryModel.PresentationLease? = nil) async
        -> PlayDispatchResult {
        guard active, !libraryKeyRotationInProgress, status == .ready,
              library === expectedLibrary, playDispatchCancel == nil,
              lease.map({
                  expectedLibrary.permitsPresentation($0, for: expectedPlayback.identifier)
              }) ?? true,
              remotePlayback == expectedPlayback,
              expectedPlayback.isControllable(),
              expectedPlayback.isLive() || action == .play,
              playTargets.contains(where: {
                  $0.id == expectedPlayback.target.id && Self.supportsTransport($0)
              }),
              Self.validTransport(action, offsetSeconds: offsetSeconds) else { return .unavailable }
        let expectedGeneration = generation
        let expectedProfile = activeProfileAuthority
        let expectedMetadata = metadataAuthorityRevision
        playDispatchGeneration &+= 1
        let dispatchGeneration = playDispatchGeneration
        let settings = householdSettings
        let client = inboxClient
        let push = PlaybackTransportPush(
            action: action, tmdbId: expectedPlayback.identifier.id.rawValue,
            mediaType: expectedPlayback.identifier.mediaType,
            season: expectedPlayback.season, episode: expectedPlayback.episode,
            offsetSeconds: offsetSeconds
        )
        let targetID = expectedPlayback.target.id
        let wakeable = wakeableLane
        let task = Task {
            guard !Task.isCancelled else { return LibraryDeviceSettings.RoutedTransportDispatch.unavailable }
            return await settings.sendTransport(push, intendedTargetID: targetID, using: client, wakeable: wakeable)
        }
        playDispatchCancel = { task.cancel() }
        playDispatchTargetID = targetID
        let routed = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if playDispatchGeneration == dispatchGeneration {
            playDispatchCancel = nil
            playDispatchTargetID = nil
        }
        guard let outcome = Self.transportOutcome(routed) else { return .unavailable }
        guard current(expectedGeneration), playDispatchGeneration == dispatchGeneration,
              !task.isCancelled, status == .ready, library === expectedLibrary,
              activeProfileAuthority == expectedProfile, remotePlayback == expectedPlayback,
              metadataAuthorityRevision == expectedMetadata,
              lease.map({
                  expectedLibrary.permitsPresentation($0, for: expectedPlayback.identifier)
              }) ?? true,
              let routedTarget = playTargets.first(where: {
                  $0.id == outcome.targetID && Self.supportsTransport($0)
              })
        else { return .unavailable }
        let now = Date()
        let confirmation: RemotePlayback.Confirmation
        switch outcome.delivery {
        case .failed: return .failed
        case .unreachable:
            // Nothing was queued: no TV is listening and none can be woken. Show the TV's last report, not playing.
            let reported = reportedRemotePlayback.flatMap { $0.identifier == expectedPlayback.identifier
                && $0.season == expectedPlayback.season && $0.episode == expectedPlayback.episode ? $0 : nil }
                ?? expectedPlayback
            remotePlayback = RemotePlayback(
                unanswered: reported, over: expectedPlayback.appliedOver ?? expectedPlayback.lastObservedAt
            )
            DenLog.shared.notice(.pairing, "transport \(action.rawValue): no TV is listening and none can be woken")
            return .failed
        case .sent: confirmation = .awaiting(deadline: now.addingTimeInterval(confirmationWindows.awake))
        case .waking: confirmation = .waking(deadline: now.addingTimeInterval(confirmationWindows.waking))
        }
        let applied = RemotePlayback(
            target: routedTarget, updating: expectedPlayback,
            action: action, offsetSeconds: offsetSeconds, confirmation: confirmation, now: now
        )
        remotePlayback = applied
        if case .waking = confirmation {
            DenLog.shared.info(.pairing, "transport \(action.rawValue): TV not listening — queued it and asked "
                               + "the wake controller to wake target \(routedTarget.id)")
        }
        confirmTransport(applied, push: push, wakingReceipt: outcome.wakingReceipt, expected: expectedGeneration)
        return .sent
    }
    // swiftlint:enable function_body_length

    /// Waits for the TV to confirm the command this session just applied, for a caller with a bounded run: a Live
    /// Activity intent, after which iOS may suspend the app with whatever the card last showed. Returns at `limit` (or
    /// when the caller is cancelled) and leaves the watch running. Awaiting an unstructured task's value ignores
    /// cancellation, so a task group holding that await would wait out the whole confirmation window.
    public func transportConfirmed(within limit: Duration) async {
        guard let watching = transportConfirmation else { return }
        let (finished, signal) = AsyncStream<Void>.makeStream()
        let confirmed = Task { await watching.value; signal.finish() }
        let timer = Task { try? await Task.sleep(for: limit); signal.finish() }
        for await _ in finished {}
        confirmed.cancel()
        timer.cancel()
    }

    /// Follows the TV's writes until one lands after the command (`reconciled` then publishes it) or the deadline
    /// passes, after which the TV's last report is shown, unanswered. A command queued for a sleeping TV is sent once
    /// more when that TV is listening again without having answered: the drain on its return can run before its
    /// player is back, and den-edge wakes a TV only once it has been quiet for 40 s.
    private func confirmTransport(_ applied: RemotePlayback, push: PlaybackTransportPush,
                                  wakingReceipt: LibraryDeviceSettings.WakingTransportReceipt?, expected: UInt64) {
        transportConfirmation?.cancel()
        guard let deadline = applied.confirmationDeadline else { return }
        let waking = if case .waking = applied.confirmation { true } else { false }
        let window = Int(deadline.timeIntervalSince(applied.lastObservedAt).rounded())
        transportConfirmation = Task { [weak self] in
            var retried = !waking
            while let self, self.current(expected), self.pendingConfirmation(of: applied), Date() < deadline {
                guard await self.waitForTransportBeat(waking: waking, deadline: deadline, expected: expected) else {
                    return
                }
                await self.synchronize()
                if !retried, self.pendingConfirmation(of: applied), let wakingReceipt {
                    guard await self.retryWakingTransport(
                        push, applied: applied, receipt: wakingReceipt, expected: expected
                    ) else { continue }
                    retried = true
                }
            }
            guard let self, !Task.isCancelled, self.current(expected), self.pendingConfirmation(of: applied) else {
                return
            }
            await self.synchronize()
            guard !Task.isCancelled, self.current(expected), self.pendingConfirmation(of: applied),
                  let held = self.remotePlayback else { return }
            self.remotePlayback = self.reportedRemotePlayback.map { RemotePlayback.reconciled($0, holding: held) }
            DenLog.shared.notice(.pairing, "transport \(push.action.rawValue): the TV didn't answer within \(window) s"
                                 + (waking ? " of the wake request" : ""))
        }
    }

    private func waitForTransportBeat(waking: Bool, deadline: Date, expected: UInt64) async -> Bool {
        let remaining = deadline.timeIntervalSinceNow
        // A waking TV is also probed for listening, so its held reads stay short.
        let hold = waking ? min(remaining, wakingHoldInterval) : remaining
        if waking && wakingHoldInterval < 1 {
            try? await Task.sleep(for: .seconds(max(0, hold)))
            return !Task.isCancelled && current(expected)
        }
        let started = Date()
        let outcome = await waitForActivityWrite(seconds: max(1, Int(hold.rounded(.up))))
        guard !Task.isCancelled, current(expected) else { return false }
        if outcome == .failed || outcome != .changed && Date().timeIntervalSince(started) < 0.5 {
            // No held read to wait on, or a failed one however long it took: pull at a modest pace instead.
            try? await Task.sleep(for: .seconds(min(1, max(0, deadline.timeIntervalSinceNow))))
            return !Task.isCancelled
        }
        return true
    }

    private func retryWakingTransport(
        _ push: PlaybackTransportPush, applied: RemotePlayback,
        receipt: LibraryDeviceSettings.WakingTransportReceipt, expected: UInt64
    ) async -> Bool {
        let listening = await householdSettings.listeningState(for: receipt, using: inboxClient)
        guard !Task.isCancelled, current(expected), pendingConfirmation(of: applied) else { return false }
        switch listening {
        case .notListening: return false
        case .authorityLost:
            remotePlayback = nil
            return false
        case .listening: break
        }
        guard !Task.isCancelled, current(expected) else { return false }
        let resent = await householdSettings.retryTransport(push, for: receipt, using: inboxClient)
        guard !Task.isCancelled, current(expected), pendingConfirmation(of: applied) else { return false }
        guard resent != .unavailable else {
            remotePlayback = nil
            return false
        }
        DenLog.shared.info(.pairing, "transport \(push.action.rawValue): TV is listening again — "
                           + "sent once more (\(resent))")
        return true
    }

    /// Whether `remotePlayback` is still exactly the command state `applied` published, so a newer command, a TV write
    /// or a target change ends the watch.
    private func pendingConfirmation(of applied: RemotePlayback) -> Bool {
        remotePlayback == applied
    }

    /// Whether a wake controller can bring back the TV with this assistant lane. Asked only when no TV is listening.
    private var wakeableLane: @Sendable (String) async -> Bool {
        let wake = WakeControllerClient(
            http: administrationHTTP, baseURL: administrationEdgeURL,
            keys: LibraryWire.Keys(libraryKey: SymmetricKey(data: householdKey))
        )
        return { lane in
            do {
                return try await wake.targets().contains { $0.lane == lane && $0.wakeable }
            } catch {
                DenLog.shared.info(.pairing, "wake targets unavailable: \(DenLog.errorClass(error))")
                return false
            }
        }
    }

    /// Publish a control target only when one exact active position, or one otherwise-unambiguous retained position,
    /// maps to a current TV capability. Multiple plausible targets and hidden/unknown titles fail closed.
    func publishRemotePlayback(from snapshot: RemotePlays?, in expectedLibrary: LibraryModel,
                               expected: UInt64) async {
        guard current(expected), library == nil || library === expectedLibrary,
              let snapshot else {
            remotePlays = RemotePlays()
            remotePlayback = nil
            remoteActivity = []
            return
        }
        remotePlays = snapshot
        let resolver = profileRuntime?.metadata ?? legacyMetadata
        let records = expectedLibrary.continueWatching + expectedLibrary.watchlist + expectedLibrary.watched
        var authorizedActivity: [(playback: RemotePlayback, lease: LibraryModel.PresentationLease)] = []
        for play in snapshot.exactControlPlays() {
            guard current(expected), library == nil || library === expectedLibrary else { return }
            guard play.seconds != nil, let identifier = play.identifier,
                  let scope = resolver.currentScope() else { continue }
            let titleAuthority = expectedLibrary.presentationAuthorityRevision(for: identifier)
            var title = (records.first(where: { $0.id == identifier })?.title ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lease: LibraryModel.PresentationLease
            if title.isEmpty {
                guard case .authorized(let item) = await resolver.resolveItemResult(identifier) else { continue }
                guard current(expected), library == nil || library === expectedLibrary,
                      resolver.currentScope() == scope,
                      expectedLibrary.presentationAuthorityRevision(for: identifier) == titleAuthority,
                      let admitted = expectedLibrary.admitPresentation(
                          identifier, scope: scope, ifCurrent: titleAuthority
                      ) else { continue }
                lease = admitted
                title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                guard await resolver.authorizes(identifier),
                      current(expected), library == nil || library === expectedLibrary,
                      resolver.currentScope() == scope,
                      expectedLibrary.presentationAuthorityRevision(for: identifier) == titleAuthority,
                      let admitted = expectedLibrary.admitPresentation(
                          identifier, scope: scope, ifCurrent: titleAuthority
                      ) else { continue }
                lease = admitted
            }
            guard current(expected), library == nil || library === expectedLibrary,
                  resolver.currentScope() == scope, expectedLibrary.permitsPresentation(lease) else {
                remotePlayback = nil
                remoteActivity = []
                return
            }
            guard !title.isEmpty else { continue }
            let target = devices.first(where: { $0.id == play.device })
                ?? LibraryDeviceDirectory.Device(
                    id: play.device, name: nil, kind: nil, seen: play.last
                )
            authorizedActivity.append((RemotePlayback(target: target, play: play, title: title), lease))
        }
        guard current(expected), library == nil || library === expectedLibrary else { return }
        let activity = authorizedActivity.compactMap { entry in
            expectedLibrary.permitsPresentation(entry.lease) ? entry.playback : nil
        }
        remoteActivity = activity
        guard let play = Self.unambiguousRemoteControlPlay(snapshot, targets: playTargets),
              let target = playTargets.first(where: { $0.id == play.device }),
              let visible = activity.first(where: {
                  $0.target.id == play.device && $0.identifier == play.identifier
                      && $0.season == play.season && $0.episode == play.episode
              }) else {
            remotePlayback = nil
            reportedRemotePlayback = nil
            return
        }
        let reported = RemotePlayback(target: target, play: play, title: visible.title)
        reportedRemotePlayback = reported
        remotePlayback = RemotePlayback.reconciled(reported, holding: remotePlayback)
    }

#if DEBUG
    /// Joins the one startup receipt-recovery pass so a focused test can exclude its independent control-log pull
    /// from transport counts. The production task and its request ordering are unchanged.
    func playbackReceiptPollFinishedForTesting() async {
        await playbackReceiptPoll?.value
    }

    func publishRemotePlaybackThroughProductionPathForTesting(
        _ snapshot: RemotePlays, in expectedLibrary: LibraryModel
    ) async {
        await publishRemotePlayback(from: snapshot, in: expectedLibrary, expected: generation)
    }

    /// Route-faithful test seam: production callers receive this state only from an authenticated activity log.
    func publishRemotePlaybackForTesting(
        _ snapshot: RemotePlays, titles: [MediaIdentifier: String], in expectedLibrary: LibraryModel
    ) {
        guard current(generation), library === expectedLibrary else { return }
        remotePlays = snapshot
        remoteActivity = snapshot.exactControlPlays().compactMap { play in
            guard play.seconds != nil, let identifier = play.identifier,
                  let title = titles[identifier] else { return nil }
            let target = devices.first(where: { $0.id == play.device })
                ?? LibraryDeviceDirectory.Device(id: play.device, name: nil, kind: nil, seen: play.last)
            return RemotePlayback(target: target, play: play, title: title)
        }
        guard let play = Self.unambiguousRemoteControlPlay(snapshot, targets: playTargets),
              play.seconds != nil,
              let target = playTargets.first(where: { $0.id == play.device }),
              let title = play.identifier.flatMap({ titles[$0] }) else {
            remotePlayback = nil
            reportedRemotePlayback = nil
            return
        }
        let reported = RemotePlayback(target: target, play: play, title: title)
        reportedRemotePlayback = reported
        remotePlayback = RemotePlayback.reconciled(reported, holding: remotePlayback)
    }
#endif

    /// Ambiguity is measured before capability mapping: an unknown/play-only second writer might be the device the
    /// person means to control, so it must suppress the otherwise controllable TV instead of being ignored.
    static func unambiguousRemoteControlPlay(
        _ snapshot: RemotePlays, targets: [LibraryDeviceDirectory.Device], now: Date = Date()
    ) -> RemotePlays.Play? {
        let active = snapshot.exactPlays(now: now)
        guard active.count <= 1 else { return nil }
        let candidates = active.isEmpty ? snapshot.exactControlPlays(now: now) : active
        guard candidates.count == 1, let play = candidates.first,
              targets.contains(where: {
                  $0.id == play.device && supportsTransport($0)
              }) else { return nil }
        return play
    }

    static func supportsTransport(_ target: LibraryDeviceDirectory.Device) -> Bool {
        target.controlVersion.map { $0 >= 1 } == true
    }

    private static func validTransport(_ action: PlaybackTransportPush.Action, offsetSeconds: Double?) -> Bool {
        switch action {
        case .play, .pause: offsetSeconds == nil
        case .skip: offsetSeconds.map { $0.isFinite && abs($0) <= 600 } == true
        }
    }

    private enum TransportDelivery { case sent, waking, unreachable, failed }

    private struct TransportOutcome {
        let targetID: String
        let delivery: TransportDelivery
        let wakingReceipt: LibraryDeviceSettings.WakingTransportReceipt?
    }

    private static func transportOutcome(_ routed: LibraryDeviceSettings.RoutedTransportDispatch)
        -> TransportOutcome? {
        switch routed {
        case .sent(let targetID): TransportOutcome(targetID: targetID, delivery: .sent, wakingReceipt: nil)
        case .waking(let targetID, let receipt):
            TransportOutcome(targetID: targetID, delivery: .waking, wakingReceipt: receipt)
        case .unreachable(let targetID):
            TransportOutcome(targetID: targetID, delivery: .unreachable, wakingReceipt: nil)
        case .failed(let targetID): TransportOutcome(targetID: targetID, delivery: .failed, wakingReceipt: nil)
        case .unavailable: nil
        }
    }

    /// Household authorization is linearized immediately before the sealed append begins. Once den-edge has
    /// accepted that request it cannot be recalled, but every authority/target transition cancels the owned task,
    /// suppresses stale success, and prevents any subsequent dispatch from the replaced context.
    func cancelPlayDispatch(clearRemotePlayback: Bool = true) {
        playDispatchGeneration &+= 1
        playDispatchCancel?()
        playDispatchCancel = nil
        playDispatchTargetID = nil
        transportConfirmation?.cancel()
        transportConfirmation = nil
        if clearRemotePlayback {
            remotePlayback = nil
            reportedRemotePlayback = nil
        }
    }
}
