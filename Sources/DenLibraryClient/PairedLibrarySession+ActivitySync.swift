import CryptoKit
import DenKit
import Foundation
import Observation
// swiftlint:disable file_length

extension PairedLibrarySession {
    func openLegacyLibrary(started: UInt64) async {
        guard await installLegacyActivityRuntime(expected: started) else {
            if current(started) { closeActivity(as: .unavailable) }
            return
        }
        let scope = legacyMetadata.activateUnrestricted(identity: "legacy:\(namespaceID)")
        guard authorizePresentation(legacyMetadata, library: activityModel) != nil else {
            closeActivity(as: .unavailable)
            return
        }
        legacyEpisodes.setRuntimeActive(true)
        do { try await legacyEpisodes.authorizeMetadata(scope: scope) } catch {
            closeActivity(as: .unavailable)
            return
        }
        activitySync.setActive(true)
        status = .syncingLegacyLibrary
        legacyPlaybackSettings.requireFreshAuthorization()
        let result = await activitySync.sync(waitForDisplay: true)
        guard current(started) else { return }
        if let closed = await activityClosureStatus(result) {
            closeActivity(as: closed)
            return
        }
        await refreshDevices(expected: started, canManage: true)
        guard current(started) else { return }
        await activityModel.refresh(waitForDisplay: true)
        guard current(started) else { return }
        await publishRemotePlayback(
            from: activitySync.authenticatedRemotePlays(), in: activityModel, expected: started
        )
        guard current(started) else { return }
        await refreshPlaybackPreferences(from: legacyPlaybackSettings, expected: started,
                                         expectedLibrary: activityModel)
        guard current(started) else { return }
        activityModel.onChange = { [weak self] in
            Task { @MainActor [weak self] in self?.schedule(immediate: false) }
        }
        savedPresentationWrites.invalidate()
        library = activityModel
        episodes = legacyEpisodes
        episodeRevision &+= 1
        activeProfile = nil
        profileChoices = []
        canManageDevices = true
        status = .ready
        onPresentationPublished?()
        startReadyLegacyTasks(started: started, library: activityModel)
    }

    private func startReadyLegacyTasks(started: UInt64, library: LibraryModel) {
        startLivePlaybackSync(expected: started)
        startPlaybackReceiptPoll()
        scheduleDurableDownloadsRefresh(for: library)
    }

    private func installLegacyActivityRuntime(expected: UInt64) async -> Bool {
        if activitySync != nil { return current(expected) }
        let task: Task<LegacyActivityRuntime, any Error>
        if let legacyActivityOpening {
            task = legacyActivityOpening
        } else {
            task = Task { @MainActor in try await openLegacyActivity() }
            legacyActivityOpening = task
        }
        do {
            let runtime = try await task.value
            guard current(expected) else { return false }
            activityModel = runtime.model
            legacyEpisodes = runtime.episodes
            activitySync = runtime.sync
            runtime.sync.onUpdateRequired = { [weak self, weak sync = runtime.sync] minimum in
                guard let sync else { return }
                self?.receiveUpdateRequired(minimum, from: sync)
            }
            legacyActivityOpening = nil
            return true
        } catch {
            legacyActivityOpening = nil
            DenLog.shared.error(.library, "legacy mobile activity restore failed: \(DenLog.errorClass(error))")
            return false
        }
    }

    enum ScheduledSyncResult {
        case authoritative
        case retainedStale
        case unavailable
        case cancelled
    }

    func schedule(immediate: Bool) {
        syncRequested = true
        guard !isSelectingProfile, !libraryKeyRotationInProgress else { return }
        guard scheduledSync == nil else { return }
        let started = generation
        let id = UUID()
        scheduledSyncID = id
        scheduledSync = Task { [weak self] in
            guard let self else { return }
            if !immediate {
                do { try await self.sleep(.milliseconds(350)) } catch {
                    self.lastScheduledSync = (id, .cancelled)
                    if self.scheduledSyncID == id {
                        self.scheduledSync = nil
                        self.scheduledSyncID = nil
                    }
                    return
                }
            }
            var result = ScheduledSyncResult.cancelled
            repeat {
                self.syncRequested = false
#if DEBUG
                self.scheduledPassesForTesting &+= 1
#endif
                result = await self.runScheduledSync(expected: started)
            } while self.syncRequested && self.current(started)
            self.lastScheduledSync = (id, result)
            if self.scheduledSyncID == id {
                self.scheduledSync = nil
                self.scheduledSyncID = nil
            }
        }
    }

    /// Whether a session-owned sync pass is pending or running. Its control pass withdraws every add-on capability
    /// until it reconciles the approved set again, so a capability use that failed meanwhile is retried once after
    /// `scheduledSyncFinished()` rather than given up. `addonRevision` moves only if the approved set changed.
    public var isSyncInFlight: Bool { scheduledSync != nil }

    /// Returns once the scheduled sync, if one is pending or running, has finished: for a caller that waits for the
    /// sync itself rather than for a deadline that a loaded machine can miss.
    public func scheduledSyncFinished() async {
        await scheduledSync?.value
    }

    func startLivePlaybackSync(expected: UInt64) {
        guard presentationActive, current(expected), status == .ready else { return }
        livePlaybackSync?.cancel()
        livePlaybackSync = Task { [weak self] in
            while let self, self.presentationActive, self.current(expected), !Task.isCancelled {
                let interval = Self.remotePlaybackSyncInterval(
                    hasRemoteActivity: !self.remoteActivity.isEmpty
                )
                let pace = HeldPoll(interval: interval, heldAfter: interval / 2)
                let started = ContinuousClock.now
                let outcome = await self.waitForActivityWrite(seconds: Int(interval.components.seconds))
                let pause = pace.delay(after: outcome, took: ContinuousClock.now - started)
                if pause > .zero {
                    do { try await Task.sleep(for: pause) } catch { return }
                }
                guard self.presentationActive, self.current(expected), !Task.isCancelled else { return }
                await self.synchronize()
            }
        }
    }

    /// A held read of the active profile's log: `.changed` the moment another device writes to it — the TV's play,
    /// pause or position — so the remote shows it at once instead of on the next interval. With no log, `.unheld`;
    /// a failed read is `.failed`, and `HeldPoll` waits out the interval after either.
    func waitForActivityWrite(seconds: Int) async -> HeldPoll.Outcome {
        guard let log = profileRuntime?.playbackReceiptLog() ?? activitySync?.openLog() else { return .unheld }
        return await log.waitForChanges(wait: min(seconds, HeldPoll.wait))
    }

    static func remotePlaybackSyncInterval(hasRemoteActivity: Bool) -> Duration {
        hasRemoteActivity ? .seconds(5) : .seconds(30)
    }

    private func runScheduledSync(expected: UInt64) async -> ScheduledSyncResult {
        guard current(expected), !isSelectingProfile else { return .cancelled }
        let downloadsRevision = downloadsSyncRevision
        if status == .ready {
            await revalidateAndSyncActivity(started: expected)
        } else {
            await start()
        }
        guard current(expected) else { return .cancelled }
        if downloadsSyncRevision != downloadsRevision { return .authoritative }
        return status == .ready ? .retainedStale : .unavailable
    }

    // Every activity write is preceded by fresh household control. Changed authority closes before activity.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    private func revalidateAndSyncActivity(started: UInt64) async {
        // Keep the last authenticated projection visible while the replacement is revalidated. Clearing it here
        // made every settings control briefly fall back to its default value during every write and foreground
        // refresh. Any failed or changed authority still closes the activity below and clears the projection there.
        let (controlResult, observation) = await synchronizeControl(expected: started)
        guard current(started) else { return }
        guard case .completed = controlResult,
              let observation else {
            if case .updateRequired = controlResult { return }
            if optimisticallyRestoredProfile, controlResult != .moved {
                // An outage is not revocation. Keep the sealed exact profile visible and read-only.
                status = .ready
                return
            }
            if profileRuntime != nil, controlResult != .moved, controlResult != .inactive {
                // A pass that did not reach the authenticated head (a timed-out or offline pull, or a pass
                // already in flight) is an outage, not revocation. The profile this runtime last proved stays
                // mounted, so a playing title keeps its authority; this pass skips its activity sync, and queued
                // writes leave only after a later pass re-proves the same profile. A moved library, a changed
                // directory or another profile still closes it.
                status = .ready
                return
            }
            if profileRuntime != nil {
                closeProfileActivity(using: nil, status: controlResult == .moved ? .moved : .unavailable)
            } else {
                closeActivity(as: controlResult == .moved ? .moved : .unavailable)
            }
            return
        }
        if let runtime = profileRuntime {
            if runtime.isVisitor {
                guard case .valid(let directory) = observation.state,
                      let id = activeProfile?.visitorNamespace,
                      runtime.choice.visitorNamespace == id else {
                    closeProfileActivity(using: observation)
                    return
                }
                guard let scope = configureVisitorMetadata(
                    runtime.metadata, owner: directory.owner,
                    generation: observation.generation, visitorID: id
                ) else {
                    closeProfileActivity(using: nil, status: .unavailable)
                    return
                }
                guard authorizePresentation(runtime.metadata, library: runtime.library) != nil,
                      let runtimeEpisodes = runtime.episodes else {
                    closeProfileActivity(using: nil, status: .unavailable)
                    return
                }
                do { try await runtimeEpisodes.authorizeMetadata(scope: scope) } catch {
                    closeProfileActivity(using: nil, status: .unavailable)
                    return
                }
                let result = await runtime.synchronize()
                guard current(started) else { return }
                if case .updateRequired(let minimum) = result {
                    closeProfileActivity(using: nil, status: .updateRequired(minimum: minimum))
                    return
                }
                guard case .completed = result else { return }
                activeProfile = .visitor(id: id, owner: directory.owner)
                profileChoices = presentedProfileChoices(in: directory)
                resetDownloadsForAuthority()
                trackerConnections = []
                devices = []
                playTargets = []
                remotePlayback = nil
                remoteActivity = []
                remotePlays = RemotePlays()
                canManageDevices = false
                status = .ready
                return
            }
            guard validateActiveAuthority(observation) else {
                closeProfileActivity(using: observation)
                return
            }
            guard let scope = await configureMetadata(
                runtime.metadata, for: runtime.choice.id, observation: observation
            ) else {
                closeProfileActivity(using: nil, status: .unavailable)
                return
            }
            guard let presentationChange = authorizePresentation(
                runtime.metadata, library: runtime.library
            ) else {
                closeProfileActivity(using: nil, status: .unavailable)
                return
            }
#if DEBUG
            await afterPresentationAuthorizationForTesting?()
            guard current(started), self.library === runtime.library else { return }
#endif
            guard let runtimeEpisodes = runtime.episodes else { return }
            let episodeMetadataRevision = await runtimeEpisodes.contentRevision
            do {
                try await runtimeEpisodes.revokeMetadata(for: presentationChange.revokedTitles)
                // `scope` hashes the profile policy. A changed scope purges inside the
                // episode store; an identical reached-head refresh keeps metadata admitted by fresh maturity
                // evidence, avoiding a blank/reload cycle on every routine control poll.
                try await runtimeEpisodes.authorizeMetadata(scope: scope)
            } catch {
                closeProfileActivity(using: nil, status: .unavailable)
                return
            }
            let episodeMetadataChanged = await runtimeEpisodes.contentRevision != episodeMetadataRevision
            if optimisticallyRestoredProfile {
                // Both the fresh reached-head directory and the episode metadata fence must agree before either
                // activity store may accept a mutation. Enabling the library first left a small split-authority
                // window when episode authorization failed.
                runtime.setWritesAuthorized(true)
                optimisticallyRestoredProfile = false
            }
            if episodeMetadataChanged { episodeRevision &+= 1 }
            let episodeActivityRevision = await runtimeEpisodes.contentRevision
            let activityResult = await runtime.synchronize()
            guard current(started) else { return }
            let episodeActivityChanged = await runtimeEpisodes.contentRevision != episodeActivityRevision
            if case .updateRequired(let minimum) = activityResult {
                closeProfileActivity(using: nil, status: .updateRequired(minimum: minimum))
            } else if activityResult == .moved || activityResult == .inactive {
                closeProfileActivity(using: nil, status: activityResult == .moved ? .moved : .unavailable)
            } else if case .completed = activityResult {
                if episodeActivityChanged { episodeRevision &+= 1 }
                await refreshPlaybackPreferences(from: runtime.playbackSettings, expected: started,
                                                 expectedLibrary: runtime.library)
                guard current(started) else { return }
                if case .valid(let directory) = observation.state,
                   let interfaceLanguage = presentationInterfaceLanguage {
                    do {
                        try profileAuthoritySnapshots.save(
                            directory: directory, generation: observation.generation,
                            profileID: runtime.choice.id,
                            approved: runtime.metadata.presentationAuthorization()?.approved,
                            interfaceLanguage: interfaceLanguage
                        )
                    } catch { profileAuthoritySnapshots.clear() }
                } else {
                    profileAuthoritySnapshots.clear()
                }
                downloadsSyncRevision &+= 1
                await refreshDevices(expected: started)
                await publishRemotePlayback(
                    from: runtime.authenticatedRemotePlays(), in: runtime.library, expected: started
                )
            }
            return
        }
        switch HouseholdLibraryActivityPolicy(authenticated: observation) {
        case .legacyHousehold:
            legacyPlaybackSettings.requireFreshAuthorization()
            let episodeActivityRevision = await legacyEpisodes.contentRevision
            let activityResult = await activitySync.sync()
            guard current(started) else { return }
            let episodeActivityChanged = await legacyEpisodes.contentRevision != episodeActivityRevision
            if let closed = await activityClosureStatus(activityResult) {
                closeActivity(as: closed)
            } else {
                if episodeActivityChanged { episodeRevision &+= 1 }
                await refreshPlaybackPreferences(from: legacyPlaybackSettings, expected: started,
                                                 expectedLibrary: activityModel)
                downloadsSyncRevision &+= 1
                await refreshDevices(expected: started)
                await publishRemotePlayback(
                    from: activitySync.authenticatedRemotePlays(), in: activityModel, expected: started
                )
            }
        case .profileSelectionRequired:
            savedPresentationWrites.invalidate()
            activityModel?.onChange = nil
            legacyEpisodes?.setRuntimeActive(false)
            activitySync?.setActive(false)
            library = nil
            episodes = nil
            playbackPreferences = nil
            presentationInterfaceLanguage = nil
            resetDownloadsForAuthority()
            guard case .valid(let directory) = observation.state else {
                closeActivity(as: .invalidProfileDirectory)
                return
            }
            await openProfileHousehold(directory: directory, snapshot: observation, started: started)
        case .invalidProfileDirectory:
            closeActivity(as: .invalidProfileDirectory)
        case .awaitingAuthenticatedControl:
            closeActivity(as: .unavailable)
        }
    }

    /// A rotation receipt is intentionally stronger than ordinary convergence: the exact active activity log must
    /// have read one current remote head and delivered every locally staged row. Profile reset copies only remote
    /// libraries, so retiring one after a best-effort pass could otherwise strand local progress in the old namespace.
    func flushActivityForKeyRotation(started: UInt64) async -> Bool {
        let (controlResult, observation) = await synchronizeControl(expected: started)
        guard current(started), case .completed = controlResult, let observation else { return false }
        if let runtime = profileRuntime {
            guard validateActiveAuthority(observation) else { return false }
            guard await runtime.flushForKeyRotation() else {
                if case .updateRequired(let minimum) = await runtime.compatibilityRequirement() {
                    closeProfileActivity(using: nil, status: .updateRequired(minimum: minimum))
                }
                return false
            }
            guard current(started), validateActiveAuthority(observation) else { return false }
            return true
        }
        guard case .legacyHousehold = HouseholdLibraryActivityPolicy(authenticated: observation) else { return false }
        legacyPlaybackSettings.requireFreshAuthorization()
        guard await activitySync.flushForKeyRotation() else {
            if case .updateRequired(let minimum) = await activitySync.compatibilityRequirement() {
                closeActivity(as: .updateRequired(minimum: minimum))
            }
            return false
        }
        guard current(started) else { return false }
        return await activityClosureStatus(.completed(changed: 0)) == nil
    }

    func closeActivity(as newStatus: Status) {
        // Close is an authority transition even when the old and replacement preference snapshots are both nil.
        let retainedInterfaceLanguage: InterfaceLanguage? = if case .updateRequired = newStatus {
            presentationInterfaceLanguage
        } else {
            nil
        }
        savedPresentationWrites.invalidate()
        profileAuthoritySnapshots.clear()
        cancelPlayDispatch()
        cachedProfileEpisodeOpening?.cancel()
        cachedProfileEpisodeOpening = nil
        livePlaybackSync?.cancel()
        livePlaybackSync = nil
        durableDownloadsRefreshTask?.cancel()
        durableDownloadsRefreshTask = nil
        playbackReceiptPoll?.cancel()
        playbackReceiptNoticeGeneration &+= 1
        playbackReceiptPoll = nil
        playbackReceiptRecovery = .idle
        pendingAddonApprovals = []
        installedAddons = []
        activityModel?.onChange = nil
        legacyEpisodes?.setRuntimeActive(false)
        activitySync?.setActive(false)
        legacyMetadata.deactivate()
        library = nil
        episodes = nil
        devices = []
        playTargets = []
        remotePlayback = nil
        remoteActivity = []
        remotePlays = RemotePlays()
        playbackPreferences = nil
        presentationInterfaceLanguage = retainedInterfaceLanguage
        resetDownloadsForAuthority()
        profileChoices = []
        activeProfile = nil
        optimisticallyRestoredProfile = false
        canManageDevices = false
        status = newStatus
    }

    /// A direct recovery, exact-write, or move operation can be the first request to learn that this build is no
    /// longer compatible. Retire the exact owning authority immediately; identity checks keep a late refusal from a
    /// replaced profile or legacy runtime from closing its successor.
    func receiveUpdateRequired(_ minimum: Int?, from source: RemoteLibrarySync) {
        guard active else { return }
        if source === controlSync {
            if profileRuntime != nil {
                closeProfileActivity(using: nil, status: .updateRequired(minimum: minimum))
            } else {
                closeActivity(as: .updateRequired(minimum: minimum))
            }
        } else if source === activitySync {
            closeActivity(as: .updateRequired(minimum: minimum))
        }
    }

    private func receiveUpdateRequired(_ minimum: Int?, from source: PairedProfileActivityRuntime) {
        guard active, profileRuntime === source else { return }
        closeProfileActivity(using: nil, status: .updateRequired(minimum: minimum))
    }

    func receiveJobsUpdateRequired(_ minimum: Int?) {
        let required = minimum ?? HearthJobsClient.nativeGeneration + 1
        guard active else { return }
        if profileRuntime != nil {
            closeProfileActivity(using: nil, status: .updateRequired(minimum: required))
        } else {
            closeActivity(as: .updateRequired(minimum: required))
        }
    }

    func observeUpdateRequirement(from runtime: PairedProfileActivityRuntime) {
        runtime.onUpdateRequired = { [weak self, weak runtime] minimum in
            guard let runtime else { return }
            self?.receiveUpdateRequired(minimum, from: runtime)
        }
    }

    /// Nil means the pass freshly confirmed legacy activity may remain open; every other result closes it.
    private func activityClosureStatus(_ result: RemoteLibrarySync.Result) async -> Status? {
        if case .updateRequired(let minimum) = result { return .updateRequired(minimum: minimum) }
        if result == .moved { return .moved }
        guard case .completed = result,
              let observation = await activitySync.authenticatedProfileDirectory() else { return .unavailable }
        switch HouseholdLibraryActivityPolicy(authenticated: observation) {
        case .legacyHousehold: return nil
        case .profileSelectionRequired: return .profileSelectionRequired
        case .invalidProfileDirectory: return .invalidProfileDirectory
        case .awaitingAuthenticatedControl: return .unavailable
        }
    }
}
// swiftlint:enable file_length
