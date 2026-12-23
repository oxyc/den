import CryptoKit
import Foundation

/// The device-local crash journal for a legacy (single-library) household move.
///
/// The JSON shape intentionally remains `{from,to,joining,held}` so installations upgrading from the tvOS-owned
/// implementation resume the same transaction instead of starting a second one.
public struct LegacyLibraryMove: Codable, Equatable, Sendable {
    public var from: String
    public var to: String
    public var joining: Bool
    public var held: Bool?

    public init(from: String, to: String, joining: Bool, held: Bool? = nil) {
        self.from = from
        self.to = to
        self.joining = joining
        self.held = held
    }
}

public enum LegacyLibraryMoveJournalState<Value: Sendable>: Sendable {
    case missing
    case value(Value)
    case unreadable
}

/// Persists the move before its first remote write and retains keys whose remote outcome cannot be proven.
/// Pending and held moves are deliberately separate: an ambiguous old move must never block a later repair.
public struct LegacyLibraryMoveJournal: Sendable {
    private let secure: any SecureStore

    public init(secure: any SecureStore) {
        self.secure = secure
    }

    public func pendingState() -> LegacyLibraryMoveJournalState<LegacyLibraryMove> {
        let json: String
        switch secure.read(.libraryKeyPending) {
        case .missing: return .missing
        case .failed: return .unreadable
        case .value(let value): json = value
        }
        do {
            return .value(try JSONDecoder().decode(LegacyLibraryMove.self, from: Data(json.utf8)))
        } catch {
            DenLog.shared.error(.library, "library move: the pending move doesn't read (\(DenLog.errorClass(error))) — left in place")
            return .unreadable
        }
    }

    public func pending() -> LegacyLibraryMove? {
        guard case .value(let move) = pendingState() else { return nil }
        return move
    }

    public var hasPending: Bool {
        if case .missing = pendingState() { return false }
        return true
    }

    /// Nil means the journal could not be read. Callers must leave it untouched in that case: it may contain the
    /// only credential capable of opening a moved library.
    public func heldState() -> LegacyLibraryMoveJournalState<[LegacyLibraryMove]> {
        let json: String
        switch secure.read(.libraryKeyHeld) {
        case .missing: return .missing
        case .failed: return .unreadable
        case .value(let value): json = value
        }
        do {
            return .value(try JSONDecoder().decode([LegacyLibraryMove].self, from: Data(json.utf8)))
        } catch {
            DenLog.shared.error(.library, "library move: the held moves don't read (\(DenLog.errorClass(error))) — left as they are")
            return .unreadable
        }
    }

    public func held() -> [LegacyLibraryMove]? {
        switch heldState() {
        case .missing: return []
        case .value(let moves): return moves
        case .unreadable: return nil
        }
    }

    public var hasHeld: Bool {
        switch heldState() {
        case .missing: return false
        case .value(let moves): return !moves.isEmpty
        case .unreadable: return true
        }
    }

    @discardableResult
    public func keepPending(_ move: LegacyLibraryMove?) -> Bool {
        guard let move else { return secure.set(nil, for: .libraryKeyPending) }
        guard let data = try? JSONEncoder().encode(move) else { return false }
        return secure.set(String(decoding: data, as: UTF8.self), for: .libraryKeyPending)
    }

    @discardableResult
    public func keepHeld(_ moves: [LegacyLibraryMove]) -> Bool {
        guard !moves.isEmpty else { return secure.set(nil, for: .libraryKeyHeld) }
        guard let data = try? JSONEncoder().encode(moves) else { return false }
        return secure.set(String(decoding: data, as: UTF8.self), for: .libraryKeyHeld)
    }
}

/// Crash-safe orchestration for a legacy household key reset or join.
///
/// Presentation and the app's normal persistent log remain outside this type. Everything that determines whether a
/// provisional key is pending, held, adopted, merged, or discarded is shared so iPhone, iPad, and Apple TV cannot
/// develop subtly different recovery rules.
@MainActor
public final class LegacyLibraryMoveCoordinator {
    public enum AdoptionOutcome: Equatable, Sendable { case adopted, noWork, failed }
    public enum SettlementOutcome: Equatable, Sendable {
        case noWork, adopted, resolvedWithoutAdoption, held, stillPending, failed
    }
    public typealias Synchronize = @MainActor @Sendable () async -> Void
    public typealias OpenCurrentLog = @MainActor @Sendable () async -> LibraryLog?
    public typealias PromotionOwner = @MainActor @Sendable () -> (libraryID: String, authority: String)?
    public typealias RememberUpdateRequired = @MainActor @Sendable
        (_ ownerLibraryID: String, _ authority: String, _ minimum: Int?) async -> Void

    private let http: any HTTPClient
    private let edgeURL: URL
    private let deviceID: String
    private let localDeviceIDs: Set<String>
    private let scratchStateAvailable: Bool
    private let keyStore: any ProfileKeyResetHouseholdKeyStore
    public let journal: LegacyLibraryMoveJournal
    private let synchronize: Synchronize
    private let openCurrentLog: OpenCurrentLog
    private let promotionOwnerAtAdmission: PromotionOwner
    private let rememberUpdateRequired: RememberUpdateRequired
    private var isOperating = false
    private var admittedPromotionOwner: (libraryID: String, authority: String)?

    public init(http: any HTTPClient, edgeURL: URL, deviceID: String, localDeviceIDs: Set<String>,
                scratchStateAvailable: Bool, keyStore: any ProfileKeyResetHouseholdKeyStore,
                journal: LegacyLibraryMoveJournal,
                synchronize: @escaping Synchronize, openCurrentLog: @escaping OpenCurrentLog,
                promotionOwner: @escaping PromotionOwner = { nil },
                rememberUpdateRequired: @escaping RememberUpdateRequired = { _, _, _ in }) {
        self.http = http
        self.edgeURL = edgeURL
        self.deviceID = deviceID
        self.localDeviceIDs = localDeviceIDs
        self.scratchStateAvailable = scratchStateAvailable
        self.keyStore = keyStore
        self.journal = journal
        self.synchronize = synchronize
        self.openCurrentLog = openCurrentLog
        promotionOwnerAtAdmission = promotionOwner
        self.rememberUpdateRequired = rememberUpdateRequired
    }

    /// Compatibility adapter for the Apple TV's existing Keychain layout. Mobile shells inject a whole-session
    /// key store instead, while keeping their transaction journal in a separate device-only item.
    public convenience init(http: any HTTPClient, edgeURL: URL, deviceID: String, localDeviceIDs: Set<String>,
                            scratchStateAvailable: Bool, secure: any SecureStore,
                            synchronize: @escaping Synchronize, openCurrentLog: @escaping OpenCurrentLog,
                            promotionOwner: @escaping PromotionOwner = { nil },
                            rememberUpdateRequired: @escaping RememberUpdateRequired = { _, _, _ in }) {
        self.init(http: http, edgeURL: edgeURL, deviceID: deviceID, localDeviceIDs: localDeviceIDs,
                  scratchStateAvailable: scratchStateAvailable,
                  keyStore: SecureStoreProfileKeyResetHouseholdKeys(secure: secure),
                  journal: LegacyLibraryMoveJournal(secure: secure),
                  synchronize: synchronize, openCurrentLog: openCurrentLog,
                  promotionOwner: promotionOwner,
                  rememberUpdateRequired: rememberUpdateRequired)
    }

    public var hasPending: Bool { journal.hasPending }
    public var hasHeld: Bool { journal.hasHeld }

    /// Copies the source completely, retires it, and only then installs the destination key.
    public func move(from old: String, to new: String, joining: Bool) async -> Bool {
        guard !isOperating, !journal.hasPending else { return false }
        isOperating = true
        admittedPromotionOwner = promotionOwnerAtAdmission()
        defer { admittedPromotionOwner = nil; isOperating = false }
        await synchronize()
        guard let source = await openCurrentLog(), let destination = destinationLog(new, from: old) else { return false }
        guard await destination.readyToReceive() else {
            await promoteUpdateRequirement(from: destination)
            DenLog.shared.error(.library, "library move: the destination can't take it — not moving")
            return false
        }
        let pending = LegacyLibraryMove(from: old, to: new, joining: joining)
        guard journal.keepPending(pending) else { return false }
        switch await copy(source, into: destination, allowProfileDirectory: joining) {
        case .deleted: return await finish(pending)
        case .unknown:
            DenLog.shared.notice(.library, "library move: whether the old library went is unknown — settled later")
            return false
        case .changed, .failed, .lost: return await abandon(destination, joining: joining)
        case .lostUnnamed:
            hold(pending)
            return false
        }
    }

    public func adoptLatestHeld() async -> AdoptionOutcome {
        guard !isOperating else { return .failed }
        isOperating = true
        admittedPromotionOwner = promotionOwnerAtAdmission()
        defer { admittedPromotionOwner = nil; isOperating = false }
        guard var held = journal.held() else { return .failed }
        guard let move = held.last else { return .noWork }
        // A failed pending→held cleanup may leave the same move in both items. The held copy already preserves its
        // successor, so reconcile that exact duplicate before changing either the installed key or held list.
        if journal.hasPending, !clearPending(matching: move) { return .failed }
        guard let current = await currentKey() else { return .failed }
        if current == move.from {
            guard await install(move.to, replacing: current) else { return .failed }
        } else if current == move.to {
            // The key install committed before a crash or journal-write failure. Never merge a library into itself.
        } else {
            guard await mergeStranded(move, into: current) else { return .failed }
        }
        held.removeLast()
        guard replaceHeld(held, removing: move) else { return .failed }
        DenLog.shared.info(.library, "library move: the held key taken up by hand")
        await synchronize()
        return .adopted
    }

    // swiftlint:disable:next cyclomatic_complexity
    public func settlePending() async -> SettlementOutcome {
        guard !isOperating else { return .stillPending }
        isOperating = true
        admittedPromotionOwner = promotionOwnerAtAdmission()
        defer { admittedPromotionOwner = nil; isOperating = false }
        switch journal.pendingState() {
        case .missing: return .noWork
        case .unreadable: return .failed
        case .value: break
        }
        guard let pending = journal.pending() else { return .failed }
        if pending.held == true {
            hold(pending)
            return journal.hasHeld ? .held : .stillPending
        }
        guard let source = scratchLog(pending.from), let destination = destinationLog(pending.to, from: pending.from)
        else { return .stillPending }
        switch await source.standing() {
        case nil:
            await promoteUpdateRequirement(from: source)
            return .stillPending
        case .moved(let named)?: await settleMoved(pending, named: named, destination: destination)
        case .live?:
            guard await source.fence() else {
                await promoteUpdateRequirement(from: source)
                return .stillPending
            }
            _ = await abandon(destination, joining: pending.joining)
        }
        if journal.hasPending { return .stillPending }
        if journal.hasHeld { return .held }
        if await currentKey() == pending.to { return .adopted }
        return .resolvedWithoutAdoption
    }

    private func hold(_ pending: LegacyLibraryMove) {
        var move = pending
        move.held = nil
        if var held = journal.held() {
            if !held.contains(where: { $0.to == move.to }) { held.append(move) }
            if journal.keepHeld(held) {
                if journal.pending()?.to == move.to { _ = clearPending(matching: pending) }
                return
            }
        }
        move.held = true
        let anotherMoveIsPending = journal.pending().map { $0.to != move.to } ?? false
        if anotherMoveIsPending || !journal.keepPending(move) {
            DenLog.shared.error(.library, "library move: the key of an unresolved move couldn't be kept")
        }
    }

    private func copy(_ source: LibraryLog, into destination: LibraryLog,
                      allowProfileDirectory: Bool) async -> LibraryMoveEnd {
        for _ in 0..<3 {
            let read = await source.moving(device: deviceID)
            guard case .success(let move) = read else {
                await promoteUpdateRequirement(from: source)
                DenLog.shared.notice(.library, "library move refused: \(read)")
                return .failed
            }
            guard allowProfileDirectory || !move.hasProfileDirectory else {
                DenLog.shared.notice(.library, "legacy key reset refused: the fresh source read contains profiles")
                return .failed
            }
            guard await destination.takeMoved(move) else {
                await promoteUpdateRequirement(from: destination)
                return .failed
            }
            let end = await source.endMoved(move, successor: destination.libraryID)
            if end == .failed { await promoteUpdateRequirement(from: source) }
            if end != .changed { return end }
        }
        return .changed
    }

    private func finish(_ pending: LegacyLibraryMove) async -> Bool {
        guard await install(pending.to, replacing: pending.from) else { return false }
        guard clearPending(matching: pending) else { return false }
        await synchronize()
        return true
    }

    private func abandon(_ destination: LibraryLog, joining: Bool) async -> Bool {
        if joining {
            DenLog.shared.notice(.library, "join: not finished — some of this TV's rows may already be merged into "
                + "the other library; joining again converges")
        } else {
            await destination.forget()
            await promoteUpdateRequirement(from: destination)
        }
        journal.keepPending(nil)
        return false
    }

    private func settleMoved(_ pending: LegacyLibraryMove, named: String?, destination: LibraryLog) async {
        switch LibraryMoveEnd(movedTo: named, tag: LibraryLog.successorTag(destination.libraryID)) {
        case .deleted:
            guard let current = await currentKey() else { return }
            if current == pending.from {
                DenLog.shared.info(.library, "library move: finishing the one cut short")
                _ = await finish(pending)
            } else if current == pending.to {
                // Adoption committed before the pending item could be cleared. Clearing that exact transaction is
                // the only remaining work; treating it as stranded would self-merge `to` into `to`.
                _ = clearPending(matching: pending)
            } else if await mergeStranded(pending, into: current) {
                _ = clearPending(matching: pending)
            }
        case .lost:
            DenLog.shared.notice(.library, "library move: another device's reset moved the library first")
            _ = await abandon(destination, joining: pending.joining)
        default:
            DenLog.shared.notice(.library, "library move: den-edge doesn't say whose move retired the library — "
                + "the new key is kept, not adopted")
            hold(pending)
        }
    }

    private func mergeStranded(_ pending: LegacyLibraryMove, into current: String) async -> Bool {
        guard let source = scratchLog(pending.to), let destination = scratchLog(current) else { return false }
        switch await source.standing() {
        case nil:
            await promoteUpdateRequirement(from: source)
            return false
        case .moved(let named)?:
            switch LibraryMoveEnd(movedTo: named, tag: LibraryLog.successorTag(destination.libraryID)) {
            case .deleted:
                DenLog.shared.info(.library, "library move: the moved library is already merged into the current one")
                return true
            case .lost:
                DenLog.shared.notice(.library, "library move: the moved library went to another library — done")
                return true
            default:
                hold(pending)
                return false
            }
        case .live?: break
        }
        DenLog.shared.notice(.library, "library move: the library key changed since — merging the moved library into it")
        guard await source.readyToReceive() else {
            await promoteUpdateRequirement(from: source)
            return false
        }
        guard await destination.readyToReceive() else {
            await promoteUpdateRequirement(from: destination)
            return false
        }
        guard await copy(source, into: destination, allowProfileDirectory: true) == .deleted else {
            DenLog.shared.notice(.library, "library move: the moved library isn't merged yet — its key is kept")
            return false
        }
        return true
    }

    /// Compare before replacing: an iCloud-delivered key that arrives during a move is never overwritten by its
    /// stale completion. If persistence/readback fails, restore only the exact key this operation observed.
    private func currentKey() async -> String? {
        do {
            guard let raw = try await keyStore.readHouseholdKey(), raw.count == 32 else { return nil }
            return raw.base64EncodedString()
        } catch {
            DenLog.shared.error(.library, "library key: the installed key couldn't be read — not moving")
            return nil
        }
    }

    private func install(_ key: String, replacing expected: String) async -> Bool {
        guard let successor = Data(base64Encoded: key), successor.count == 32,
              let old = Data(base64Encoded: expected), old.count == 32 else { return false }
        do {
            try await keyStore.installHouseholdKey(successor, replacing: old)
            return try await keyStore.householdKeyIsInstalled(successor)
        } catch {
            DenLog.shared.error(.library, "library key: the successor wasn't installed — keeping the current key")
            return false
        }
    }

    /// Clears only the transaction this coordinator just reconciled and verifies the deletion. A different or
    /// unreadable record is preserved and remains blocking.
    private func clearPending(matching expected: LegacyLibraryMove) -> Bool {
        switch journal.pendingState() {
        case .missing:
            return true
        case .unreadable:
            return false
        case .value(let current):
            guard current.from == expected.from, current.to == expected.to,
                  current.joining == expected.joining else { return false }
            _ = journal.keepPending(nil)
            if case .missing = journal.pendingState() { return true }
            return false
        }
    }

    /// Replaces the held list only when its newest entry is the move being completed, and reads the new list back.
    private func replaceHeld(_ replacement: [LegacyLibraryMove], removing expected: LegacyLibraryMove) -> Bool {
        guard case .value(let current) = journal.heldState(), current.last == expected else { return false }
        _ = journal.keepHeld(replacement)
        switch journal.heldState() {
        case .missing: return replacement.isEmpty
        case .value(let stored): return stored == replacement
        case .unreadable: return false
        }
    }

    private func destinationLog(_ key: String, from: String) -> LibraryLog? {
        guard let previous = Data(base64Encoded: from), previous.count == 32 else { return nil }
        return scratchLog(key, member: LibraryWire.Keys(libraryKey: SymmetricKey(data: previous)))
    }

    private func scratchLog(_ key: String, member: LibraryWire.Keys? = nil) -> LibraryLog? {
        guard scratchStateAvailable, let raw = Data(base64Encoded: key), raw.count == 32 else { return nil }
        let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: raw))
        let client = LibraryLogClient(http: http, baseURL: edgeURL, keys: keys, member: member)
        do {
            return try LibraryLog(store: InMemoryLibraryStore(), client: client, keys: keys, device: deviceID,
                                  localDeviceIDs: localDeviceIDs, statePath: ":memory:")
        } catch {
            DenLog.shared.error(.library, "library move: no state for a scratch log: \(DenLog.errorClass(error))")
            return nil
        }
    }

    /// Scratch logs deliberately have no durable state or host observer. Promote their terminal refusal into the
    /// exact runtime that authorized this coordinator before returning the operation's ordinary failure result.
    private func promoteUpdateRequirement(from log: LibraryLog) async {
        guard await log.updateRequired, let admittedPromotionOwner else { return }
        await rememberUpdateRequired(
            admittedPromotionOwner.libraryID, admittedPromotionOwner.authority, await log.updateRequiredMinimum
        )
    }
}
