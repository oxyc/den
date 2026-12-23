import DenKit
import DenLibraryClient
import Foundation

@MainActor
struct RecoveryCodeAdoptionOperation {
    enum Outcome: Equatable { case adopted, failed, abandoned }

    typealias Adopt = @Sendable (@escaping @Sendable (Data) async -> Bool) async -> Bool
    typealias Join = @MainActor @Sendable (LibraryJoinOperationOwner.Lease, Data) async -> Bool

    private let adopt: Adopt
    private let join: Join

    init(_ redemption: RecoveryCodeService.Redemption) {
        adopt = { action in await redemption.adopt(using: action) }
        join = { lease, key in await lease.sync.join(libraryKey: key) }
    }

    /// Test seam at the two existing suspension boundaries. Production and tests still execute the same authority
    /// fences and committed-link reconciliation below.
    init(adopt: @escaping Adopt, join: @escaping Join) {
        self.adopt = adopt
        self.join = join
    }

    func run(lease: LibraryJoinOperationOwner.Lease) async -> Outcome {
        guard lease.isCurrent else { return .abandoned }
        let join = join
        let adopted = await adopt { key in
            guard await MainActor.run(body: { lease.isCurrent }) else { return false }
            return await join(lease, key)
        }
        guard adopted else { return lease.isCurrent ? .failed : .abandoned }
        // The key move is durable. Finish only the initiating credentials even after presentation cancellation.
        await lease.reconcileCommittedLinks()
        return lease.isCurrent ? .adopted : .abandoned
    }
}

extension RecoveryCodeModel {
    /// §8 step 5: the key adopted — this TV's library moves into it as joining does — and step 6's notice.
    func adopt(_ redemption: RecoveryCodeService.Redemption, app: AppModel,
               lease: LibraryJoinOperationOwner.Lease) async {
        await adopt(RecoveryCodeAdoptionOperation(redemption), app: app, lease: lease)
    }

    /// Kept internal so held-boundary tests enter through the model's real publication path while substituting only
    /// the remote redemption and durable join calls.
    func adopt(_ operation: RecoveryCodeAdoptionOperation, app: AppModel,
               lease: LibraryJoinOperationOwner.Lease) async {
        guard lease.isCurrent else { return }
        redeeming = true
        redeemMessage = nil
        defer { if lease.isCurrent { redeeming = false } }
        let outcome = await operation.run(lease: lease)
        guard lease.isCurrent else { return }
        switch outcome {
        case .abandoned:
            return
        case .failed:
            redeemMessage = app.libraryFormat.joinBlocked
                ?? "Couldn't switch this TV to that library. Try again in a moment."
            return
        case .adopted:
            redeemMessage = "Your library is open. Your recovery code still works. If anyone else may have seen it, "
                + "make a new one here."
            await load(app)
        }
    }
}
