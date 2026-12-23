import DenKit
import Foundation
import Synchronization

/// Where the active dataset addon lives, `Mutex`-guarded so the off-actor search closures read it directly
/// on any thread.
///
/// It used to hold the synced indexes themselves — ~46 MB of labels and vectors. Nothing on the device
/// carries a corpus any more, so what is left is three origins: one for `/embed`, one for `/recommend`,
/// one for the `/index/…` questions. They are written off-actor by the descriptor fetch and read back on
/// the main actor, which is why they need the lock at all.
final class FeatureIndexHolder: Sendable {
    /// Everything the holder guards, in one lock.
    private struct State {
        var base: URL?
        var recommendBase: URL?
        var indexBase: URL?
        var revision: UInt64 = 0
    }
    private let mutex = Mutex<State>(State())
    /// The semantic-search `/embed` origin — set only when the active dataset addon declares `embed`
    /// (ADDON-03); nil ⇒ the semantic closure never POSTs `/embed`.
    func setBase(_ base: URL?) { mutex.withLock { $0.base = base } }
    func embedBase() -> URL? { mutex.withLock { $0.base } }
    /// The shared billboard origin — set only when the active dataset addon declares index queries; nil ⇒ the
    /// billboards draw from their rows.
    func setRecommendBase(_ base: URL?) { mutex.withLock { $0.recommendBase = base } }
    func recommendBase() -> URL? { mutex.withLock { $0.recommendBase } }
    /// The `/index/…` origin — the corpus questions (rows, taxonomy, labels), set only when the active
    /// dataset addon declares index queries. Written off-actor by the descriptor fetch and read back on the
    /// main actor to build `AtlasIndex`, the same way `recommendBase` travels.
    func setIndexBase(_ base: URL?) { mutex.withLock { $0.indexBase = base } }
    func indexBase() -> URL? { mutex.withLock { $0.indexBase } }

    /// Start one provider selection. Clearing all three bases in the same lock immediately withdraws the previous
    /// provider while its replacement's manifest/descriptor is being validated; the revision fences older loaders.
    func beginSelection() -> UInt64 {
        mutex.withLock { state in
            state.revision &+= 1
            state.base = nil
            state.recommendBase = nil
            state.indexBase = nil
            return state.revision
        }
    }

    /// Atomically publish the provider chosen by `selection`, unless a newer add-on/config change superseded it.
    @discardableResult
    func publish(selection: UInt64, embedBase: URL?, recommendBase: URL?, indexBase: URL?) -> Bool {
        mutex.withLock { state in
            guard state.revision == selection else { return false }
            state.base = embedBase
            state.recommendBase = recommendBase
            state.indexBase = indexBase
            return true
        }
    }

    /// Airing shares the dataset provider but carries the selection revision as part of its authority.
    func airingProvider() -> AiringProvider? {
        mutex.withLock { state in
            state.recommendBase.map { AiringProvider(baseURL: $0, revision: state.revision) }
        }
    }

    func isCurrent(selection: UInt64) -> Bool { mutex.withLock { $0.revision == selection } }
}
