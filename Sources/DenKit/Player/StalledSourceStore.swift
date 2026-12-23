import Foundation

/// Releases that started and then never played — remembered, so the list stops offering them first.
///
/// A file can be intact enough to resolve, report a duration and stream at 48 Mbps, and still never
/// produce a picture. Nothing before this noticed: it isn't dead (the URL answers), it isn't a runt (the
/// size is right), it isn't software-decoded (the codec is fine), so it kept ranking first and kept being
/// the release the viewer landed on. Playing it once is the only way to find out, so the answer is to
/// remember having found out.
///
/// Distinct from `DeadStreamStore` on purpose. A dead link is a fact about the LINK and is filtered; this
/// is a fact about the FILE, it only demotes, and it expires — a stall can be a bad evening rather than a
/// bad file, and a release wrongly condemned forever is worse than one tried twice.
public enum StalledSourceStore {
    private static let key = "den.stalledSources"
    private static let cap = 200
    /// Long enough to outlast the evening, short enough that a release blamed for a network problem gets
    /// another chance within the week.
    private static let ttl: TimeInterval = 7 * 86_400

    private struct Entry: Codable {
        let identity: String
        let at: Date
    }

    public static func remember(_ identity: String, now: Date = Date(), defaults: UserDefaults = .standard) {
        let id = identity.lowercased()
        guard !id.isEmpty else { return }
        var entries = load(defaults).filter { $0.identity != id }
        entries.append(Entry(identity: id, at: now))
        if entries.count > cap { entries.removeFirst(entries.count - cap) }
        save(entries, defaults)
        DenLog.shared.info(.player, "remembered a source that never played — it will rank lower next time")
    }

    public static func identities(now: Date = Date(), defaults: UserDefaults = .standard) -> Set<String> {
        Set(load(defaults).filter { now.timeIntervalSince($0.at) < ttl }.map(\.identity))
    }

    public static func contains(_ identity: String, now: Date = Date(), defaults: UserDefaults = .standard) -> Bool {
        identities(now: now, defaults: defaults).contains(identity.lowercased())
    }

    /// Forget a release that DID play. A source that works now is not a source to keep punishing — and
    /// this is the only way a wrong mark gets cleared before it expires.
    public static func forget(_ identity: String, defaults: UserDefaults = .standard) {
        let id = identity.lowercased()
        let entries = load(defaults)
        guard entries.contains(where: { $0.identity == id }) else { return }
        save(entries.filter { $0.identity != id }, defaults)
    }

    private static func load(_ defaults: UserDefaults) -> [Entry] {
        defaults.decodeQuarantining([Entry].self, forKey: key) ?? []
    }

    private static func save(_ entries: [Entry], _ defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
    }
}
