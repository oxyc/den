import DenKit
import Foundation

/// Display-safe assistant authority projected from the active encrypted library.
///
/// Drop-box keys and other assistant credentials never enter this value. `id` is the opaque grant identifier needed
/// to revoke the same connection through ``PairedLibrarySession``.
public struct PairedAssistantConnection: Identifiable, Sendable, Equatable {
    public enum Capability: String, CaseIterable, Hashable, Sendable {
        case changeLibrary
        case readLibrary
        case playOnTV
    }

    public let id: String
    public let client: String?
    public let capabilities: Set<Capability>
    public let states: [AssistantGrant.State]
    public let capabilityStates: [Capability: AssistantGrant.State]

    public var isRevocable: Bool { states.contains { $0 != .revoked } }

    public init(id: String, client: String?, capabilities: Set<Capability>,
                states: [AssistantGrant.State], capabilityStates: [Capability: AssistantGrant.State] = [:]) {
        self.id = id
        self.client = client
        self.capabilities = capabilities
        self.states = states
        self.capabilityStates = capabilityStates
    }

    public func state(for capability: Capability) -> AssistantGrant.State? { capabilityStates[capability] }

    public static func project(_ connections: AssistantConnections) -> [Self] {
        let ids = Set(connections.grants.map(\.grant) + connections.reads.map(\.grant)
                      + connections.plays.map(\.grant)).sorted()
        return ids.map { id in
            let grant = connections.grants.first { $0.grant == id }
            let read = connections.reads.first { $0.grant == id }
            let play = connections.plays.first { $0.grant == id }
            var capabilities = Set<Capability>()
            var states: [AssistantGrant.State] = []
            var capabilityStates: [Capability: AssistantGrant.State] = [:]
            if let grant {
                capabilities.insert(.changeLibrary)
                capabilityStates[.changeLibrary] = grant.state
                if !states.contains(grant.state) { states.append(grant.state) }
            }
            if let read {
                capabilities.insert(.readLibrary)
                capabilityStates[.readLibrary] = read.state
                if !states.contains(read.state) { states.append(read.state) }
            }
            if let play {
                capabilities.insert(.playOnTV)
                capabilityStates[.playOnTV] = play.state
                if !states.contains(play.state) { states.append(play.state) }
            }
            return Self(id: id, client: grant?.client ?? read?.client ?? play?.client,
                        capabilities: capabilities, states: states, capabilityStates: capabilityStates)
        }
    }
}
