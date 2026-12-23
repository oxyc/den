import CoreSpotlight
import CryptoKit
import DenKit
import DenLibraryClient
import Foundation
import UniformTypeIdentifiers
import WidgetKit

@MainActor
protocol MobileSpotlightIndexing: AnyObject {
    func deleteLibraryItems() async throws
    func indexLibraryItems(_ items: [CSSearchableItem]) async throws
}

@MainActor
private final class ProductionMobileSpotlightIndex: MobileSpotlightIndexing {
    func deleteLibraryItems() async throws {
        try await CSSearchableIndex.default().deleteSearchableItems(
            withDomainIdentifiers: [MobileContentPublicationOwner.spotlightDomain]
        )
    }

    func indexLibraryItems(_ items: [CSSearchableItem]) async throws {
        try await CSSearchableIndex.default().indexSearchableItems(items)
    }
}

@MainActor
protocol MobileWidgetSnapshotStoring: AnyObject {
    @discardableResult func write(_ snapshot: DenWidgetSnapshot) -> Bool
    func clear()
    func read() -> DenWidgetSnapshot?
}

@MainActor
final class MobileWidgetSnapshotStore: MobileWidgetSnapshotStoring {
    static let key = "widget.snapshot.v1"

    private let defaults: UserDefaults?

    init(suiteName: String?) {
        guard let suiteName, !suiteName.isEmpty, !suiteName.hasPrefix("$(") else {
            defaults = nil
            return
        }
        defaults = UserDefaults(suiteName: suiteName)
    }

    @discardableResult
    func write(_ snapshot: DenWidgetSnapshot) -> Bool {
        guard let defaults, let data = try? JSONEncoder().encode(snapshot) else { return false }
        defaults.set(data, forKey: Self.key)
        return defaults.data(forKey: Self.key) == data
    }

    func clear() {
        defaults?.removeObject(forKey: Self.key)
    }

    func read() -> DenWidgetSnapshot? {
        guard let data = defaults?.data(forKey: Self.key) else { return nil }
        return try? JSONDecoder().decode(DenWidgetSnapshot.self, from: data)
    }
}

@MainActor
protocol MobileWidgetTimelineReloading: AnyObject {
    func reloadContentTimeline()
}

@MainActor
private final class ProductionMobileWidgetTimelineReloader: MobileWidgetTimelineReloading {
    func reloadContentTimeline() {
        WidgetCenter.shared.reloadTimelines(ofKind: MobileContentPublicationOwner.widgetKind)
    }
}

/// The process-wide owner of display-safe copies outside Den's protected library stores. Spotlight work is
/// serialized because cancellation cannot retract a request already handed to Core Spotlight: retirement and a
/// replacement publication must run after that request, never race it and let an old completion win last.
@MainActor
final class MobileContentPublicationOwner {
    private struct SpotlightPublication: Equatable {
        let authority: String
        let generation: UInt64
        let fingerprint: SHA256.Digest
    }

    private struct PendingSpotlightPublication {
        let id: UUID
        let publication: SpotlightPublication
        let task: Task<Void, Never>
    }

    nonisolated static let spotlightDomain = "fi.oxy.den.library"
    static let widgetKind = "fi.oxy.den.open"

    private let spotlight: any MobileSpotlightIndexing
    private let widgetStore: any MobileWidgetSnapshotStoring
    private let timelineReloader: any MobileWidgetTimelineReloading
    private var authority: String?
    private var authorityInitialized = false
    private var generation: UInt64 = 0
    /// Numbers each `publish` as it starts; see the check after its preparation.
    private var preparationSequence: UInt64 = 0
    private var spotlightTail = Task<Void, Never> {}
    private var spotlightCleanupPending = false
    private var spotlightCleanupEnqueued = false
    private var successfulSpotlightPublication: SpotlightPublication?
    private var pendingSpotlightPublication: PendingSpotlightPublication?

    init(spotlight: any MobileSpotlightIndexing, widgetStore: any MobileWidgetSnapshotStoring,
         timelineReloader: any MobileWidgetTimelineReloading) {
        self.spotlight = spotlight
        self.widgetStore = widgetStore
        self.timelineReloader = timelineReloader
    }

    static func production() -> MobileContentPublicationOwner {
        MobileContentPublicationOwner(
            spotlight: ProductionMobileSpotlightIndex(),
            widgetStore: MobileWidgetSnapshotStore(
                suiteName: Bundle.main.object(forInfoDictionaryKey: "DenAppGroup") as? String
            ),
            timelineReloader: ProductionMobileWidgetTimelineReloader()
        )
    }

    func publish(records: [LibraryRecord], language: InterfaceLanguage, authority requestedAuthority: String) async {
        if authority != requestedAuthority {
            replaceAuthority(with: requestedAuthority, cleanupSpotlight: false)
        }
        let admittedGeneration = generation
        preparationSequence &+= 1
        let sequence = preparationSequence
        // Building a Core Spotlight item per record and hashing them all is the cost of a large library; the main
        // actor hands the records over and takes back the finished values.
        let prepared = await Task.detached(priority: .utility) {
            Self.prepare(records: records, language: language)
        }.value

        // Preparations can finish out of order; only the newest request may publish, or an older, slower one
        // could overwrite a newer widget snapshot.
        guard sequence == preparationSequence,
              isCurrent(requestedAuthority, generation: admittedGeneration) else { return }
        let items = prepared.items
        let publication = SpotlightPublication(
            authority: requestedAuthority, generation: admittedGeneration, fingerprint: prepared.fingerprint
        )
        publishWidgetIfChanged(prepared.snapshot)

        if successfulSpotlightPublication == publication,
           !spotlightCleanupPending,
           pendingSpotlightPublication == nil { return }
        if let pendingSpotlightPublication, pendingSpotlightPublication.publication == publication {
            await pendingSpotlightPublication.task.value
            return
        }

        await enqueueSpotlightPublication(
            publication, items: items, authority: requestedAuthority, generation: admittedGeneration
        ).value
    }

    private func publishWidgetIfChanged(_ snapshot: DenWidgetSnapshot) {
        let stored = widgetStore.read()
        guard stored?.items != snapshot.items || stored?.interfaceLanguage != snapshot.interfaceLanguage else { return }
        if widgetStore.write(snapshot) {
            timelineReloader.reloadContentTimeline()
        } else {
            DenLog.shared.warning(.library, "Widget snapshot persistence failed")
        }
    }

    private func enqueueSpotlightPublication(_ publication: SpotlightPublication, items: [CSSearchableItem],
                                             authority requestedAuthority: String,
                                             generation admittedGeneration: UInt64) -> Task<Void, Never> {
        let operationID = UUID()
        let operation = appendSpotlightOperation { [weak self] in
            guard let self else { return }
            defer {
                if self.pendingSpotlightPublication?.id == operationID {
                    self.pendingSpotlightPublication = nil
                }
            }
            guard self.isCurrent(requestedAuthority, generation: admittedGeneration) else { return }
            do {
                try await self.spotlight.deleteLibraryItems()
                self.successfulSpotlightPublication = nil
                guard self.isCurrent(requestedAuthority, generation: admittedGeneration) else { return }
                self.spotlightCleanupPending = false
                try await self.spotlight.indexLibraryItems(items)
                guard self.isCurrent(requestedAuthority, generation: admittedGeneration) else { return }
                self.successfulSpotlightPublication = publication
            } catch {
                DenLog.shared.warning(.library, "Spotlight indexing failed: \(error.localizedDescription)")
            }
        }
        pendingSpotlightPublication = PendingSpotlightPublication(
            id: operationID, publication: publication, task: operation
        )
        return operation
    }

    /// Invalidates publication synchronously. Widget data disappears before the forget/profile transition returns;
    /// the serialized Spotlight deletion follows any request the OS has already accepted.
    func retire() {
        if !authorityInitialized || authority != nil {
            replaceAuthority(with: nil, cleanupSpotlight: true)
        } else {
            enqueueSpotlightCleanupIfNeeded()
        }
    }

    /// Joins OS mutations already admitted by this owner. Lifecycle callers stay synchronous; deterministic
    /// production-path tests use this to prove the final durable state after a held Core Spotlight completion.
    func synchronize() async {
        await spotlightTail.value
    }

    nonisolated static func searchableItem(for record: LibraryRecord, locale: Locale) -> CSSearchableItem? {
        MobileSpotlightIndexer.searchableItem(for: record, locale: locale)
    }

    private func replaceAuthority(with replacement: String?, cleanupSpotlight: Bool) {
        guard !authorityInitialized || authority != replacement else { return }
        authorityInitialized = true
        generation &+= 1
        authority = replacement
        successfulSpotlightPublication = nil
        widgetStore.clear()
        timelineReloader.reloadContentTimeline()
        guard cleanupSpotlight else { return }
        spotlightCleanupPending = true
        enqueueSpotlightCleanupIfNeeded()
    }

    private func enqueueSpotlightCleanupIfNeeded() {
        guard spotlightCleanupPending, !spotlightCleanupEnqueued else { return }
        spotlightCleanupEnqueued = true
        _ = appendSpotlightOperation { [weak self] in
            guard let self else { return }
            defer { self.spotlightCleanupEnqueued = false }
            guard self.spotlightCleanupPending else { return }
            do {
                try await self.spotlight.deleteLibraryItems()
                self.spotlightCleanupPending = false
            } catch {
                DenLog.shared.warning(.library, "Spotlight cleanup failed: \(error.localizedDescription)")
            }
        }
    }

    private func appendSpotlightOperation(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let predecessor = spotlightTail
        let task = Task { @MainActor in
            await predecessor.value
            await operation()
        }
        spotlightTail = task
        return task
    }

    private func isCurrent(_ expectedAuthority: String, generation expectedGeneration: UInt64) -> Bool {
        authority == expectedAuthority && generation == expectedGeneration
    }

    /// Core Spotlight items are built and read on one thread here and only handed back whole; none is shared.
    private struct PreparedPublication: @unchecked Sendable {
        let items: [CSSearchableItem]
        let fingerprint: SHA256.Digest
        let snapshot: DenWidgetSnapshot
    }

    nonisolated private static func prepare(records: [LibraryRecord],
                                            language: InterfaceLanguage) -> PreparedPublication {
        let locale = Locale(identifier: language.localeIdentifier)
        var seen: Set<MediaIdentifier> = []
        let records = records.filter { record in
            seen.insert(record.id).inserted
        }
        let items = records.compactMap { searchableItem(for: $0, locale: locale) }
        return PreparedPublication(
            items: items,
            fingerprint: MobileSpotlightFingerprint.make(items),
            snapshot: widgetSnapshot(records: records, language: language, locale: locale)
        )
    }

    nonisolated private static func widgetSnapshot(records: [LibraryRecord], language: InterfaceLanguage,
                                                   locale: Locale) -> DenWidgetSnapshot {
        let items = records.prefix(8).compactMap { record -> DenWidgetSnapshot.Item? in
            let title = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, let url = DenContentLink.mediaURL(record.id, title: title) else { return nil }
            return .init(
                title: title,
                subtitle: record.status.value == .inProgress
                    ? MobileLocalization.string("Continue watching", locale: locale)
                    : MobileLocalization.string("Watchlist", locale: locale),
                url: url,
                progress: record.status.value == .inProgress ? record.progress.value : nil
            )
        }
        return DenWidgetSnapshot(items: items, interfaceLanguage: language.rawValue)
    }
}

@MainActor
enum MobileSpotlightIndexer {
    nonisolated static func searchableItem(for record: LibraryRecord, locale: Locale) -> CSSearchableItem? {
        guard let url = DenContentLink.mediaURL(record.id, title: record.title) else { return nil }
        let attributes = CSSearchableItemAttributeSet(contentType: .movie)
        attributes.title = record.title
        attributes.contentDescription = record.status.value == .inProgress
            ? MobileLocalization.string("Continue watching in Den", locale: locale)
            : MobileLocalization.string("In your Den watchlist", locale: locale)
        attributes.keywords = ["Den", record.id.mediaType == .movie
            ? MobileLocalization.string("Movie", locale: locale) : MobileLocalization.string("Series", locale: locale)]
        attributes.relatedUniqueIdentifier = "den:\(record.id.mediaType.rawValue):\(record.id.id.rawValue)"
        attributes.contentURL = url
        return CSSearchableItem(
            uniqueIdentifier: attributes.relatedUniqueIdentifier!,
            domainIdentifier: MobileContentPublicationOwner.spotlightDomain,
            attributeSet: attributes
        )
    }
}
