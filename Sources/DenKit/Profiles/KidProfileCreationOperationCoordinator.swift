import Foundation

/// One process-wide single flight owns Kid-creation remote effects for a household. Engine actors protect only one
/// instance; tvOS/iOS can construct replacement coordinators while the first is suspended in network I/O.
actor KidProfileCreationOperationCoordinator {
    struct Request: Equatable, Sendable {
        let name: String
        let avatar: String?
        let maximumAge: Int
        let generation: String?
    }

    private struct Flight {
        let id: UUID
        let request: Request?
        let task: Task<ProfileDirectory.Entry?, any Error>
    }

    static let shared = KidProfileCreationOperationCoordinator()
    private var flights: [String: Flight] = [:]

    func create(flightScope: String, gateScope: String, request: Request,
                operation: @escaping @Sendable () async throws -> ProfileDirectory.Entry)
        async throws -> ProfileDirectory.Entry {
        if let flight = flights[flightScope] {
            guard flight.request == request, let entry = try await flight.task.value else {
                throw KidProfileCreationEngine.CreationError.operationBusy
            }
            return entry
        }
        let flight = start(householdID: flightScope, request: request) {
            guard let claim = await HouseholdProfileOperationGate.claim(scope: gateScope) else {
                throw KidProfileCreationEngine.CreationError.operationBusy
            }
            do {
                let result = try await operation()
                await HouseholdProfileOperationGate.release(claim)
                return result
            } catch {
                await HouseholdProfileOperationGate.release(claim)
                throw error
            }
        }
        guard let entry = try await settle(flight, householdID: flightScope) else {
            throw KidProfileCreationEngine.CreationError.corruptJournal
        }
        return entry
    }

    func resume(flightScope: String, gateScope: String,
                operation: @escaping @Sendable () async throws -> ProfileDirectory.Entry?)
        async throws -> ProfileDirectory.Entry? {
        if let flight = flights[flightScope] { return try await flight.task.value }
        let flight = start(householdID: flightScope, request: nil) {
            guard let claim = await HouseholdProfileOperationGate.claim(scope: gateScope) else {
                throw KidProfileCreationEngine.CreationError.operationBusy
            }
            do {
                let result = try await operation()
                await HouseholdProfileOperationGate.release(claim)
                return result
            } catch {
                await HouseholdProfileOperationGate.release(claim)
                throw error
            }
        }
        return try await settle(flight, householdID: flightScope)
    }

    private func start(householdID: String, request: Request?,
                       operation: @escaping @Sendable () async throws -> ProfileDirectory.Entry?) -> Flight {
        let flight = Flight(id: UUID(), request: request, task: Task { try await operation() })
        flights[householdID] = flight
        return flight
    }

    private func settle(_ flight: Flight, householdID: String) async throws -> ProfileDirectory.Entry? {
        do {
            let result = try await flight.task.value
            if flights[householdID]?.id == flight.id { flights[householdID] = nil }
            return result
        } catch {
            if flights[householdID]?.id == flight.id { flights[householdID] = nil }
            throw error
        }
    }
}
