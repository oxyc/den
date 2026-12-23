import Foundation

/// What a projection is built from, as this device holds it (den-spec wire/assistant-v1.md §15): the library's decoded
/// documents, read to the log's head, with the read and grants rows and the device's revoked set.
public struct AssistantProjectionInput: Sendable {
    public var documents: [JSONValue]
    public var head: Int
    public var read: SettingsRow?
    public var grants: SettingsRow?
    /// `set:prefs`: the household's hide rules, which the projection carries (§15).
    public var prefs: SettingsRow?
    public var localRevoked: Set<String>
    /// `AssistantActivity`'s revisions as of this read: the read to the head may have brought changes.
    public var revision: Int
    public var rowsRevision: Int

    public init(documents: [JSONValue] = [], head: Int = 0, read: SettingsRow? = nil, grants: SettingsRow? = nil,
                prefs: SettingsRow? = nil, localRevoked: Set<String> = [], revision: Int = 0, rowsRevision: Int = 0) {
        self.documents = documents
        self.head = head
        self.read = read
        self.grants = grants
        self.prefs = prefs
        self.localRevoked = localRevoked
        self.revision = revision
        self.rowsRevision = rowsRevision
    }
}

/// What the library's rows say about assistants, read from this device's own copy: no request, and no work when no
/// assistant was ever connected.
public struct AssistantActivity: Sendable, Equatable {
    /// A connection that may change the library is live: not revoked, not expired.
    public var writes = false
    /// A connection that may read it is live.
    public var reads = false
    /// A connection that may play on the TV is live (§16): its play record is live and its grant stands.
    public var plays = false
    /// The read row holds any record, live or not: a revoked one still has a projection to drop.
    public var readRecords = false
    /// Moves whenever something a projection is built from changes in the log the lists are built from: a document,
    /// the read, grants or `set:prefs` row, or this device's revoked set. Not the head: a write that changes none of
    /// those (a delivery lease, a download row) moves the head and leaves the lists as they were.
    public var revision = 0
    /// The same for the log the connections' rows are read from when that is another log than the lists' (a household
    /// split into profiles); 0 when both are one log.
    public var rowsRevision = 0

    public init(writes: Bool = false, reads: Bool = false, plays: Bool = false, readRecords: Bool = false,
                revision: Int = 0, rowsRevision: Int = 0) {
        self.writes = writes
        self.reads = reads
        self.plays = plays
        self.readRecords = readRecords
        self.revision = revision
        self.rowsRevision = rowsRevision
    }
}

/// The season layouts a projection carries (`assistant_projection`'s `layouts`), as the device knows them: a revision
/// that moves whenever they may have changed, and how to build them. `build` runs off the main actor, and only when
/// the revision moved.
public struct AssistantLayouts: Sendable {
    public let revision: Int
    public let build: @Sendable () -> [String: JSONValue]

    public init(revision: Int, build: @escaping @Sendable () -> [String: JSONValue]) {
        self.revision = revision
        self.build = build
    }
}

/// Where the publisher reads the library from.
public protocol AssistantProjectionSource: Sendable {
    /// What the rows say, locally.
    func assistantActivity(now: Date) async -> AssistantActivity
    /// The library as it stands after a read to the log's head; nil when that read did not reach the head, or the
    /// library is not one a projection can be built from (not on v4).
    func projectionInput(now: Date) async -> AssistantProjectionInput?
}

/// A household split into profiles (den-spec assistant-v1 §15 *Publishing*): the connections — read records, grants,
/// this device's revocations — stay whole household rows (profiles-v1 §6.1), while the lists, and the `set:prefs` hide
/// rules, are Owner's activity log, which assistant activity targets (profiles-v1 §4).
/// The projection is still published under the household's library id: that is the library the connection was made
/// for, and the one den-mcp opens it as.
public struct SplitHouseholdProjectionSource: AssistantProjectionSource {
    private let household: any AssistantProjectionSource
    private let owner: any AssistantProjectionSource

    public init(household: any AssistantProjectionSource, owner: any AssistantProjectionSource) {
        self.household = household
        self.owner = owner
    }

    public func assistantActivity(now: Date) async -> AssistantActivity {
        var activity = await household.assistantActivity(now: now)
        guard activity.readRecords else { return activity }
        activity.rowsRevision = activity.revision
        activity.revision = await owner.assistantActivity(now: now).revision
        return activity
    }

    public func projectionInput(now: Date) async -> AssistantProjectionInput? {
        guard var input = await household.projectionInput(now: now),
              let lists = await owner.projectionInput(now: now) else { return nil }
        input.documents = lists.documents
        input.head = lists.head
        input.prefs = lists.prefs
        input.rowsRevision = input.revision
        input.revision = lists.revision
        return input
    }
}

/// Publishes the library's watchlist, Continue Watching and Seen history for each connection that may read them
/// (den-spec wire/assistant-v1.md §15). The TV is the always-on publisher: whenever it runs it builds the projection
/// with den-core, and puts every connection's sealed set at den-edge when the lists changed (at most every poll, 30 s)
/// and as a heartbeat every 15 minutes, so the projection's `at` stays fresh. It drops the projection of a connection
/// den-core names as revoked, expired or unreadable.
@MainActor
public final class AssistantPublisher {
    /// How often a connection's projection is published although nothing changed.
    static let heartbeat: TimeInterval = 15 * 60
    /// How long a den-edge without the endpoint is left alone.
    static let unsupportedPause: TimeInterval = 60 * 60

    private let client: AssistantClient
    private let source: any AssistantProjectionSource
    private let layouts: @MainActor () -> AssistantLayouts
    private let libraryID: String
    private let now: () -> Date
    private let random: () -> String

    private var pausedUntil: Date?
    /// What a build was made from: the logs' revisions and the layouts' version.
    private struct Built: Equatable {
        let revision: Int
        let rowsRevision: Int
        let layouts: Int
    }
    /// The revisions the lists were last built from: a pass builds again only when one moved, or a heartbeat is due.
    private var lastBuilt: Built?
    /// The layouts as last built, with the revision they were built at, and a version that moves only when what was
    /// built differs: a layout noted again unchanged (every series page open restamps it) builds nothing.
    private var layoutsSeen: (revision: Int, layouts: [String: JSONValue])?
    private var layoutsVersion = 0
    /// How many times the layouts were built, and the projection: a test's view of what a pass costs.
    private(set) var layoutBuilds = 0
    private(set) var projectionBuilds = 0
    private var lastDigest: [String: String] = [:]
    private var lastPublished: [String: Date] = [:]
    /// Connections whose projection den-edge was told to drop, so it is told once, and again if one reappears.
    private var dropped: Set<String> = []

    /// `random` is 32 bytes, as hex, from the platform's CSPRNG, fresh for every build (§2).
    public init(client: AssistantClient, source: any AssistantProjectionSource, libraryID: String,
                layouts: @escaping @MainActor () -> AssistantLayouts, now: @escaping () -> Date = Date.init,
                random: @escaping () -> String = AssistantPublisher.secureRandom) {
        self.client = client
        self.source = source
        self.libraryID = libraryID
        self.layouts = layouts
        self.now = now
        self.random = random
    }

    public nonisolated static func secureRandom() -> String {
        var generator = SystemRandomNumberGenerator()
        return (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255, using: &generator)) }.joined()
    }

    /// One pass. A library that never had a read connection costs nothing: its rows say so locally, and the pass ends
    /// before any request or build. Otherwise it builds and publishes only when what the lists are built from changed
    /// since the last build (the logs' revisions, the layouts), or a heartbeat is due — the lists are never built to
    /// find out whether they changed, and a head moved by a write they don't read (a lease) builds nothing. A
    /// connection revoked since is dropped by the one build that change causes.
    ///
    /// `heartbeatOnly` is for while the player is up. Playback writes the resume position every few seconds, and each
    /// write moves the log head and changes Continue Watching's fraction, so every pass would build the whole library
    /// and put it again. The assistant is second-class: then a pass does nothing but a due heartbeat, and what changed
    /// is published by the first pass after the player closes.
    public func publish(heartbeatOnly: Bool = false) async { // swiftlint:disable:this cyclomatic_complexity
        if let pausedUntil, now() < pausedUntil { return }
        let heartbeatDue = lastPublished.values.contains { now().timeIntervalSince($0) >= Self.heartbeat }
        if heartbeatOnly, !heartbeatDue { return }
        let activity = await source.assistantActivity(now: now())
        guard !Task.isCancelled else { return }
        guard activity.readRecords else { return }
        await refreshLayouts()
        guard !Task.isCancelled, let current = layoutsSeen?.layouts else { return }
        let seen = Built(revision: activity.revision, rowsRevision: activity.rowsRevision, layouts: layoutsVersion)
        guard lastBuilt != seen || heartbeatDue else { return }
        guard let input = await source.projectionInput(now: now()) else { return }
        guard !Task.isCancelled else { return }
        let built = Built(revision: input.revision, rowsRevision: input.rowsRevision, layouts: seen.layouts)

        // The build seals every part (a deflate and an AES-GCM pass over a whole library), so it runs off the main actor.
        let plan: AssistantProjectionPlan
        let (library, at, seed) = (libraryID, now(), random())
        projectionBuilds += 1
        do {
            plan = try await Task.detached(priority: .utility) {
                try SyncCore.assistantProjection(library: library, documents: input.documents, layouts: current,
                                                 head: input.head, read: input.read, grants: input.grants, prefs: input.prefs,
                                                 localRevoked: input.localRevoked, random: seed, now: at)
            }.value
        } catch SyncCore.Failure.rejected("too_large") {
            DenLog.shared.error(.library, "assistant: the library is too large to project whole — nothing is published")
            lastBuilt = built
            return
        } catch {
            DenLog.shared.error(.library, "assistant: the projection couldn't be built: \(DenLog.errorClass(error))")
            return
        }
        guard !Task.isCancelled else { return }
        if plan.skipped > 0 {
            DenLog.shared.info(.library, "assistant: \(plan.skipped) documents couldn't be read into the projection")
        }
        guard await drop(plan.delete), await put(plan) else { return }
        lastBuilt = built
    }

    /// Build the layouts again, off the main actor, when their revision moved; the version moves only when they differ
    /// from the last build.
    private func refreshLayouts() async {
        let source = layouts()
        guard layoutsSeen?.revision != source.revision else { return }
        let previous = layoutsSeen?.layouts
        layoutBuilds += 1
        let (fresh, changed) = await Task.detached(priority: .utility) {
            let fresh = source.build()
            return (fresh, fresh != previous)
        }.value
        guard !Task.isCancelled else { return }
        if changed { layoutsVersion += 1 }
        layoutsSeen = (source.revision, fresh)
    }

    /// Tell den-edge to drop the projections den-core named, once each. False when the pass should stop.
    private func drop(_ grants: [String]) async -> Bool {
        dropped.formIntersection(grants)
        for grant in grants where !dropped.contains(grant) {
            guard !Task.isCancelled else { return false }
            // A successful DELETE must be remembered even if the owning profile was cancelled while it was in
            // flight, or the next activation sends the same side effect again.
            guard settled(await client.deleteProjection(grant: grant)) else { return false }
            dropped.insert(grant)
            lastDigest[grant] = nil
            lastPublished[grant] = nil
        }
        return true
    }

    /// Put each connection's sealed set whose lists changed, or whose heartbeat is due. False when the pass should stop.
    private func put(_ plan: AssistantProjectionPlan) async -> Bool {
        let live = Set(plan.publish.map(\.grant))
        lastDigest = lastDigest.filter { live.contains($0.key) }
        lastPublished = lastPublished.filter { live.contains($0.key) }
        for item in plan.publish {
            guard !Task.isCancelled else { return false }
            let due = lastPublished[item.grant].map { now().timeIntervalSince($0) >= Self.heartbeat } ?? true
            guard lastDigest[item.grant] != plan.digest || due else { continue }
            let answer = await client.publishProjection(grant: item.grant, set: item.set, parts: item.parts)
            if answer == .unknownGrant {
                // No session names the connection yet; it is tried again with the next change or heartbeat.
                DenLog.shared.info(.library, "assistant: den-edge knows no read session for grant=\(item.grant.prefix(8))")
                lastPublished[item.grant] = now()
                continue
            }
            guard settled(answer) else { return false }
            // Like a receipt, this is bookkeeping for a side effect that already landed. Record it before the next
            // loop iteration's cancellation fence so a later runtime does not immediately publish it twice.
            lastDigest[item.grant] = plan.digest
            lastPublished[item.grant] = now()
            DenLog.shared.info(.library, "assistant: published projection grant=\(item.grant.prefix(8)) "
                               + "watchlist=\(plan.counts.watchlist) continue=\(plan.counts.continue) seen=\(plan.counts.seen) "
                               + "rated=\(plan.counts.rated ?? 0)")
        }
        return true
    }

    /// Whether an answer lets the pass go on; a refusal pauses the next passes.
    private func settled(_ answer: AssistantClient.Published) -> Bool {
        switch answer {
        case .stored, .unknownGrant:
            return true
        case .unsupported:
            DenLog.shared.notice(.library, "assistant: den-edge has no projection endpoint — not asking again for an hour")
            pausedUntil = now().addingTimeInterval(Self.unsupportedPause)
            return false
        case .failed(let retryAfter):
            if let retryAfter { pausedUntil = now().addingTimeInterval(retryAfter) }
            return false
        }
    }
}
