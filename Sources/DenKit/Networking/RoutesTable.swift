import Foundation

/// den-edge's routes table (den-spec wire/routes-v1.md): for each of the deployment's services, every
/// address a client may try, in order — LAN, tailnet, public. `OriginRoutes` sends each request to the entry that
/// won for its service.
public struct RoutesTable: Codable, Equatable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public let url: String
        /// A public name behind Cloudflare Access: the service token goes here and nowhere else.
        public let access: Bool

        public init(url: String, access: Bool = false) {
            self.url = url
            self.access = access
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            url = try container.decode(String.self, forKey: .url)
            access = try container.decodeIfPresent(Bool.self, forKey: .access) ?? false
        }

        /// Plain http: unauthenticated, so used only after the home check (§3).
        public var isPlain: Bool { url.lowercased().hasPrefix("http://") }

        /// Its origin as `OriginRoutes.origin(of:)` writes one, and the path after it without a trailing slash.
        var parts: (origin: String, path: String)? {
            guard let parsed = URL(string: url), let origin = OriginRoutes.origin(of: parsed) else { return nil }
            var path = parsed.path(percentEncoded: true)
            while path.hasSuffix("/") { path.removeLast() }
            return (origin, path)
        }
    }

    /// Where a URL sits in the table: the service, the entry it starts with, and the rest of it.
    public struct Placement: Equatable, Sendable {
        public let service: String
        public let entry: Entry
        public let rest: String
    }

    public let services: [String: [Entry]]

    public init(services: [String: [Entry]]) {
        self.services = services
    }

    /// `GET /routes`'s body; nil when it isn't a v1 table.
    public static func decode(_ data: Data) -> RoutesTable? {
        struct Wire: Decodable {
            let v: Int
            let addons: [String: [Entry]]
        }
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data), wire.v == 1 else { return nil }
        return RoutesTable(services: wire.addons)
    }

    /// Where `url` sits (§4): each service with an entry it starts with, and the rest of it — the install's config,
    /// the route, the query — which goes after whichever entry wins. Only the longest matching entries count, so a
    /// request under the tailnet's `/scout` is scout's, not den-edge's at the root of the same origin.
    public func place(_ url: URL) -> [Placement] {
        guard let origin = OriginRoutes.origin(of: url) else { return [] }
        let path = url.path(percentEncoded: true)
        let query = url.query(percentEncoded: true).map { "?\($0)" } ?? ""
        var found: [(length: Int, placement: Placement)] = []
        for (service, entries) in services {
            for entry in entries {
                guard let parts = entry.parts, parts.origin == origin,
                      parts.path.isEmpty || path == parts.path || path.hasPrefix(parts.path + "/") else { continue }
                let rest = String(path.dropFirst(parts.path.count)) + query
                found.append((parts.path.count, Placement(service: service, entry: entry, rest: rest)))
                break
            }
        }
        let longest = found.map(\.length).max()
        return found.filter { $0.length == longest }.map(\.placement)
    }

    /// `url` at the entry that won for its service, and that entry. Nil when it isn't in the table, when a service
    /// it sits on has no winner, or when it sits on two services whose winners differ: scout and its play tickets
    /// share the LAN address, and a ticket must never go to scout's name behind Access, whose token would follow
    /// the ticket's redirect to the debrid.
    public func target(for url: URL, winners: [String: Entry]) -> (url: URL, entry: Entry)? {
        let placements = place(url)
        var targets = Set<String>()
        var entry: Entry?
        for placement in placements {
            guard let winner = winners[placement.service] else { return nil }
            targets.insert(winner.url + placement.rest)
            entry = winner
        }
        guard targets.count == 1, let target = targets.first, let url = URL(string: target), let entry else { return nil }
        return (url, entry)
    }
}
