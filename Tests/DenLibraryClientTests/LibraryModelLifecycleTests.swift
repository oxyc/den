import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@MainActor
@Suite("Library model runtime lifecycle")
struct LibraryModelLifecycleTests {
    private let key = Data(repeating: 0x42, count: 32)
    private let edgeURL = URL(string: "https://edge.test/runtime")!

    @Test("Kid presentation hides stale rich fields and preserves valid policy admissions")
    func restrictedPresentationAuthority() async throws {
        let record = listedRecord(1396, title: "Breaking Bad", poster: "/1396.jpg")
        let watchedBase = LibraryRecord(
            id: MediaIdentifier(550, .movie), addedAt: Date(timeIntervalSince1970: 1),
            title: "Fight Club", posterPath: "/550.jpg", at: Date(timeIntervalSince1970: 0)
        )
        let watched = LibraryStateMachine.markWatched(watchedBase, at: Date(timeIntervalSince1970: 2))
        let model = LibraryModel(store: InMemoryLibraryStore([record, watched]))
        await model.refresh()
        #expect(model.hasPresentedActiveRecords)
        #expect(model.watchlist.map(\.id) == [record.id])
        #expect(model.watched.map(\.id) == [watched.id])
        let oldWatchedLease = try #require(model.presentationLease(for: watched.id))

        let resolver = PairedTitleMetadataResolver()
        let scope = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 9, unknownRatings: .block), approved: []
        )
        let restricted = try #require(resolver.presentationAuthorization())
        model.authorizePresentation(restricted)
        #expect(model.presentationRevision == 1)
        #expect(!model.hasPresentedActiveRecords,
                "the membership fast path applies the same restricted projection without building an array")
        #expect(model.watchlist.isEmpty, "persisted rich fields cannot outlive Kid authority")
        #expect(model.watched.isEmpty, "a retained watched title is also content from the former authority")
        #expect(!model.permitsPresentation(oldWatchedLease))

        let admissionAuthority = model.presentationAuthorityRevision(for: record.id)
        #expect(model.admitPresentation(record.id, scope: scope, ifCurrent: admissionAuthority) != nil)
        #expect(model.hasPresentedActiveRecords)
        #expect(model.watchlist.map(\.id) == [record.id], "fresh policy evidence admits this control pass")
        #expect(model.presentationRevision == 2,
                "fresh policy evidence is a presentation restoration for retained surfaces")
        model.authorizePresentation(restricted)
        #expect(model.presentationRevision == 2, "an identical control pass preserves transient policy evidence")
        #expect(model.watchlist.map(\.id) == [record.id])

        _ = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 9, unknownRatings: .block),
            approved: [record.id, watched.id]
        )
        model.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(model.presentationRevision == 3, "an exact approval change revokes external presentation")
        #expect(model.watchlist.map(\.id) == [record.id], "an exact authenticated approval remains durable")
        #expect(model.watched.map(\.id) == [watched.id])
        let restoredWatchedLease = try #require(model.presentationLease(for: watched.id))

        model.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(model.presentationRevision == 3,
                "an identical reached-head refresh must retain content and avoid redundant recomputation")
        #expect(model.permitsPresentation(restoredWatchedLease))
    }

    @Test("deactivate-reactivate during allActive cannot publish the old generation")
    func allActiveFence() async throws {
        let gate = RequestGate()
        let record = listedRecord(550, title: "Fight Club", poster: "/fight-club.jpg")
        let store = GatedLibraryStore(seed: [record], allActiveGate: gate, gatedRead: 1)
        let model = LibraryModel(store: store)
        let runtime = try remote(model)

        let stale = Task { await model.refresh() }
        await gate.waitUntilEntered()
        runtime.setActive(false)
        runtime.setActive(true)
        await gate.release()
        await stale.value

        #expect(model.contentRevision == 0)
        #expect(model.watchlist.isEmpty)
        await model.refresh()
        #expect(model.contentRevision == 1)
        #expect(model.watchlist.map(\.id) == [record.id])
    }

    @Test("runtime or content-authority replacement cancels display lookup and permits a fresh retry",
          arguments: [false, true])
    func displayResolutionFence(_ changesContentAuthority: Bool) async throws {
        let gate = RequestGate()
        let record = listedRecord(550, title: "", poster: nil)
        let store = InMemoryLibraryStore([record])
        let model = LibraryModel(store: store)
        let runtime = try remote(model)
        let resolver = PairedTitleMetadataResolver()
        if changesContentAuthority {
            _ = resolver.activateUnrestricted(identity: "first")
            model.authorizePresentation(try #require(resolver.presentationAuthorization()))
        }
        model.resolveDisplay = { id in
            await gate.hold()
            return MediaItem(identifier: id, title: "Fight Club", overview: "",
                             posterPath: "/\(id.id).jpg", backdropPath: nil,
                             voteAverage: 8, releaseDate: nil)
        }

        let hydration = Task { await model.refresh(waitForDisplay: true) }
        await gate.waitUntilEntered()
        if changesContentAuthority {
            _ = resolver.activateUnrestricted(identity: "second")
            model.authorizePresentation(try #require(resolver.presentationAuthorization()))
        } else {
            runtime.setActive(false)
            runtime.setActive(true)
        }
        let replacementRevision = model.contentRevision
        await gate.release()
        await hydration.value

        #expect(await store.item(record.id)?.posterPath == nil)
        #expect(model.contentRevision == replacementRevision,
                "the late display lookup must not publish")
        #expect(model.watchlist.isEmpty)

        await model.refresh(waitForDisplay: true)
        #expect(await store.item(record.id)?.posterPath == "/550.jpg")
        #expect(model.watchlist.map(\.id) == [record.id])
    }

    @Test("conditional movie progress rejects a viewing replaced after its read")
    func conditionalProgressWriteIsAtomic() async throws {
        let id = MediaIdentifier(9_330, .movie)
        var viewing5 = LibraryRecord(
            id: id, status: .inProgress, progress: 0.6, timeSeconds: 1_440, playing: false,
            addedAt: Date(timeIntervalSince1970: 1), at: Date(timeIntervalSince1970: 5)
        )
        viewing5.viewing = 5
        var viewing6 = LibraryRecord(
            id: id, status: .inProgress, progress: 0.1, timeSeconds: 240, playing: false,
            addedAt: viewing5.addedAt, at: Date(timeIntervalSince1970: 6)
        )
        viewing6.viewing = 6
        let gate = RequestGate()
        let store = ViewingRaceStore(seed: viewing5, itemGate: gate)
        let model = LibraryModel(store: store)

        let staleEOF = Task {
            await model.updateProgress(
                id, to: 1, timeSeconds: 2_400, playing: false, expectedViewing: 5
            )
        }
        await gate.waitUntilEntered()
        await store.install(viewing6)
        await gate.release()

        #expect(!(await staleEOF.value))
        let saved = try #require(await store.current(id))
        #expect(saved.viewing == 6)
        #expect(saved.progress.value == 0.1)
        #expect(saved.status.value == .inProgress, "stale EOF cannot stamp the newer viewing watched")
        #expect(saved.timeSeconds == 240)
    }

    @Test("deactivation during the hydration recursive refresh blocks its late publication")
    func recursiveRefreshFence() async throws {
        let gate = RequestGate()
        let record = listedRecord(550, title: "", poster: nil)
        let store = GatedLibraryStore(seed: [record], allActiveGate: gate, gatedRead: 2)
        let model = LibraryModel(store: store)
        let runtime = try remote(model)
        model.resolveDisplay = {
            MediaItem(identifier: $0, title: "Fight Club", overview: "",
                      posterPath: "/\($0.id).jpg", backdropPath: nil,
                      voteAverage: 8, releaseDate: nil)
        }

        let hydration = Task { await model.refresh(waitForDisplay: true) }
        await gate.waitUntilEntered()
        #expect(await store.item(record.id)?.posterPath == "/550.jpg",
                "display persistence completed before the recursive publication read")
        runtime.setActive(false)
        runtime.setActive(true)
        await gate.release()
        await hydration.value

        #expect(model.contentRevision == 1)
        #expect(model.watchlist.isEmpty, "the old generation cannot publish the hydrated recursive read")
        await model.refresh()
        #expect(model.contentRevision == 2)
        #expect(model.watchlist.map(\.id) == [record.id])
    }

    @Test("deactivate-reactivate while a mutation reads its base prevents the old write")
    func mutationReadFence() async throws {
        let gate = RequestGate()
        let store = LifecycleWriteStore(itemGate: gate)
        let model = LibraryModel(store: store)
        let runtime = try remote(model)
        let item = mediaItem(603)

        let mutation = Task { await model.addToWatchlist(item) }
        await gate.waitUntilEntered()
        runtime.setActive(false)
        runtime.setActive(true)
        await gate.release()
        _ = await mutation.value

        #expect(await store.item(item.identifier) == nil)
        #expect(model.contentRevision == 0)
        #expect(model.lastError == nil)
    }

    @Test("deactivation cancels a model-owned commit waiting at the atomic store boundary")
    func mutationCommitFence() async throws {
        let gate = RequestGate()
        let store = LifecycleWriteStore(commitGate: gate)
        let model = LibraryModel(store: store)
        let runtime = try remote(model)
        let item = mediaItem(680)

        let mutation = Task { await model.addToWatchlist(item) }
        await gate.waitUntilEntered()
        runtime.setActive(false)
        runtime.setActive(true)
        await gate.release()
        _ = await mutation.value

        #expect(await store.item(item.identifier) == nil)
        #expect(model.contentRevision == 0)
        #expect(model.lastError == nil)
    }

    @Test("write revocation linearizes against a commit suspended at the store boundary")
    func mutationWritableFence() async throws {
        let gate = RequestGate()
        let store = LifecycleWriteStore(commitGate: gate)
        let model = LibraryModel(store: store)
        let item = mediaItem(682)

        let mutation = Task { await model.addToWatchlist(item) }
        await gate.waitUntilEntered()
        model.setRuntimeWritable(false)
        // Re-authorizing the same readable runtime is another generation; the old mutation must not revive.
        model.setRuntimeWritable(true)
        await gate.release()
        _ = await mutation.value

        #expect(await store.item(item.identifier) == nil)
        #expect(model.contentRevision == 0)
        #expect(model.lastError == nil)
    }

    @Test("same-profile authority changes revoke a queued SQLite commit; unchanged refresh remains writable",
          arguments: [true, false])
    func presentationScopeFencesDurableCommit(_ changesAuthority: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "library-content-fence-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let path = root.appending(path: "library.sqlite").path
        let durable = try SQLiteLibraryStore(path: path)
        let gate = RequestGate()
        let store = LifecycleWriteStore(commitGate: gate, backing: durable)
        let model = LibraryModel(store: store)
        let item = mediaItem(683)
        let unrelated = mediaItem(684)
        let resolver = PairedTitleMetadataResolver()
        _ = resolver.activateKid(
            identity: "same-kid", policy: .init(maximumAge: 18, unknownRatings: .block),
            approved: [item.id, unrelated.id]
        )
        model.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let lease = try #require(model.presentationLease(for: item.id))
        let unrelatedLease = try #require(model.presentationLease(for: unrelated.id))
        let mutation = Task {
            await model.setWatchlist(item, listed: true, whilePresenting: lease)
        }
        await gate.waitUntilEntered()
        if changesAuthority {
            _ = resolver.activateKid(
                identity: "same-kid", policy: .init(maximumAge: 18, unknownRatings: .block),
                approved: [unrelated.id]
            )
        }
        model.authorizePresentation(try #require(resolver.presentationAuthorization()))
        if changesAuthority {
            #expect(await model.setWatchlist(
                unrelated, listed: true, whilePresenting: unrelatedLease
            ), "an unrelated exact-title write remains writable while the revoked title is fenced")
        }
        await gate.release()
        #expect(await mutation.value == !changesAuthority)
        let reopened = try SQLiteLibraryStore(path: path)
        let persisted = await reopened.item(item.id)
        #expect((persisted != nil) == !changesAuthority)
        #expect((await reopened.item(unrelated.id) != nil) == changesAuthority)
        #expect(try await reopened.trackerEvents().count == 1)
        if changesAuthority {
            _ = resolver.activateKid(
                identity: "same-kid", policy: .init(maximumAge: 18, unknownRatings: .block),
                approved: [item.id, unrelated.id]
            )
            model.authorizePresentation(try #require(resolver.presentationAuthorization()))
            let restoredLease = try #require(model.presentationLease(for: item.id))
            #expect(await model.setWatchlist(item, listed: true, whilePresenting: restoredLease))
            #expect(await reopened.item(item.id) != nil)
            #expect(try await reopened.trackerEvents().count == 2)
        }
        // Keep the isolated database until retiring handles close; useful failure evidence is not unlinked here.
    }

    @Test("one exact approval edit reprojects only its row in a large library")
    func approvalProjectionIsTitleSelective() async throws {
        let count = 10_000
        let records = (0..<count).map { offset in
            let id = MediaIdentifier(100_000 + offset, .movie)
            let at = Date(timeIntervalSince1970: TimeInterval(offset + 1))
            let base = LibraryRecord(
                id: id, addedAt: at, title: "Title \(offset)", posterPath: "/\(offset).jpg", at: at
            )
            return LibraryStateMachine.addToWatchlist(base, at: at)
        }
        let model = LibraryModel(store: InMemoryLibraryStore(records))
        await model.refresh()
        let resolver = PairedTitleMetadataResolver()
        let all = Set(records.map(\.id))
        _ = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 12, unknownRatings: .block), approved: all
        )
        model.authorizePresentation(try #require(resolver.presentationAuthorization()))
        let fullOrder = model.watchlist.map(\.id)
        let target = records[count / 2].id
        let fullBuilds = model.collectionBuilds
        let selectiveBefore = model.selectiveProjectionRecords
        let restoreBefore = model.presentationRestoreRevision
        let searchableBefore = model.searchableContentRevision

        _ = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 12, unknownRatings: .block),
            approved: all.subtracting([target])
        )
        model.authorizePresentation(try #require(resolver.presentationAuthorization()))

        #expect(model.collectionBuilds == fullBuilds)
        #expect(model.selectiveProjectionRecords == selectiveBefore + 1,
                "one membership edit must not redaction-check all 10,000 records")
        #expect(model.watchlist.map(\.id) == fullOrder.filter { $0 != target })
        #expect(model.presentationRestoreRevision == restoreBefore,
                "pure revocation only filters retained results")
        #expect(model.searchableContentRevision == searchableBefore,
                "presentation-only revocation must not restart a local all-title Search query")

        _ = resolver.activateKid(
            identity: "kid", policy: .init(maximumAge: 12, unknownRatings: .block), approved: all
        )
        model.authorizePresentation(try #require(resolver.presentationAuthorization()))

        #expect(model.collectionBuilds == fullBuilds)
        #expect(model.selectiveProjectionRecords == selectiveBefore + 2)
        #expect(model.watchlist.map(\.id) == fullOrder,
                "restoring one exact approval reinserts it at its original collection position")
        #expect(model.presentationRestoreRevision == restoreBefore + 1)
        #expect(model.searchableContentRevision == searchableBefore,
                "approval restoration uses its narrow signal rather than pretending raw records changed")

        model.authorizePresentation(try #require(resolver.presentationAuthorization()))
        #expect(model.selectiveProjectionRecords == selectiveBefore + 2)
        #expect(model.presentationRestoreRevision == restoreBefore + 1,
                "an identical restricted control poll performs no projection work")

        #expect(await model.react(records[count / 2].displayItem, .love))
        #expect(model.searchableContentRevision == searchableBefore,
                "a reaction-only library write must not restart the retained all-title Search query")
    }

    @Test("an old generation cannot publish a late non-cancellation write error")
    func mutationErrorPublicationFence() async throws {
        let gate = RequestGate()
        let store = LifecycleWriteStore(commitGate: gate, failsCommitAfterGate: true)
        let model = LibraryModel(store: store)
        let runtime = try remote(model)

        let mutation = Task { await model.addToWatchlist(mediaItem(681)) }
        await gate.waitUntilEntered()
        runtime.setActive(false)
        runtime.setActive(true)
        await gate.release()
        _ = await mutation.value

        #expect(model.contentRevision == 0)
        #expect(model.lastError == nil)
    }

    @Test("deactivation cancels hydration waiting at the atomic store boundary")
    func hydrationWriteFence() async throws {
        let gate = RequestGate()
        let record = listedRecord(550, title: "", poster: nil)
        let store = LifecycleWriteStore(seed: [record], upsertGate: gate)
        let model = LibraryModel(store: store)
        let runtime = try remote(model)
        model.resolveDisplay = { id in
            MediaItem(identifier: id, title: "Fight Club", overview: "",
                      posterPath: "/\(id.id).jpg", backdropPath: nil,
                      voteAverage: 8, releaseDate: nil)
        }

        await model.refresh()
        await gate.waitUntilEntered()
        runtime.setActive(false)
        runtime.setActive(true)
        await gate.release()
        await Task.yield()

        #expect(await store.item(record.id)?.posterPath == nil)
        #expect(model.contentRevision == 1)
        #expect(model.watchlist.isEmpty)
    }

    private func remote(_ model: LibraryModel) throws -> RemoteLibrarySync {
        try RemoteLibrarySync(
            library: model, http: RuntimeEdge(existing: true), edgeURL: edgeURL, libraryKey: key,
            deviceIdentity: { .init(id: "0000000000000001") }, statePath: ":memory:"
        )
    }

    private func listedRecord(_ id: Int, title: String, poster: String?) -> LibraryRecord {
        let base = LibraryRecord(
            id: MediaIdentifier(id, .movie), addedAt: Date(timeIntervalSince1970: 1),
            title: title, posterPath: poster, at: Date(timeIntervalSince1970: 0)
        )
        return LibraryStateMachine.addToWatchlist(base, at: Date(timeIntervalSince1970: 2))
    }

    private func mediaItem(_ id: Int) -> MediaItem {
        MediaItem(identifier: MediaIdentifier(id, .movie), title: "The Matrix", overview: "",
                  posterPath: "/poster.jpg", backdropPath: nil, voteAverage: 8, releaseDate: nil)
    }

}

/// Returns one captured item after a controlled delay, while conditional writes still linearize in the backing
/// store. This reproduces a v6 commit between a stale caller's v5 read and its MainActor continuation.
private actor ViewingRaceStore: RuntimeFencedLibraryStore {
    private let backing: InMemoryLibraryStore
    private let itemGate: RequestGate

    init(seed: LibraryRecord, itemGate: RequestGate) {
        backing = InMemoryLibraryStore([seed])
        self.itemGate = itemGate
    }

    func item(_ id: MediaIdentifier) async -> LibraryRecord? {
        let captured = await backing.item(id)
        await itemGate.hold()
        return captured
    }

    func install(_ record: LibraryRecord) async { try? await backing.upsert(record) }
    func current(_ id: MediaIdentifier) async -> LibraryRecord? { await backing.item(id) }
    func upsert(_ item: LibraryRecord) async throws { try await backing.upsert(item) }
    func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int) async throws -> Bool {
        try await backing.upsert(item, ifViewing: expectedViewing)
    }
    func upsert(_ item: LibraryRecord, fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        try await backing.upsert(item, fence: fence, token: token)
    }
    func upsert(_ item: LibraryRecord, ifViewing expectedViewing: Int,
                fence: LibraryRuntimeWriteFence, token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        try await backing.upsert(
            item, ifViewing: expectedViewing, fence: fence, token: token
        )
    }
    func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
        try await backing.commit(item, events: events)
    }
    func commit(_ item: LibraryRecord, events: [TrackerEvent], fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        try await backing.commit(item, events: events, fence: fence, token: token)
    }
    func trackerEvents() async throws -> [TrackerEvent] { try await backing.trackerEvents() }
    func allActive() async -> [LibraryRecord] { await backing.allActive() }
    func allIncludingTombstones() async -> [LibraryRecord] { await backing.allIncludingTombstones() }
    func watchlist() async -> [LibraryRecord] { await backing.watchlist() }
    func continueWatching() async -> [LibraryRecord] { await backing.continueWatching() }
    func revision() async -> Int? { await backing.revision() }
    func durableRevision() async -> Int? { await backing.durableRevision() }
}

/// A cancellable adapter boundary. Production stores do not suspend once their atomic actor-isolated write starts;
/// this double makes the preceding cancellable hop deterministic and refuses the write when its owner is cancelled.
private actor LifecycleWriteStore: RuntimeFencedLibraryStore {
    private enum Failure: Error { case commit }

    private let backing: any RuntimeFencedLibraryStore
    private let itemGate: RequestGate?
    private let upsertGate: RequestGate?
    private let commitGate: RequestGate?
    private let failsCommitAfterGate: Bool

    init(seed: [LibraryRecord] = [], itemGate: RequestGate? = nil,
         upsertGate: RequestGate? = nil, commitGate: RequestGate? = nil,
         failsCommitAfterGate: Bool = false, backing: (any RuntimeFencedLibraryStore)? = nil) {
        self.backing = backing ?? InMemoryLibraryStore(seed)
        self.itemGate = itemGate
        self.upsertGate = upsertGate
        self.commitGate = commitGate
        self.failsCommitAfterGate = failsCommitAfterGate
    }

    func item(_ id: MediaIdentifier) async -> LibraryRecord? {
        if let itemGate { await itemGate.hold() }
        return await backing.item(id)
    }

    func upsert(_ item: LibraryRecord) async throws {
        if let upsertGate { await upsertGate.hold() }
        try Task.checkCancellation()
        try await backing.upsert(item)
    }

    func upsert(_ item: LibraryRecord, fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        if let upsertGate { await upsertGate.hold() }
        return try await backing.upsert(item, fence: fence, token: token)
    }

    func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
        if let commitGate { await commitGate.hold() }
        if failsCommitAfterGate { throw Failure.commit }
        try Task.checkCancellation()
        try await backing.commit(item, events: events)
    }

    func commit(_ item: LibraryRecord, events: [TrackerEvent], fence: LibraryRuntimeWriteFence,
                token: LibraryRuntimeWriteFence.Token) async throws -> Bool {
        if let commitGate { await commitGate.hold() }
        if failsCommitAfterGate { throw Failure.commit }
        return try await backing.commit(item, events: events, fence: fence, token: token)
    }

    func trackerEvents() async throws -> [TrackerEvent] { try await backing.trackerEvents() }
    func allActive() async -> [LibraryRecord] { await backing.allActive() }
    func allIncludingTombstones() async -> [LibraryRecord] { await backing.allIncludingTombstones() }
    func watchlist() async -> [LibraryRecord] { await backing.watchlist() }
    func continueWatching() async -> [LibraryRecord] { await backing.continueWatching() }
    func revision() async -> Int? { nil }
    func durableRevision() async -> Int? { nil }
}

private actor GatedLibraryStore: LibraryStore {
    private let backing: InMemoryLibraryStore
    private let allActiveGate: RequestGate
    private let gatedRead: Int
    private var activeReads = 0

    init(seed: [LibraryRecord], allActiveGate: RequestGate, gatedRead: Int) {
        backing = InMemoryLibraryStore(seed)
        self.allActiveGate = allActiveGate
        self.gatedRead = gatedRead
    }

    func item(_ id: MediaIdentifier) async -> LibraryRecord? { await backing.item(id) }
    func upsert(_ item: LibraryRecord) async throws { try await backing.upsert(item) }
    func commit(_ item: LibraryRecord, events: [TrackerEvent]) async throws {
        try await backing.commit(item, events: events)
    }
    func trackerEvents() async throws -> [TrackerEvent] { try await backing.trackerEvents() }
    func allActive() async -> [LibraryRecord] {
        activeReads += 1
        if activeReads == gatedRead { await allActiveGate.hold() }
        return await backing.allActive()
    }
    func allIncludingTombstones() async -> [LibraryRecord] { await backing.allIncludingTombstones() }
    func watchlist() async -> [LibraryRecord] { await backing.watchlist() }
    func continueWatching() async -> [LibraryRecord] { await backing.continueWatching() }
    /// No revision, so every refresh reaches the gated `allActive`.
    func revision() async -> Int? { nil }
    func durableRevision() async -> Int? { nil }
}
