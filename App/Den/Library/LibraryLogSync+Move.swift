import CryptoKit
import DenKit
import Foundation

/// Apple TV lifecycle/serialization adapter for the shared legacy household move coordinator.
extension LibraryLogSync {
    private func legacyMoveCoordinator() -> LegacyLibraryMoveCoordinator {
        let generation = compatibilityAuthorityGeneration
        return LegacyLibraryMoveCoordinator(
            http: http,
            edgeURL: DenEdge.baseURL(),
            deviceID: deviceID,
            localDeviceIDs: localDeviceIDs,
            scratchStateAvailable: statePath != nil,
            secure: secure,
            synchronize: { [weak self] in await self?.sync() },
            openCurrentLog: { [weak self] in await self?.openLog() },
            promotionOwner: { [secure] in
                guard case .value(let encoded) = secure.read(.libraryKey),
                      let raw = Data(base64Encoded: encoded), raw.count == 32 else { return nil }
                return (LibraryWire.Keys(libraryKey: SymmetricKey(data: raw)).id, String(generation))
            },
            rememberUpdateRequired: { [weak self] libraryID, authority, minimum in
                guard authority == String(generation) else { return }
                await self?.rememberUpdateRequired(minimum, for: libraryID, generation: generation)
            }
        )
    }

    /// A key reset or join is serialized with profile reset by the app shell. The crash journal and every remote
    /// pending/held decision are owned by `LegacyLibraryMoveCoordinator` and are therefore shared with mobile.
    func move(from old: String, to new: String, joining: Bool) async -> Bool {
        guard managesHouseholdKeyLifecycle, !isMoving else { return false }
        isMoving = true
        defer { isMoving = false }
        return await legacyMoveCoordinator().move(from: old, to: new, joining: joining)
    }

    func adoptHeld() async -> Bool {
        guard managesHouseholdKeyLifecycle, !isMoving else { return false }
        isMoving = true
        defer { isMoving = false }
        return await legacyMoveCoordinator().adoptLatestHeld() == .adopted
    }

    func settlePendingMove() async {
        guard managesHouseholdKeyLifecycle, !isMoving, LegacyLibraryMoveJournal(secure: secure).hasPending else { return }
        isMoving = true
        defer { isMoving = false }
        _ = await legacyMoveCoordinator().settlePending()
    }
}
