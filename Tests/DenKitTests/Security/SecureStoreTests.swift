import Testing
@testable import DenKit

@Suite("SecureStore")
struct SecureStoreTests {
    @Test("set then read round-trips")
    func test_secure_roundTrip() {
        let store = InMemorySecureStore()
        store.set("tmdb-123", for: .tmdbAPIKey)
        #expect(store.string(for: .tmdbAPIKey) == "tmdb-123")
        #expect(store.hasValue(for: .tmdbAPIKey))
    }

    @Test("missing key is nil, not an error")
    func test_secure_missing() {
        let store = InMemorySecureStore()
        #expect(store.string(for: .simklAccessToken) == nil)
        #expect(store.hasValue(for: .simklAccessToken) == false)
    }

    @Test("nil value deletes the item")
    func test_secure_delete() {
        let store = InMemorySecureStore([.omdbAPIKey: "omdb"])
        #expect(store.string(for: .omdbAPIKey) == "omdb")
        store.set(nil, for: .omdbAPIKey)
        #expect(store.string(for: .omdbAPIKey) == nil)
    }

    @Test("overwrite replaces the value")
    func test_secure_overwrite() {
        let store = InMemorySecureStore()
        store.set("a", for: .jellyfinToken)
        store.set("b", for: .jellyfinToken)
        #expect(store.string(for: .jellyfinToken) == "b")
    }

    @Test("conditional deletion never removes a replacement value")
    func conditionalDelete() {
        let store = InMemorySecureStore([.kidProfileCreationJournal: "new"])
        #expect(store.remove(replacing: "old", for: .kidProfileCreationJournal) == .mismatch)
        #expect(store.read(.kidProfileCreationJournal) == .value("new"))
        #expect(store.remove(replacing: "new", for: .kidProfileCreationJournal) == .removed)
        #expect(store.read(.kidProfileCreationJournal) == .missing)
    }

    @Test("removeAll clears everything")
    func test_secure_removeAll() {
        let store = InMemorySecureStore([.tmdbAPIKey: "x", .plexToken: "y"])
        store.removeAll()
        #expect(store.string(for: .tmdbAPIKey) == nil)
        #expect(store.string(for: .plexToken) == nil)
    }

    @Test("seed initializes values")
    func test_secure_seed() {
        let store = InMemorySecureStore([.jellyfinToken: "jf"])
        #expect(store.string(for: .jellyfinToken) == "jf")
    }
}
