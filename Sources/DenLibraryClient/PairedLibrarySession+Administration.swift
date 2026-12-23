import CryptoKit
import DenKit
import Foundation
import Observation

extension PairedLibrarySession {
    /// Approve or decline only a currently published offer from this fresh household generation.
    @discardableResult
    public func approveAddon(_ id: String) async -> Bool {
        guard active, !libraryKeyRotationInProgress, status == .ready, canManageDevices,
              pendingAddonApprovals.contains(where: { $0.id == id }) else { return false }
        let expected = generation
        guard await householdSettings.approveAddon(id), current(expected) else { return false }
        await refreshAddonApprovals(expected: expected)
        return current(expected)
    }

    @discardableResult
    public func declineAddon(_ id: String) async -> Bool {
        guard active, !libraryKeyRotationInProgress, status == .ready, canManageDevices,
              pendingAddonApprovals.contains(where: { $0.id == id }) else { return false }
        let expected = generation
        guard await householdSettings.declineAddon(id), current(expected) else { return false }
        await refreshAddonApprovals(expected: expected)
        return current(expected)
    }

    @discardableResult
    public func revokeAddon(_ id: String) async -> Bool {
        guard active, !libraryKeyRotationInProgress, status == .ready, canManageDevices,
              installedAddons.contains(where: { $0.id == id }) else { return false }
        let expected = generation
        guard await householdSettings.revokeAddon(id), current(expected) else { return false }
        await refreshAddonApprovals(expected: expected)
        return current(expected)
    }

    /// Lists assistants from the active library's latest authenticated reached-head pass. Only Owner/legacy
    /// authority may administer them, and assistant credentials never cross this projection.
    public func assistantConnections() async -> [PairedAssistantConnection]? {
        guard active, !libraryKeyRotationInProgress, status == .ready, canManageDevices else { return nil }
        let expected = generation
        let expectedAuthority = activeProfileAuthority
        let expectedRuntime = profileRuntime
        let connections: AssistantConnections?
        if let expectedRuntime {
            connections = await expectedRuntime.assistantConnections()
        } else {
            connections = await activitySync.authenticatedAssistantConnections()
        }
        guard current(expected), status == .ready, canManageDevices,
              activeProfileAuthority == expectedAuthority, profileRuntime === expectedRuntime,
              let connections else { return nil }
        return PairedAssistantConnection.project(connections)
    }

    /// Revokes the opaque connection in the authoritative active library. The shared log performs the multi-row
    /// operation; this session only applies profile/generation fences and schedules convergence afterward.
    @discardableResult
    public func revokeAssistant(_ id: String) async -> Bool {
        guard active, !libraryKeyRotationInProgress, status == .ready, canManageDevices else { return false }
        let expected = generation
        let expectedAuthority = activeProfileAuthority
        let expectedRuntime = profileRuntime
        let revoked: Bool
        if let expectedRuntime {
            revoked = await expectedRuntime.revokeAssistantGrant(id)
        } else {
            revoked = await activitySync.revokeAssistantGrant(id)
        }
        guard revoked, current(expected), status == .ready, canManageDevices,
              activeProfileAuthority == expectedAuthority, profileRuntime === expectedRuntime else { return false }
        schedule(immediate: true)
        return true
    }

    /// Creates a persistent Kid through the same durable DenKit engine as tvOS. The raw profile key remains inside
    /// the engine/control log; mobile receives only the display-safe refreshed directory projection.
    public func createKidProfile(name: String, maximumAge: Int, ownerPIN: String) async
        -> ProfileAdministrationResult {
        guard active, !libraryKeyRotationInProgress, status == .ready,
              activeProfile?.role == .owner, canManageDevices else { return .unavailable }
        let expected = generation
        guard let coordinator = kidAdministrationCoordinator() else { return .unavailable }
        do {
            let created = try await coordinator.createKid(name: name, maximumAge: maximumAge, ownerPIN: ownerPIN)
            guard current(expected), activeProfile?.role == .owner else { return .unavailable }
            await synchronize()
            return current(expected) && profileChoices.contains(where: { $0.id == created.id && $0.role == .kid })
                ? .changed : .unavailable
        } catch KidProfileAdministrationCoordinator.AdministrationError.unauthorized {
            return .incorrectPIN
        } catch KidProfileAdministrationCoordinator.AdministrationError.pendingCreation(let name, let age) {
            return .pendingCreation(name: name, maximumAge: age)
        } catch KidProfileCreationEngine.CreationError.invalidInput {
            return .invalidInput
        } catch KidProfileCreationEngine.CreationError.operationBusy {
            return .operationBusy
        } catch KidProfileCreationEngine.CreationError.secureStorageFailed {
            return .secureStorageUnavailable
        } catch KidProfileCreationEngine.CreationError.corruptJournal {
            return .recoveryBlocked
        } catch KidProfileCreationEngine.CreationError.differentHousehold {
            return .differentHousehold
        } catch {
            return .unavailable
        }
    }

    public func discardSavedKidProfileAttempt(ownerPIN: String) async -> ProfileAdministrationResult {
        guard active, !libraryKeyRotationInProgress, status == .ready,
              activeProfile?.role == .owner, canManageDevices,
              let coordinator = kidAdministrationCoordinator() else { return .unavailable }
        do {
            try await coordinator.discardSavedKidAttempt(ownerPIN: ownerPIN)
            return .changed
        } catch KidProfileAdministrationCoordinator.AdministrationError.unauthorized {
            return .incorrectPIN
        } catch KidProfileCreationEngine.CreationError.operationBusy {
            return .operationBusy
        } catch KidProfileCreationEngine.CreationError.secureStorageFailed {
            return .secureStorageUnavailable
        } catch {
            return .unavailable
        }
    }

    /// Owner-authorized Kid policy edit. The coordinator and session both fence the exact active control generation;
    /// a late result after a profile switch is never reported as success.
    public func setKidProfilePolicy(
        _ id: ProfileDirectory.ProfileID,
        maximumAge: Int?,
        unknownRatings: ProfileDirectory.UnknownRatings,
        ownerPIN: String
    ) async -> ProfileAdministrationResult {
        guard active, !libraryKeyRotationInProgress, status == .ready,
              activeProfile?.role == .owner, canManageDevices,
              profileChoices.contains(where: { $0.id == id && $0.role == .kid }) else { return .unavailable }
        let expected = generation
        guard let coordinator = kidAdministrationCoordinator() else { return .unavailable }
        do {
            let outcome = try await coordinator.setKidPolicy(
                profile: id, maximumAge: maximumAge, unknownRatings: unknownRatings, ownerPIN: ownerPIN
            )
            guard current(expected), activeProfile?.role == .owner else { return .unavailable }
            await synchronize()
            return outcome == .changed ? .changed : .unchanged
        } catch KidProfileAdministrationCoordinator.AdministrationError.unauthorized {
            return .incorrectPIN
        } catch KidProfilePolicyEngine.PolicyError.invalidInput {
            return .invalidInput
        } catch {
            return .unavailable
        }
    }

    /// The active Kid's blocked title, approved with the Owner PIN: the same synced Owner approval Den Web and the TV
    /// write. On success the household log is read again, so the approval reaches this Kid's admission at once.
    public func approveKidTitle(
        _ title: MediaIdentifier, ownerPIN: String
    ) async -> KidProfileAdministrationCoordinator.TitleApprovalResult {
        guard let token = kidApprovalToken, let kid = activeProfile?.id,
              let householdGeneration = activeProfileAuthority?.generation else { return .failed("unavailable") }
        let coordinator: KidProfileAdministrationCoordinator
        do {
            coordinator = try KidProfileAdministrationCoordinator(
                http: administrationHTTP, edgeURL: administrationEdgeURL,
                householdKey: householdKey, secureStore: secureStore,
                authorize: { [weak self] requirement, pin in
                    guard requirement == .ownerPINForKid, let self, let pin, self.kidApprovalToken == token,
                          self.householdSettings.verifyOwnerPIN(pin) == .matches else { return nil }
                    return .init(token: token, householdGeneration: householdGeneration)
                },
                isCurrent: { [weak self] token in self?.kidApprovalToken == token },
                rememberUpdateRequired: { [weak self] minimum in
                    await self?.controlSync.rememberUpdateRequired(minimum)
                }
            )
        } catch {
            return .failed(String(describing: error))
        }
        let result = await coordinator.approveTitle(for: kid, title: title, ownerPIN: ownerPIN)
        if result == .approved { await synchronize() }
        return result
    }

    /// Whether a title the active Kid's policy withholds offers the Owner PIN (`approveKidTitle`): a Kid is active
    /// and the household has an Owner PIN, as in Den Web.
    public var canApproveKidTitles: Bool { kidApprovalToken != nil && householdSettings.hasOwnerPIN }

    private var kidApprovalToken: String? {
        guard active, status == .ready, !libraryKeyRotationInProgress, let activeProfile,
              activeProfile.role == .kid, let householdGeneration = activeProfileAuthority?.generation else {
            return nil
        }
        return "\(generation):\(householdGeneration):\(activeProfile.id.rawValue)"
    }

    /// Authenticates before staging a household server. Only Owner/legacy authority may change this shared
    /// capability, and the exact generation is checked again after every network/actor suspension.
    @discardableResult
    public func connectServer(kind: ConnectedServer.Kind, url: URL, username: String, secret: String) async
        -> ConnectionMutationResult {
        guard active, !libraryKeyRotationInProgress, status == .ready, canManageDevices,
              PairedServerSettings.acceptsCredentialTarget(url) else { return .unavailable }
        let expected = generation
        let connection: ConnectedServer
        do {
            switch kind {
            case .jellyfin:
                connection = try await serverConnector.connectJellyfin(
                    url: url, username: username, password: secret
                )
            case .plex:
                connection = try await serverConnector.connectPlex(url: url, token: secret)
            }
        } catch { return current(expected) ? .rejected : .unavailable }
        guard current(expected), status == .ready, canManageDevices else { return .unavailable }
        guard let receipt = await householdSettings.replaceServer(connection) else { return .unavailable }
        guard current(expected), status == .ready, canManageDevices else {
            await householdSettings.rollbackServer(receipt)
            return .unavailable
        }
        serverConnections = await householdSettings.serverSnapshot() ?? []
        schedule(immediate: true)
        return .changed
    }

    @discardableResult
    public func disconnectServer(_ kind: ConnectedServer.Kind) async -> Bool {
        guard active, !libraryKeyRotationInProgress, status == .ready, canManageDevices,
              serverConnections.contains(where: { $0.kind == kind }) else { return false }
        let expected = generation
        guard let receipt = await householdSettings.removeServer(kind) else { return false }
        guard current(expected), status == .ready, canManageDevices else {
            await householdSettings.rollbackServer(receipt)
            return false
        }
        serverConnections = await householdSettings.serverSnapshot() ?? []
        schedule(immediate: true)
        return true
    }

    /// Accepts only a token already produced by SIMKL's PIN flow, then proves it against SIMKL before the active
    /// profile's encrypted `keys.simkl` member is changed.
    @discardableResult
    public func connectSimkl(_ token: String, from expectedLibrary: LibraryModel) async
        -> ConnectionMutationResult {
        guard canManageTrackers, library === expectedLibrary,
              let settings = activePlaybackSettings, let simklClient else { return .unavailable }
        let operation = reserveSimklOperation()
        let expected = generation
        let authority = activeProfileAuthority
        return await connectSimkl(token, operation: SimklOperation(
            id: operation, generation: expected, library: expectedLibrary, authority: authority,
            settings: settings, client: simklClient
        ))
    }

    private func connectSimkl(_ token: String, operation: SimklOperation) async -> ConnectionMutationResult {
        guard currentSimklOperation(operation), activePlaybackSettings === operation.settings else {
            return .unavailable
        }
        do {
            _ = try await operation.client.accountID(token: token)
        } catch {
            return currentSimklOperation(operation) ? .rejected : .unavailable
        }
        guard currentSimklOperation(operation), activePlaybackSettings === operation.settings else {
            return .unavailable
        }
        guard let receipt = operation.settings.editSimklToken(token) else { return .unavailable }
#if DEBUG
        await afterSimklSettingsEditForTesting?()
#endif
        guard currentSimklOperation(operation), activePlaybackSettings === operation.settings else {
            operation.settings.rollbackTracker(receipt)
            return .unavailable
        }
        trackerConnections = operation.settings.trackerSnapshot() ?? []
        schedule(immediate: true)
        return .changed
    }

    public func beginSimklConnection(from expectedLibrary: LibraryModel) async -> PairedSimklChallenge? {
        guard canManageTrackers, library === expectedLibrary, simklClient != nil else { return nil }
        let operation = reserveSimklOperation()
        let expected = generation
        let authority = activeProfileAuthority
        guard let pin = try? await simklClient?.requestPin(),
              currentSimklOperation(
                  operation, expected: expected, library: expectedLibrary, authority: authority
              ) else { return nil }
        return PairedSimklChallenge(pin: pin, operation: operation)
    }

    /// Polls the PIN challenge and confines the resulting bearer token to the shared settings actor.
    public func completeSimklConnection(_ challenge: PairedSimklChallenge,
                                        from expectedLibrary: LibraryModel) async -> ConnectionMutationResult {
        guard canManageTrackers, library === expectedLibrary, let simklClient else { return .unavailable }
        let expected = generation
        let authority = activeProfileAuthority
        guard challenge.operation == simklOperationGeneration else { return .unavailable }
        var interval = challenge.interval
        while Date() < challenge.expiresAt {
            guard currentSimklOperation(
                challenge.operation, expected: expected, library: expectedLibrary, authority: authority
            ) else { return .unavailable }
            switch await simklClient.pollToken(userCode: challenge.userCode) {
            case .authorized(let token):
                guard currentSimklOperation(
                    challenge.operation, expected: expected, library: expectedLibrary, authority: authority
                ), let settings = activePlaybackSettings else { return .unavailable }
                return await connectSimkl(token, operation: SimklOperation(
                    id: challenge.operation, generation: expected, library: expectedLibrary,
                    authority: authority, settings: settings, client: simklClient
                ))
            case .pending: break
            case .slowDown: interval += 5
            case .failed: return .rejected
            }
            do { try await Task.sleep(for: .seconds(interval)) } catch { return .unavailable }
        }
        return .rejected
    }

    @discardableResult
    public func disconnectSimkl(from expectedLibrary: LibraryModel) async -> Bool {
        guard canManageTrackers, library === expectedLibrary,
              trackerConnections.contains(where: { $0.provider == .simkl }),
              let settings = activePlaybackSettings else { return false }
        let operation = reserveSimklOperation()
        let expected = generation
        let authority = activeProfileAuthority
        guard let receipt = settings.editSimklToken(nil) else { return false }
        guard currentSimklOperation(
            operation, expected: expected, library: expectedLibrary, authority: authority
        ),
              activePlaybackSettings === settings else {
            settings.rollbackTracker(receipt)
            return false
        }
        trackerConnections = settings.trackerSnapshot() ?? []
        schedule(immediate: true)
        return true
    }

    private func reserveSimklOperation() -> UInt64 {
        simklOperationGeneration &+= 1
        return simklOperationGeneration
    }

    private func currentSimklOperation(
        _ operation: UInt64, expected: UInt64, library expectedLibrary: LibraryModel,
        authority: ProfileAuthority?
    ) -> Bool {
        operation == simklOperationGeneration && current(expected) && library === expectedLibrary
            && activeProfileAuthority == authority
    }

    private func currentSimklOperation(_ operation: SimklOperation) -> Bool {
        currentSimklOperation(
            operation.id, expected: operation.generation, library: operation.library,
            authority: operation.authority
        )
    }

    /// Rename this installation's entry. This changes only the display heartbeat and schedules encrypted convergence.
    @discardableResult
    public func renameLocalDevice(_ name: String) async -> Bool {
        guard active, !libraryKeyRotationInProgress, status == .ready, canManageDevices else { return false }
        let changed = await householdSettings.renameDevice(name)
        guard active, canManageDevices, !Task.isCancelled else { return false }
        let snapshot = await householdSettings.deviceCapabilities()
        guard active, canManageDevices, !Task.isCancelled else { return false }
        devices = snapshot.devices
        playTargets = snapshot.playTargets
        if changed { schedule(immediate: true) }
        return changed
    }

    /// Remove another holder from the shared directory. This is not key revocation; an active holder can list itself
    /// again. The current installation cannot remove its own live heartbeat, matching Den on the web.
    @discardableResult
    public func removeDevice(_ id: String) async -> Bool {
        guard active, !libraryKeyRotationInProgress, status == .ready, canManageDevices, id != localDeviceID,
              devices.contains(where: { $0.id == id }) else { return false }
        let changed = await householdSettings.removeDevice(id)
        guard active, canManageDevices, !Task.isCancelled else { return false }
        let snapshot = await householdSettings.deviceCapabilities()
        guard active, canManageDevices, !Task.isCancelled else { return false }
        devices = snapshot.devices
        playTargets = snapshot.playTargets
        if playDispatchTargetID == id { cancelPlayDispatch(clearRemotePlayback: true) }
        if remotePlayback?.target.id == id { remotePlayback = nil }
        if changed { schedule(immediate: true) }
        return changed
    }

    private func kidAdministrationCoordinator() -> KidProfileAdministrationCoordinator? {
        do {
            return try KidProfileAdministrationCoordinator(
                http: administrationHTTP, edgeURL: administrationEdgeURL,
                householdKey: householdKey, secureStore: secureStore,
                authorize: { [weak self] _, pin in
                    guard let self, self.active, self.status == .ready, self.canManageDevices,
                          self.activeProfile?.role == .owner, let pin,
                          self.householdSettings.verifyOwnerPIN(pin) == .matches,
                          let householdGeneration = self.activeProfileAuthority?.generation else { return nil }
                    return .init(
                        token: "\(self.generation):\(householdGeneration):\(self.activeProfile?.id.rawValue ?? "")",
                        householdGeneration: householdGeneration
                    )
                },
                isCurrent: { [weak self] token in
                    guard let self else { return false }
                    return self.currentAuthorityToken == token
                },
                rememberUpdateRequired: { [weak self] minimum in
                    await self?.controlSync.rememberUpdateRequired(minimum)
                }
            )
        } catch { return nil }
    }
}
