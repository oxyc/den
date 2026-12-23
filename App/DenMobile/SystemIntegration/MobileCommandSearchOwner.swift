import DenKit
import DenLibraryClient
import Foundation

struct MobileCommandContext {
    let searchAuthority: MobileCommandSearchOwner.Authority
    let authorityIsCurrent: @MainActor () -> Bool
    let isCurrent: @MainActor () -> Bool

    @MainActor
    init(state: MobileAppState, session: PairedLibrarySession, library: LibraryModel) {
        let content = MobileContentContext(state: state, library: library)
        let metadataScope = session.metadataPresentationScope
        let metadataRevision = session.metadataAuthorityRevision
        let authority = MobileCommandSearchOwner.Authority(
            session: ObjectIdentifier(session), library: ObjectIdentifier(library),
            profilePolicy: metadataScope, policyRevision: metadataRevision,
            providerRevision: session.addonRevision,
            language: state.discoveryInterfaceLanguage
        )
        let authorityIsCurrent: @MainActor () -> Bool = { [state] in
            state.pairedLibrarySession === session && session.status == .ready
                && content.isCurrent(in: state, library: library)
                && session.metadataPresentationScope == metadataScope
                && session.metadataAuthorityRevision == metadataRevision
                && session.addonRevision == authority.providerRevision
                && state.discoveryInterfaceLanguage == authority.language
        }
        searchAuthority = authority
        self.authorityIsCurrent = authorityIsCurrent
        isCurrent = { !Task.isCancelled && authorityIsCurrent() }
    }
}

/// Successful command title answers are safe to reuse only inside one exact presentation authority. Empty and
/// failed answers remain retryable, while concurrent identical commands share the provider fan-out. The session's
/// synchronous authority hook revokes held work before profile, policy, provider or language replacement; the flight
/// id prevents a late cancellation-insensitive provider response from completing an A -> B -> A replacement.
@MainActor
final class MobileCommandSearchOwner {
    struct Authority: Hashable {
        let session: ObjectIdentifier
        let library: ObjectIdentifier
        let profilePolicy: String
        let policyRevision: Int
        let providerRevision: Int
        let language: InterfaceLanguage
    }

    private struct Key: Hashable {
        let authority: Authority
        let query: String
    }

    private struct Flight {
        let id: UUID
        let task: Task<[SearchItem]?, Never>
        var waiters: [UUID: CheckedContinuation<[SearchItem]?, Never>] = [:]
    }

    private var cached: [Key: [SearchItem]] = [:]
    private var cacheOrder: [Key] = []
    private var flights: [Key: Flight] = [:]
    private let capacity = 20

#if DEBUG
    var inFlightWaiterCount: Int { flights.values.reduce(0) { $0 + $1.waiters.count } }
    var flightDidComplete: (() async -> Void)?
#endif

    func results(
        for query: String, authority: Authority,
        authorityIsCurrent: @escaping @MainActor () -> Bool,
        operation: @escaping @MainActor () async throws -> [SearchItem]
    ) async -> [SearchItem]? {
        guard !Task.isCancelled, authorityIsCurrent() else { return nil }
        let key = Key(authority: authority, query: query)
        if let answer = cached[key] {
            touch(key)
            return answer
        }

        let waiter = UUID()
        if flights[key] == nil { start(key, authorityIsCurrent: authorityIsCurrent, operation: operation) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard var flight = flights[key] else {
                    continuation.resume(returning: nil)
                    return
                }
                flight.waiters[waiter] = continuation
                flights[key] = flight
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(waiter: waiter, for: key) }
        }
    }

    private func start(
        _ key: Key, authorityIsCurrent: @escaping @MainActor () -> Bool,
        operation: @escaping @MainActor () async throws -> [SearchItem]
    ) {
        let id = UUID()
        let task = Task<[SearchItem]?, Never> {
            do {
                try Task.checkCancellation()
                return try await operation()
            } catch {
                return nil
            }
        }
        flights[key] = Flight(id: id, task: task)
        Task { [weak self] in
            let answer = await task.value
            self?.finish(key, id: id, answer: answer, authorityIsCurrent: authorityIsCurrent)
#if DEBUG
            await self?.flightDidComplete?()
#endif
        }
    }

    private func finish(_ key: Key, id: UUID, answer: [SearchItem]?,
                        authorityIsCurrent: @MainActor () -> Bool) {
        guard let flight = flights[key], flight.id == id else { return }
        flights[key] = nil
        let accepted = authorityIsCurrent() ? answer : nil
        if let accepted, !accepted.isEmpty { store(accepted, for: key) }
        flight.waiters.values.forEach { $0.resume(returning: accepted) }
    }

    func invalidateAll() {
        let obsolete = Array(flights.values)
        flights = [:]
        cached = [:]
        cacheOrder = []
        for flight in obsolete {
            flight.task.cancel()
            flight.waiters.values.forEach { $0.resume(returning: nil) }
        }
    }

    private func cancel(waiter: UUID, for key: Key) {
        guard var flight = flights[key], let continuation = flight.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: nil)
        if flight.waiters.isEmpty {
            flights[key] = nil
            flight.task.cancel()
        } else {
            flights[key] = flight
        }
    }

    private func store(_ answer: [SearchItem], for key: Key) {
        if cached[key] == nil, cacheOrder.count >= capacity, let oldest = cacheOrder.first {
            cacheOrder.removeFirst()
            cached[oldest] = nil
        }
        cached[key] = answer
        touch(key)
    }

    private func touch(_ key: Key) {
        if let index = cacheOrder.firstIndex(of: key) { cacheOrder.remove(at: index) }
        cacheOrder.append(key)
    }
}
