import Foundation

/// Releases this device turned out to decode in SOFTWARE, remembered so the next encounter is marked
/// before playing rather than discovered during it.
///
/// The addon's codec tag is the only signal available up front, and it is often absent: a release that
/// cost the viewer the scrubber, the duration and the whole transport reported nothing at all, so nothing
/// could warn them. The engine, by contrast, states it plainly (`decoding via SOFTWARE`) — one play is
/// enough to know, and that verdict needs no cooperation from the addon.
///
/// Keyed by `DeadStreamStore.identity`, so a debrid URL whose token rotates on every resolve still
/// matches. Bounded, and cheap to be wrong about: the mark only re-orders and annotates, never filters.
public enum SoftwareDecodeStore {
    private static let key = "den.softwareDecoded"
    /// Plenty for a library's worth of awkward releases without growing defaults unbounded.
    private static let cap = 300

    public static func identities(_ defaults: UserDefaults = .standard) -> Set<String> {
        Set(defaults.stringArray(forKey: key) ?? [])
    }

    public static func contains(_ identity: String, defaults: UserDefaults = .standard) -> Bool {
        identities(defaults).contains(identity.lowercased())
    }

    /// Record a release as software-decoded. Idempotent; oldest entries fall off the end.
    public static func remember(_ identity: String, defaults: UserDefaults = .standard) {
        let value = identity.lowercased()
        guard !value.isEmpty else { return }
        var list = defaults.stringArray(forKey: key) ?? []
        guard !list.contains(value) else { return }
        list.append(value)
        if list.count > cap { list.removeFirst(list.count - cap) }
        defaults.set(list, forKey: key)
        DenLog.shared.info(.player, "remembered a software-decoded release — it will be demoted next time")
    }
}
