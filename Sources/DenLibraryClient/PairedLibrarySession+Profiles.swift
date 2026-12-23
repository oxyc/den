import CryptoKit
import DenKit
import Foundation
import Observation
// swiftlint:disable file_length

extension PairedLibrarySession {
    /// Draw the exact profile that this installation last authenticated while the new control pass is in flight.
    /// Both independent local facts must agree: LibraryLog's AEAD-sealed directory and this store's separately
    /// AEAD-sealed profile/generation receipt. The opened runtime is presentation-only until fresh confirmation.
    func openCachedProfileForPresentation(started: UInt64) async -> Bool {
        guard current(started), profileRuntime == nil,
              let cached = profileAuthoritySnapshots.load() else { return false }
        if case .updateRequired(let minimum) = await controlSync.compatibilityRequirement() {
            profileAuthoritySnapshots.clear()
            status = .updateRequired(minimum: minimum)
            return false
        }
        let restored = await controlSync.restoredProfileDirectory()
        guard current(started), restored.generation == cached.generation,
              case .valid(let directory) = restored.state, directory == cached.directory,
              case .selected(let selected) = profileSelectionStore.selection(in: directory),
              selected.id == cached.profileID,
              let entry = directory.liveEntry(id: cached.profileID), selected == PairedProfileChoice(entry: entry)
        else { return false }

        let candidate: PairedProfileActivityRuntime
        do { candidate = try await profileRuntimeFactory.open(entry) } catch { return false }
        observeUpdateRequirement(from: candidate)
        var published = false
        defer { if !published { candidate.deactivate() } }
        if case .updateRequired(let minimum) = await candidate.compatibilityRequirement() {
            profileAuthoritySnapshots.clear()
            status = .updateRequired(minimum: minimum)
            return false
        }
        let identity = "\(namespaceID):\(cached.generation):\(entry.id.rawValue)"
        let scope: PairedTitleMetadataResolver.Scope
        if entry.role == .kid {
            guard let approved = cached.approved else { return false }
            scope = candidate.metadata.activateKid(
                identity: identity,
                policy: .init(maximumAge: entry.policy.maximumAge,
                              unknownRatings: entry.policy.unknownRatings),
                approved: approved
            )
        } else {
            guard cached.approved == nil else { return false }
            scope = candidate.metadata.activateUnrestricted(identity: identity)
        }
        advanceMetadataAuthority()
        guard authorizePresentation(candidate.metadata, library: candidate.library) != nil else { return false }
        candidate.setWritesAuthorized(false)
        await candidate.library.refresh(waitForDisplay: false)
        guard current(started) else { return false }

        savedPresentationWrites.invalidate()
        settingsAuthorityGeneration &+= 1
        profileRuntime = candidate
        activeProfileAuthority = ProfileAuthority(generation: cached.generation, entry: entry)
        activeProfile = candidate.choice
        profileChoices = presentedProfileChoices(in: directory)
        library = candidate.library
        episodes = nil
        playbackPreferences = nil
        presentationInterfaceLanguage = cached.interfaceLanguage
        resetDownloadsForAuthority()
        devices = []
        playTargets = []
        canManageDevices = false
        optimisticallyRestoredProfile = true
        status = .ready
        onPresentationPublished?()
        published = true
        cachedProfileEpisodeOpening?.cancel()
        cachedProfileEpisodeOpening = Task(priority: .utility) { @MainActor [weak self, weak candidate] in
            guard let self, let candidate,
                  let openedEpisodes = await candidate.openEpisodesForPresentation(),
                  self.current(started), self.profileRuntime === candidate,
                  self.optimisticallyRestoredProfile else { return }
            do {
                try await openedEpisodes.authorizeMetadata(
                    scope: scope, revalidateRestricted: !scope.permitsLibraryFallback
                )
            } catch { return }
            guard self.current(started), self.profileRuntime === candidate,
                  self.optimisticallyRestoredProfile else { return }
            self.episodes = openedEpisodes
            self.episodeRevision &+= 1
            self.cachedProfileEpisodeOpening = nil
        }
        DenLog.shared.info(.perf, "launch: sealed profile library on screen at \(Perf.sinceProcessStartText)")
        return true
    }

    func openProfileHousehold(directory: ProfileDirectory, snapshot: ProfileDirectorySnapshot,
                              started: UInt64) async {
        guard settleVisitorRetirements(in: directory) else {
            closeProfileActivity(using: nil, status: .unavailable)
            return
        }
        let preservesCachedPresentation = optimisticallyRestoredProfile && validateActiveAuthority(snapshot)
        if optimisticallyRestoredProfile && !preservesCachedPresentation {
            profileAuthoritySnapshots.clear()
            closeProfileActivity(using: snapshot)
        }
        cancelPlayDispatch()
        profileChoices = presentedProfileChoices(in: directory)
        devices = []
        playTargets = []
        remotePlayback = nil
        remoteActivity = []
        remotePlays = RemotePlays()
        canManageDevices = false
        if !preservesCachedPresentation, case .updateRequired = status {
            // A restored activity latch keeps the exclusive surface mounted until the selected profile's newer-wire
            // pass reaches its head. The candidate remains unpublished throughout this recovery attempt.
        } else if !preservesCachedPresentation {
            status = .profileSelectionRequired
        }
        switch profileSelectionStore.selection(in: directory) {
        case .selected(let choice):
            isSelectingProfile = true
            defer {
                isSelectingProfile = false
                if syncRequested { schedule(immediate: true) }
            }
            let result = await activateProfile(
                id: choice.id, ownerPIN: nil, restoring: true, expected: started,
                firstObservation: snapshot
            )
            if preservesCachedPresentation, result != .activated, profileRuntime != nil {
                status = .ready
            }
        case .visitor:
            isSelectingProfile = true
            defer {
                isSelectingProfile = false
                if syncRequested { schedule(immediate: true) }
            }
            _ = await activateVisitor(
                ownerPIN: nil, restoring: true, expected: started, firstObservation: snapshot
            )
        case .missing, .invalid:
            break
        case .unavailable:
            status = .unavailable
        }
    }

    private func settleVisitorRetirements(in directory: ProfileDirectory) -> Bool {
        guard recoverVisitorRetirement(in: directory) else { return false }
        do {
            try profileRuntimeFactory.removeRetiredVisitors()
            return true
        } catch { return false }
    }

    /// Completes or rolls back the one exact namespace move after process death. Unknown/missing receipts fail
    /// closed instead of silently opening Owner or exposing a different visit.
    private func recoverVisitorRetirement(in directory: ProfileDirectory) -> Bool {
        let retirement: PairedProfileSelectionStore.Retirement
        switch profileSelectionStore.retirement() {
        case .missing:
            return true
        case .pending(let pending):
            retirement = pending
        case .invalid, .unavailable:
            return false
        }
        let target = ProfileDirectory.ProfileID(rawValue: retirement.targetProfileId)
        if profileRuntimeFactory.visitorExists(retirement.visitorNamespace) {
            do {
                try profileSelectionStore.saveVisitor(retirement.visitorNamespace)
                return true
            } catch { return false }
        }
        guard let staged = profileRuntimeFactory.retiredVisitor(
            id: retirement.visitorNamespace, receipt: retirement.receipt
        ) else {
            return clearCompletedRetirement(target: target, in: directory)
        }
        if directory.liveEntry(id: target).flatMap(PairedProfileChoice.init) != nil {
            do {
                try profileSelectionStore.saveRetirementTarget(target, in: directory)
                try profileRuntimeFactory.removeRetiredVisitor(staged)
            } catch { return false }
            try? profileSelectionStore.clearRetirement()
            return true
        }
        guard profileRuntimeFactory.restoreVisitor(staged) else { return false }
        do {
            try profileSelectionStore.saveVisitor(retirement.visitorNamespace)
            return true
        } catch { return false }
    }

    /// With no staged visitor left, a retirement is finished only when the target profile is already the selection.
    private func clearCompletedRetirement(target: ProfileDirectory.ProfileID, in directory: ProfileDirectory) -> Bool {
        guard case .selected(let choice) = profileSelectionStore.selection(in: directory), choice.id == target else {
            return false
        }
        do {
            try profileSelectionStore.clearRetirement()
            return true
        } catch { return false }
    }

    func presentedProfileChoices(in directory: ProfileDirectory) -> [PairedProfileChoice] {
        var choices = PairedProfileChoice.choices(in: directory)
        let visitorID = activeProfile?.visitorNamespace ?? UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
        choices.append(.visitor(id: visitorID, owner: directory.owner))
        return choices
    }

    // Visitor activation deliberately shares the two fresh household-control proofs with persistent selection,
    // but opens no profile key, RemoteLibrarySync, tracker journal, assistant target or download authority.
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    func activateVisitor(ownerPIN: String?, restoring: Bool, expected: UInt64,
                         firstObservation supplied: ProfileDirectorySnapshot? = nil)
        async -> ProfileSelectionResult {
        guard current(expected) else { return .unavailable }
        let first: ProfileDirectorySnapshot
        if let supplied {
            first = supplied
        } else {
            let (result, observation) = await synchronizeControl(expected: expected)
            guard current(expected), case .completed = result, let observation else { return .unavailable }
            first = observation
        }
        guard case .valid(let directory) = first.state else { return .invalidProfile }
        let owner = directory.owner
        let authorization: ProfileAuthorization
        if restoring || activeProfile?.role != .kid {
            authorization = .allowed(revalidate: .none)
        } else {
            authorization = authorize(entry: owner, in: directory, ownerPIN: ownerPIN)
        }
        switch authorization {
        case .pinRequired: return .pinRequired
        case .incorrectPIN: return .incorrectPIN
        case .unavailable: return .unavailable
        case .allowed: break
        }

        let id: UUID
        if restoring, case .visitor(let saved) = profileSelectionStore.selection(in: directory) {
            id = saved
        } else {
            id = UUID()
        }
        let candidate: PairedProfileActivityRuntime
        do {
            candidate = try await profileRuntimeFactory.openVisitor(
                id: id, owner: owner, requireExisting: restoring
            )
        } catch {
            return .unavailable
        }
        var published = false
        defer {
            if !published {
                candidate.deactivate()
                if !restoring { try? profileRuntimeFactory.removeVisitor(id) }
            }
        }

        let (secondResult, secondObservation) = await synchronizeControl(expected: expected)
        guard current(expected), case .completed = secondResult, let secondObservation,
              case .valid(let secondDirectory) = secondObservation.state,
              secondObservation.generation == first.generation,
              secondDirectory.owner == owner else { return .unavailable }
        if case .allowed(let proof) = authorization,
           let failure = revalidate(
               proof, entry: owner, in: secondDirectory,
               generation: secondObservation.generation, ownerPIN: ownerPIN
           ) { return failure }

        guard let scope = configureVisitorMetadata(
            candidate.metadata, owner: secondDirectory.owner,
            generation: secondObservation.generation, visitorID: id
        ) else { return .unavailable }
        guard authorizePresentation(candidate.metadata, library: candidate.library) != nil,
              let candidateEpisodes = candidate.episodes else { return .unavailable }
        do { try await candidateEpisodes.authorizeMetadata(scope: scope) } catch { return .unavailable }
        await candidate.library.refresh(waitForDisplay: false)
        guard current(expected) else { return .unavailable }
        onPlaybackSourceAuthorityWillChange?()
        savedPresentationWrites.invalidate()
        do {
#if DEBUG
            if failVisitorMarkerSaveForTesting {
                throw PairedProfileActivityRuntimeFactory.OpenError.invalidProfileID
            }
#endif
            try profileSelectionStore.saveVisitor(id)
        } catch {
            onPresentationPublished?()
            return .unavailable
        }
        profileAuthoritySnapshots.clear()

        let old = profileRuntime
        candidate.library.onChange = { [weak self] in
            Task { @MainActor [weak self] in self?.schedule(immediate: false) }
        }
        settingsAuthorityGeneration &+= 1
        profileRuntime = candidate
        activeProfileAuthority = nil
        activeProfile = candidate.choice
        profileChoices = presentedProfileChoices(in: secondDirectory)
        library = candidate.library
        episodes = candidateEpisodes
        episodeRevision &+= 1
        playbackPreferences = nil
        presentationInterfaceLanguage = nil
        resetDownloadsForAuthority()
        devices = []
        playTargets = []
        remotePlayback = nil
        remoteActivity = []
        remotePlays = RemotePlays()
        trackerConnections = []
        canManageDevices = false
        optimisticallyRestoredProfile = false
        status = .ready
        onPresentationPublished?()
        published = true
        if old !== candidate { old?.deactivate() }
        return .activated
    }

    // Candidate activation is deliberately not split across public calls: both control passes, the fixed-key
    // activity pass, durable marker, and publication share one lifecycle fence.
    // swiftlint:disable:next function_body_length cyclomatic_complexity
    func activateProfile(id: ProfileDirectory.ProfileID, ownerPIN: String?, restoring: Bool,
                         expected: UInt64, firstObservation supplied: ProfileDirectorySnapshot? = nil)
        async -> ProfileSelectionResult {
        guard current(expected) else { return .unavailable }
        // One line per awaited step, so a selection that never returns shows which step it is waiting in.
        let started = ContinuousClock.now
        func step(_ name: String) {
            let elapsed = started.duration(to: .now).components
            let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
            DenLog.shared.info(.library, "profile activation: \(name) at \(ms)ms")
        }
        step("started (restoring: \(restoring))")
        let first: ProfileDirectorySnapshot
        if let supplied {
            first = supplied
        } else {
            let (result, observation) = await synchronizeControl(expected: expected)
            step("first control pass \(result)")
            guard current(expected), case .completed = result, let observation else {
                invalidateActiveProfileIfUnproven()
                return .unavailable
            }
            first = observation
        }
        guard case .valid(let directory) = first.state else {
            closeProfileActivity(using: first)
            return .invalidProfile
        }
        preserveActiveProfile(onlyIfValidIn: directory, snapshot: first)
        profileChoices = presentedProfileChoices(in: directory)
        guard let entry = directory.liveEntry(id: id), PairedProfileChoice(entry: entry) != nil else {
            return .invalidProfile
        }

        let authorization = restoring ? ProfileAuthorization.allowed(revalidate: .none)
            : authorize(entry: entry, in: directory, ownerPIN: ownerPIN)
        switch authorization {
        case .pinRequired: return .pinRequired
        case .incorrectPIN: return .incorrectPIN
        case .unavailable: return .unavailable
        case .allowed: break
        }

        var retiredVisitor: PairedProfileActivityRuntimeFactory.RetiredVisitor?
        var retiringVisitorID: UUID?
        var visitorRetirementCommitted = false
        defer {
            if let retiredVisitor, !visitorRetirementCommitted {
                if profileRuntimeFactory.restoreVisitor(retiredVisitor) {
                    try? profileSelectionStore.clearRetirement()
                    onPresentationPublished?()
                } else {
                    closeProfileActivity(using: nil, status: .unavailable)
                }
            }
        }
        if let visitorID = activeProfile?.visitorNamespace {
            retiringVisitorID = visitorID
            onPlaybackSourceAuthorityWillChange?()
            savedPresentationWrites.invalidate()
            let receipt = UUID()
            do {
                try profileSelectionStore.beginRetiringVisitor(visitorID, target: id, receipt: receipt)
#if DEBUG
                if failVisitorRetirementForTesting {
                    throw PairedProfileActivityRuntimeFactory.OpenError.invalidProfileID
                }
#endif
                retiredVisitor = try profileRuntimeFactory.retireVisitor(visitorID, receipt: receipt)
#if DEBUG
                await afterVisitorRetirementForTesting?()
                guard current(expected) else { return .unavailable }
#endif
            } catch {
                try? profileSelectionStore.clearRetirement()
                onPresentationPublished?()
                return .cleanupFailed
            }
        }

        let reusedCachedCandidate = optimisticallyRestoredProfile
            && profileRuntime?.choice.id == entry.id
            && profileRuntime?.keyVersion == entry.library.keyVersion
        let candidate: PairedProfileActivityRuntime
        if reusedCachedCandidate, let cached = profileRuntime {
            candidate = cached
        } else {
            do {
                candidate = try await profileRuntimeFactory.open(entry)
                observeUpdateRequirement(from: candidate)
            } catch {
                return .unavailable
            }
        }
        var published = reusedCachedCandidate
        defer { if !published { candidate.deactivate() } }
        let previousEpisodes = episodes
        let previousEpisodeContentRevision = await previousEpisodes?.contentRevision
        // Keep the candidate resolver inactive until the second fresh control pass proves its final authority.
        step("authorized; profile opened")
        let activityResult = await candidate.synchronize(waitForDisplay: false)
        step("profile synced \(activityResult)")
        guard current(expected) else { return .unavailable }
        if case .updateRequired(let minimum) = activityResult {
            closeProfileActivity(using: nil, status: .updateRequired(minimum: minimum))
            return .unavailable
        }
        guard case .completed = activityResult else { return .unavailable }

        let (secondResult, secondObservation) = await synchronizeControl(expected: expected)
        step("second control pass \(secondResult)")
        guard current(expected), case .completed = secondResult, let secondObservation else {
            invalidateActiveProfileIfUnproven()
            return .unavailable
        }
        guard case .valid(let secondDirectory) = secondObservation.state else {
            closeProfileActivity(using: secondObservation)
            return .unavailable
        }
        preserveActiveProfile(onlyIfValidIn: secondDirectory, snapshot: secondObservation)
        guard secondObservation.generation == first.generation,
              secondDirectory.liveEntry(id: id) == entry else {
            return .unavailable
        }
        if case .allowed(let revalidation) = authorization,
           let failure = revalidate(
               revalidation, entry: entry, in: secondDirectory,
               generation: secondObservation.generation, ownerPIN: ownerPIN
           ) {
            return failure
        }
        guard let scope = await configureMetadata(
            candidate.metadata, for: entry, observation: secondObservation
        ) else { return .unavailable }
        step("metadata configured")
        guard authorizePresentation(candidate.metadata, library: candidate.library) != nil else {
            return .unavailable
        }
        guard let candidateEpisodes = candidate.episodes else { return .unavailable }
        do {
            try await candidateEpisodes.authorizeMetadata(
                scope: scope, revalidateRestricted: !scope.permitsLibraryFallback
            )
        } catch { return .unavailable }
        step("episodes authorized")
        // The local projection is already authorized above. Publish its cached display fields now and let
        // LibraryModel repair any incomplete title metadata in the background. Waiting for every old record to
        // revisit metadata kept the startup surface up for more than a second on a warm, unchanged library.
        await candidate.library.refresh(waitForDisplay: false)
        let candidateEpisodeContentRevision = await candidateEpisodes.contentRevision
        step("library refreshed")
        guard current(expected) else { return .unavailable }
        let candidateCanManageDevices = candidate.choice.role == .owner
        let candidateSnapshot = await householdSettings.deviceCapabilities()
        let candidatePlaybackPreferences = await candidate.playbackSettings.snapshot()
        guard current(expected) else { return .unavailable }
        if let retiringVisitorID {
            do { try onVisitorRetirementWillCommit?(retiringVisitorID) } catch { return .cleanupFailed }
        }
        do {
            if retiredVisitor != nil {
                try profileSelectionStore.saveRetirementTarget(id, in: secondDirectory)
            } else {
                try profileSelectionStore.save(id, in: secondDirectory)
            }
        } catch { return retiredVisitor == nil ? .unavailable : .cleanupFailed }
        if let retiredVisitor, let retiringVisitorID {
            do {
                try profileRuntimeFactory.removeRetiredVisitor(retiredVisitor)
            } catch {
                // The replacement is not published until exact visit deletion succeeds. Restore both the marker
                // and directory so the user can unlock storage and retry without losing the visit or leaking it.
                try? profileSelectionStore.saveVisitor(retiringVisitorID)
                return .cleanupFailed
            }
            // A process death or storage error after deletion is recoverable: the retained target marker plus
            // receipt and absence of both Visitor directories proves deletion committed, so launch clears it.
            try? profileSelectionStore.clearRetirement()
        }
        visitorRetirementCommitted = true
        candidate.setWritesAuthorized(true)
        do {
            if let interfaceLanguage = candidatePlaybackPreferences?.interfaceLanguage {
                try profileAuthoritySnapshots.save(
                    directory: secondDirectory, generation: secondObservation.generation, profileID: id,
                    approved: candidate.metadata.presentationAuthorization()?.approved,
                    interfaceLanguage: interfaceLanguage
                )
            } else {
                profileAuthoritySnapshots.clear()
            }
        } catch {
            // A stale receipt must never survive a successfully selected replacement profile.
            profileAuthoritySnapshots.clear()
        }

        let old = profileRuntime
        candidate.library.onChange = { [weak self] in
            Task { @MainActor [weak self] in self?.schedule(immediate: false) }
        }
        // Fence the old profile through the final saved-file rename before publishing its replacement. Equal
        // preferences or a later A→B→A scope must not let an old Home writer become current again.
        savedPresentationWrites.invalidate()
        settingsAuthorityGeneration &+= 1
        profileRuntime = candidate
        activeProfileAuthority = ProfileAuthority(generation: secondObservation.generation, entry: entry)
        activeProfile = candidate.choice
        profileChoices = presentedProfileChoices(in: secondDirectory)
        library = candidate.library
        cachedProfileEpisodeOpening?.cancel()
        cachedProfileEpisodeOpening = nil
        let episodesChanged = previousEpisodes !== candidate.episodes
            || candidateEpisodeContentRevision != previousEpisodeContentRevision
        episodes = candidate.episodes
        if episodesChanged { episodeRevision &+= 1 }
        playbackPreferences = candidatePlaybackPreferences
        presentationInterfaceLanguage = candidatePlaybackPreferences?.interfaceLanguage
        resetDownloadsForAuthority()
        canManageDevices = candidateCanManageDevices
        optimisticallyRestoredProfile = false
        // The directory is a display-safe household projection. Keep it visible for every active profile;
        // `canManageDevices` gates mutations, not whether linked/offline devices exist.
        devices = candidateSnapshot.devices
        playTargets = candidateSnapshot.playTargets
        status = .ready
        onPresentationPublished?()
        startPlaybackReceiptPoll()
        await publishRemotePlayback(
            from: candidate.authenticatedRemotePlays(), in: candidate.library, expected: expected
        )
        guard current(expected), profileRuntime === candidate else { return .unavailable }
        startLivePlaybackSync(expected: expected)
        scheduleDurableDownloadsRefresh(for: candidate.library)
        published = true
        if old !== candidate { old?.deactivate() }
        step("activated")
        return .activated
    }

    private func authorize(entry: ProfileDirectory.Entry, in directory: ProfileDirectory,
                           ownerPIN: String?) -> ProfileAuthorization {
        var requiresPIN = entry.role == .owner
        if entry.role == .kid, let current = activeProfile, current.role == .kid {
            requiresPIN = isPolicyRelaxation(from: current.policy, to: entry.policy)
            if !requiresPIN {
                guard let activeProfileAuthority else { return .unavailable }
                return .allowed(revalidate: .sourceProfile(activeProfileAuthority))
            }
        }
        guard requiresPIN else { return .allowed(revalidate: .none) }
        switch householdSettings.pinState {
        case .absent where entry.role == .owner && directory.liveEntries.count == 1:
            return .allowed(revalidate: .soleOwnerWithoutPIN)
        case .stored:
            guard let ownerPIN else { return .pinRequired }
            return householdSettings.verifyOwnerPIN(ownerPIN) == .matches
                ? .allowed(revalidate: .ownerPIN) : .incorrectPIN
        case .unknown, .unavailable, .absent, .invalid:
            return .pinRequired
        }
    }

    private func revalidate(_ proof: SecondPassAuthorization, entry: ProfileDirectory.Entry,
                            in directory: ProfileDirectory, generation: String?, ownerPIN: String?)
        -> ProfileSelectionResult? {
        switch proof {
        case .none:
            return nil
        case .ownerPIN:
            return secondPassPINFailure(ownerPIN)
        case .soleOwnerWithoutPIN:
            if householdSettings.pinState == .absent,
               entry.role == .owner, directory.liveEntries.count == 1 {
                return nil
            }
            guard householdSettings.pinState == .stored else { return .pinRequired }
            return secondPassPINFailure(ownerPIN)
        case .sourceProfile(let authority):
            guard generation == authority.generation,
                  directory.liveEntry(id: authority.entry.id) == authority.entry else {
                return .unavailable
            }
            return nil
        }
    }

    private func secondPassPINFailure(_ ownerPIN: String?) -> ProfileSelectionResult? {
        guard let ownerPIN else { return .pinRequired }
        switch householdSettings.verifyOwnerPIN(ownerPIN) {
        case .matches: return nil
        case .incorrect: return .incorrectPIN
        default: return .pinRequired
        }
    }

    private func isPolicyRelaxation(from current: PairedProfileChoice.Policy,
                                    to target: ProfileDirectory.Policy) -> Bool {
        let currentAge = current.maximumAge ?? Int.max
        let targetAge = target.maximumAge ?? Int.max
        return targetAge > currentAge ||
            (current.unknownRatings == .block && target.unknownRatings == .allow)
    }

    func validateActiveAuthority(_ snapshot: ProfileDirectorySnapshot) -> Bool {
        guard let authority = activeProfileAuthority,
              snapshot.generation == authority.generation,
              case .valid(let directory) = snapshot.state else { return false }
        return directory.liveEntry(id: authority.entry.id) == authority.entry
    }

    func configureMetadata(_ resolver: PairedTitleMetadataResolver,
                           for id: ProfileDirectory.ProfileID,
                           observation: ProfileDirectorySnapshot) async
        -> PairedTitleMetadataResolver.Scope? {
        guard case .valid(let directory) = observation.state,
              let entry = directory.liveEntry(id: id) else { return nil }
        return await configureMetadata(resolver, for: entry, observation: observation)
    }

    private func configureMetadata(_ resolver: PairedTitleMetadataResolver,
                                   for entry: ProfileDirectory.Entry,
                                   observation: ProfileDirectorySnapshot) async
        -> PairedTitleMetadataResolver.Scope? {
        let identity = "\(namespaceID):\(observation.generation ?? "-"):\(entry.id.rawValue)"
        let prior = resolver.currentScope()
        let scope: PairedTitleMetadataResolver.Scope
        if entry.role != .kid {
            scope = resolver.activateUnrestricted(identity: identity)
        } else {
            guard let approvals = await controlSync.authenticatedKidTitleApprovals(kid: entry.id.rawValue),
                  approvals.profileDirectory == observation else { return nil }
            let policy = PairedTitleMetadataResolver.Policy(
                maximumAge: entry.policy.maximumAge, unknownRatings: entry.policy.unknownRatings
            )
            scope = resolver.activateKid(identity: identity, policy: policy, approved: approvals.allowed)
        }
        // Only a changed profile/policy/approval scope revokes presentation and playback. An identical reached-head
        // pass retains titles admitted by fresh maturity evidence, avoiding redundant metadata and display I/O.
        if prior != scope { advanceMetadataAuthority() }
        return scope
    }

    func configureVisitorMetadata(
        _ resolver: PairedTitleMetadataResolver, owner: ProfileDirectory.Entry,
        generation: String?, visitorID: UUID
    ) -> PairedTitleMetadataResolver.Scope? {
        guard owner.role == .owner else { return nil }
        let identity = "\(namespaceID):\(generation ?? "-"):visitor:\(visitorID.uuidString.lowercased())"
        let prior = resolver.currentScope()
        let policy = PairedTitleMetadataResolver.Policy(
            maximumAge: owner.policy.maximumAge, unknownRatings: owner.policy.unknownRatings
        )
        let scope: PairedTitleMetadataResolver.Scope
        if policy.maximumAge == nil, policy.unknownRatings == .allow {
            scope = resolver.activateUnrestricted(identity: identity)
        } else {
            // A Visitor inherits the Owner policy but never inherits another profile's approvals, and (as on tvOS)
            // gets no Kid audience gate.
            scope = resolver.activateKid(identity: identity, policy: policy, approved: [], gatesAudience: false)
        }
        if prior != scope { advanceMetadataAuthority() }
        return scope
    }

    func advanceMetadataAuthority() {
        metadataAuthorityRevision &+= 1
        onMetadataAuthorityChanged?()
    }

    func authorizePresentation(
        _ resolver: PairedTitleMetadataResolver, library: LibraryModel
    ) -> LibraryModel.PresentationChange? {
        guard let authorization = resolver.presentationAuthorization() else { return nil }
        let change = library.authorizePresentation(authorization) { [savedPresentationWrites] in
            savedPresentationWrites.invalidate()
        }
        if change.changed, self.library === library {
            refreshRemotePresentation(after: change, in: library)
            if change.policyChanged {
                episodes?.invalidateMutationGeneration()
            } else {
                episodes?.invalidateMutationGeneration(for: change.changedTitles)
            }
        }
        return change
    }

    /// Remove unauthorized rich playback state in the same MainActor turn that installs the narrower authority. The
    /// subsequent activity sync can be held for seconds, so waiting for it would leave cards and ActivityKit stale.
    private func refreshRemotePresentation(
        after change: LibraryModel.PresentationChange, in library: LibraryModel
    ) {
        let priorActivity = remoteActivity
        let priorPlayback = remotePlayback
        let priorReported = reportedRemotePlayback
        if change.policyChanged {
            remoteActivity.removeAll { !library.permitsPresentation($0.identifier) }
        } else {
            remoteActivity.removeAll { change.revokedTitles.contains($0.identifier) }
        }
        let permits: (MediaIdentifier) -> Bool = change.policyChanged
            ? { library.permitsPresentation($0) }
            : { !change.revokedTitles.contains($0) }
        if activeProfile?.role == .visitor {
            jobDownloads = []
        } else {
            let allowUnmapped = activeProfile?.role != .kid
            jobDownloads.removeAll { download in
                guard let identifier = download.mediaIdentifier else { return !allowUnmapped }
                return !permits(identifier)
            }
        }
        if let playback = remotePlayback, !permits(playback.identifier) {
            transportConfirmation?.cancel()
            transportConfirmation = nil
            remotePlayback = nil
        }
        if let reported = reportedRemotePlayback, !permits(reported.identifier) {
            reportedRemotePlayback = nil
        }
        if priorActivity != remoteActivity || priorPlayback != remotePlayback || priorReported != reportedRemotePlayback {
            onRemotePlaybackAuthorityChanged?()
        }
    }

    private func preserveActiveProfile(onlyIfValidIn directory: ProfileDirectory,
                                       snapshot: ProfileDirectorySnapshot) {
        guard let authority = activeProfileAuthority else { return }
        guard snapshot.generation == authority.generation,
              directory.liveEntry(id: authority.entry.id) == authority.entry else {
            closeProfileActivity(using: snapshot)
            return
        }
    }

    private func invalidateActiveProfileIfUnproven() {
        guard profileRuntime != nil else { return }
        closeProfileActivity(using: nil, status: .unavailable)
    }

    func closeProfileActivity(using snapshot: ProfileDirectorySnapshot?,
                              status explicitStatus: Status? = nil) {
        // This also covers cached presentation, whose playback preferences intentionally remain nil.
        let retainedInterfaceLanguage: InterfaceLanguage? = if case .some(.updateRequired) = explicitStatus {
            presentationInterfaceLanguage
        } else {
            nil
        }
        savedPresentationWrites.invalidate()
        // Any explicit retirement is an authority decision even when the refusing pass could not return a profile
        // snapshot. In particular, a persisted 426 must not leave a receipt that republishes this profile at restart.
        if snapshot != nil || explicitStatus != nil { profileAuthoritySnapshots.clear() }
        cancelPlayDispatch()
        cachedProfileEpisodeOpening?.cancel()
        cachedProfileEpisodeOpening = nil
        livePlaybackSync?.cancel()
        livePlaybackSync = nil
        durableDownloadsRefreshTask?.cancel()
        durableDownloadsRefreshTask = nil
        pendingAddonApprovals = []
        installedAddons = []
        profileRuntime?.deactivate()
        profileRuntime = nil
        activeProfileAuthority = nil
        activeProfile = nil
        optimisticallyRestoredProfile = false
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
        trackerConnections = []
        canManageDevices = false
        if let snapshot, case .valid(let directory) = snapshot.state {
            profileChoices = presentedProfileChoices(in: directory)
        } else if snapshot != nil {
            profileChoices = []
        }
        if let explicitStatus {
            status = explicitStatus
        } else if let snapshot {
            switch snapshot.state {
            case .valid: status = .profileSelectionRequired
            case .invalid: status = .invalidProfileDirectory
            case .absent: status = .unavailable
            }
        } else {
            status = .unavailable
        }
    }

    func resetDownloadsForAuthority() {
        jobDownloads = []
    }

    /// The PIN and directory are accepted only as one fresh control-plane observation. Invalidation is synchronous,
    /// so a busy, cancelled, failed, or deactivated pass cannot leave the previous PIN usable.
    func ownerPINVerification(_ candidate: String) -> PairedHouseholdSettings.PINVerification {
        householdSettings.verifyOwnerPIN(candidate)
    }
}
// swiftlint:enable file_length
