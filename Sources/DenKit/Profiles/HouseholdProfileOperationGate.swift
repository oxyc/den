import Foundation

/// Serializes household-key lifecycle work with profile creation in this process. Both operations can replace the
/// household identity or mint a profile key, so letting them overlap can strand the only durable recovery journal.
public enum HouseholdProfileOperationGate {
    public struct Claim: Sendable {
        fileprivate let scope: String
        fileprivate let token: UUID
    }

    public static func claim(householdID _: String, secureStore: any SecureStore) async -> Claim? {
        // Key reset changes the household ID before its final verification/cleanup. Installation scope keeps a
        // replacement session that already sees the successor key from starting Kid work before reset returns.
        return await claim(scope: secureStore.coordinationNamespace)
    }

    static func claim(scope: String) async -> Claim? {
        guard let token = await Registry.shared.claim(scope) else { return nil }
        return Claim(scope: scope, token: token)
    }

    public static func release(_ claim: Claim) async {
        await Registry.shared.release(claim.scope, token: claim.token)
    }

    private actor Registry {
        static let shared = Registry()
        private var claims: [String: UUID] = [:]

        func claim(_ scope: String) -> UUID? {
            guard claims[scope] == nil else { return nil }
            let token = UUID()
            claims[scope] = token
            return token
        }

        func release(_ scope: String, token: UUID) {
            if claims[scope] == token { claims[scope] = nil }
        }
    }
}
