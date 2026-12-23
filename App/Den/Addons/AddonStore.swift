import DenKit
import Foundation
import Observation

/// Holds the user's addon manifest URLs. Den ships ZERO addons; this is empty until the user adds one
/// (PluginsView). An install URL is a credential — it can carry a debrid token or an API key — so the list
/// lives in the Keychain (iCloud-synchronized, so it follows the user's Apple TVs), not in UserDefaults.
///
/// Every addon is just a manifest URL: the app is a neutral client and doesn't know or care what a
/// given addon does or how its URL is configured — that all lives in the addon itself.
///
/// An addon another device offers — an inbox push, or a new entry in the library log's `plugins` — waits
/// for approval on this TV instead of installing itself: whoever holds a link could otherwise add a plugin
/// that sees every title browsed and supplies the stream and subtitle URLs that play.
@MainActor
@Observable
final class AddonStore {
    private(set) var manifestURLs: [URL]
    /// Offered from a linked phone, awaiting approval here. Nothing queries these until approved.
    private(set) var pending: [URL]
    /// Offered and declined. Remembered so a phone repeating an inbox offer doesn't keep asking.
    private var declined: Set<URL>
    private let secure: any SecureStore
    /// Set when the Keychain couldn't be read at launch. The list then came from the old UserDefaults copy,
    /// and writing it back would overwrite the real list with that copy — so changes stay in memory.
    private let keychainUnreadable: Bool

    /// The list's pre-Keychain home, read once to migrate.
    private static let legacyKey = "den.addonManifestURLs"

    /// Fired after the installed list actually changes (add / remove / replaceAll / a shared removal), so
    /// the app can drop caches keyed on the old set (e.g. stream-availability verdicts computed against a
    /// since-swapped addon). Set by `AppModel`.
    var onChange: (() -> Void)?
    /// Dataset selection is rebuilt independently from stream/cache invalidation. Kept separate so the existing
    /// cache callback can retain its synchronous ownership while `AppModel` installs this after initialization.
    var onDatasetMembershipChange: (() -> Void)?
    /// Fired after any list is saved — installed, pending or declined — so the library log can share it.
    var onSaved: (() -> Void)?

    /// Installed or waiting for approval: what this TV reports to the library log as wanted.
    var wanted: [URL] { manifestURLs + pending }
    /// False when the Keychain couldn't be read at launch: the list in hand is a stale copy, not to be shared.
    var isReadable: Bool { !keychainUnreadable }

    init(defaults: UserDefaults = .standard, secure: any SecureStore = InMemorySecureStore()) {
        self.secure = secure
        let installed = Self.load(.addonManifestURLs, from: secure, migrating: defaults)
        manifestURLs = installed.urls
        keychainUnreadable = installed.unreadable
        pending = Self.load(.pendingAddonURLs, from: secure).urls
        declined = Set(Self.load(.declinedAddonURLs, from: secure).urls)
    }

    /// Install directly: the viewer added it on this TV (manual entry, a config restore, or an approval).
    func add(_ url: URL) {
        guard AddonClient.acceptsAddonURL(url), !manifestURLs.contains(url) else { return }
        manifestURLs.append(url)
        pending.removeAll { $0 == url }
        declined.remove(url)
        persist()
        onChange?()
        onDatasetMembershipChange?()
    }

    func remove(_ url: URL) {
        let before = manifestURLs.count
        manifestURLs.removeAll { $0 == url }
        guard manifestURLs.count != before else { return }
        persist()
        onChange?()
        onDatasetMembershipChange?()
    }

    /// A linked phone offers this addon. Returns whether it is newly waiting for approval.
    @discardableResult
    func offer(_ url: URL) -> Bool {
        guard isOfferable(url), !pending.contains(url) else { return false }
        pending.append(url)
        persist()
        return true
    }

    func approve(_ url: URL) {
        guard pending.contains(url) else { return }
        add(url)
    }

    func decline(_ url: URL) {
        guard pending.contains(url) else { return }
        pending.removeAll { $0 == url }
        declined.insert(url)
        persist()
    }

    /// Another device added this addon to the library log. It waits for approval, even if declined here
    /// before: the log only carries it again when someone added it again.
    func offerFromLog(_ url: URL) {
        let wasDeclined = declined.remove(url) != nil
        if !offer(url), wasDeclined { persist() }
    }

    /// Another device removed this addon: it goes, installed or waiting.
    func withdraw(_ url: URL) {
        let installed = manifestURLs.contains(url)
        guard installed || pending.contains(url) else { return }
        manifestURLs.removeAll { $0 == url }
        pending.removeAll { $0 == url }
        persist()
        if installed {
            onChange?()
            onDatasetMembershipChange?()
        }
    }

    /// Replace the whole list — a config-sync Restore mirrors the backup (replace, not merge), so a
    /// plugin removed on another TV also disappears here. Order-preserving dedup. The restore itself is
    /// confirmed on screen, so this installs directly.
    func replaceAll(_ urls: [URL]) {
        var seen = Set<URL>()
        let next = urls.filter { AddonClient.acceptsAddonURL($0) && seen.insert($0).inserted }
        guard next != manifestURLs else { return }
        manifestURLs = next
        persist()
        onChange?()
        onDatasetMembershipChange?()
    }

    private func isOfferable(_ url: URL) -> Bool {
        AddonClient.acceptsAddonURL(url) && !manifestURLs.contains(url) && !declined.contains(url)
    }

    private func persist() {
        guard !keychainUnreadable else {
            DenLog.shared.error(.addon, "addon list changed but the Keychain was unreadable at launch — "
                                + "keeping the change for this session only")
            return
        }
        write(manifestURLs, .addonManifestURLs)
        write(pending, .pendingAddonURLs)
        write(Array(declined), .declinedAddonURLs)
        onSaved?()
    }

    private func write(_ urls: [URL], _ key: SecretKey) {
        do {
            let json = String(decoding: try JSONEncoder().encode(urls.map(\.absoluteString)), as: UTF8.self)
            if !secure.set(json, for: key) { DenLog.shared.error(.addon, "addon list write to the Keychain failed") }
        } catch {
            DenLog.shared.error(.addon, "addon list couldn't be encoded: \(error)")
        }
    }

    /// Read a list from the Keychain. The installed list migrates from UserDefaults on first run, and the
    /// old copy is removed once the Keychain holds it.
    private static func load(_ key: SecretKey, from secure: any SecureStore,
                             migrating defaults: UserDefaults? = nil) -> (urls: [URL], unreadable: Bool) {
        switch secure.read(key) {
        case .value(let json):
            do {
                let strings = try JSONDecoder().decode([String].self, from: Data(json.utf8))
                return (strings.compactMap(URL.init(string:)), false)
            } catch {
                DenLog.shared.error(.addon, "stored \(key.rawValue) doesn't decode: \(error)")
                return ([], true)   // don't overwrite what we couldn't read
            }
        case .missing:
            guard let legacy = defaults?.stringArray(forKey: legacyKey) else { return ([], false) }
            let urls = legacy.compactMap(URL.init(string:))
            do {
                let json = String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
                if secure.set(json, for: key) { defaults?.removeObject(forKey: legacyKey) }
            } catch {
                DenLog.shared.error(.addon, "addon list migration couldn't be encoded: \(error)")
            }
            return (urls, false)
        case .failed:
            DenLog.shared.error(.addon, "\(key.rawValue) unreadable from the Keychain")
            return ((defaults?.stringArray(forKey: legacyKey) ?? []).compactMap(URL.init(string:)), true)
        }
    }
}
