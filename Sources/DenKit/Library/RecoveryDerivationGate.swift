/// One process-wide lane for recovery-code Argon2. Every waiter observes the same completion signal and competes
/// for the next lease after it finishes, so there is no per-request continuation queue to grow while a 64 MiB
/// worker is running. Cancellation ends a waiter without disturbing the worker that still owns the lease.
actor RecoveryDerivationGate {
    struct Lease: Sendable { fileprivate let id: UInt64 }

    private struct Flight: Sendable {
        let id: UInt64
        let finished: AsyncStream<Void>
        let finish: AsyncStream<Void>.Continuation
    }

    static let shared = RecoveryDerivationGate()
    private var nextID: UInt64 = 0
    private var flight: Flight?

    func acquire() async throws -> Lease {
        while true {
            try Task.checkCancellation()
            if let flight {
                for await _ in flight.finished {}
                continue
            }
            nextID &+= 1
            let (finished, finish) = AsyncStream<Void>.makeStream()
            flight = Flight(id: nextID, finished: finished, finish: finish)
            return Lease(id: nextID)
        }
    }

    func release(_ lease: Lease) {
        guard flight?.id == lease.id else { return }
        let finish = flight?.finish
        flight = nil
        finish?.finish()
    }
}
