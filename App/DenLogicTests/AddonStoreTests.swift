import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("AddonStore — Keychain storage and phone-offered approval")
struct AddonStoreTests {
    private let one = URL(string: "https://one.example/manifest.json")!
    private let two = URL(string: "https://two.example/manifest.json")!
    private func defaults() -> UserDefaults { UserDefaults(suiteName: "addons-\(UUID())")! }

    @Test("the old UserDefaults list moves into the Keychain once, and the old copy goes")
    func test_migratesFromDefaults() {
        let defaults = defaults()
        defaults.set([one.absoluteString], forKey: "den.addonManifestURLs")
        let secure = InMemorySecureStore()
        #expect(AddonStore(defaults: defaults, secure: secure).manifestURLs == [one])
        #expect(defaults.stringArray(forKey: "den.addonManifestURLs") == nil)
        #expect(AddonStore(defaults: defaults, secure: secure).manifestURLs == [one], "read back from the Keychain")
    }

    @Test("an offer waits for approval; approving installs, declining is remembered")
    func test_offerApproveDecline() {
        let secure = InMemorySecureStore()
        let store = AddonStore(defaults: defaults(), secure: secure)
        #expect(store.offer(one))
        #expect(store.offer(two))
        #expect(store.manifestURLs.isEmpty)
        store.approve(one)
        #expect(store.manifestURLs == [one])
        store.decline(two)
        #expect(store.pending.isEmpty)
        #expect(!store.offer(two), "a declined addon isn't offered again")
        let reopened = AddonStore(defaults: defaults(), secure: secure)
        #expect(reopened.manifestURLs == [one])
        #expect(!reopened.offer(two), "the decline survives a relaunch")
    }

    @Test("the library log offers an addon even after a decline, and withdraws installed or waiting ones")
    func test_logOffersAndWithdraws() {
        let store = AddonStore(defaults: defaults(), secure: InMemorySecureStore())
        var saves = 0
        store.onSaved = { saves += 1 }
        store.offer(two)
        store.decline(two)
        store.offerFromLog(two)
        #expect(store.pending == [two], "added again elsewhere: a new ask")
        store.add(one)
        store.offerFromLog(one)
        #expect(store.pending == [two], "an installed addon isn't offered")
        #expect(store.wanted == [one, two])
        store.withdraw(one)
        store.withdraw(two)
        #expect(store.wanted.isEmpty)
        #expect(saves == 6, "every change is saved, so the log hears of it")
    }

    @Test("a public http addon is never installed or offered")
    func test_rejectsInsecureURLs() {
        let store = AddonStore(defaults: defaults(), secure: InMemorySecureStore())
        let insecure = URL(string: "http://addon.example/manifest.json")!
        store.add(insecure)
        #expect(!store.offer(insecure))
        store.replaceAll([insecure, one])
        #expect(store.manifestURLs == [one])
    }
}
