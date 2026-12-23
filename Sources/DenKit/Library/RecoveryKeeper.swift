import CryptoKit
import Dispatch
import Foundation

/// What a recovery code needs of the library log: its `set:recovery` row, compare-and-set writes of it, a read to the
/// head, and the names devices gave themselves in `set:devices`.
public protocol RecoveryRows: Sendable {
    func recoveryRow() async -> (row: SettingsRow?, seq: Int)
    /// True when the row was written on `seq`; false on a conflict (the row is then re-read) or a failure.
    func writeRecovery(_ row: SettingsRow, basedOn seq: Int) async -> Bool
    /// A read of the log; true only when it reached the head in this pass, in one generation (§7 step 1).
    func pullToHead() async -> Bool
    /// Whether the library takes no row writes (v4 §10 step 3), or is not on v4 yet: making a code waits (§10).
    func recoveryReadOnly() async -> Bool
    func deviceNames() async -> [String: String]
}

/// Making, ending and reconciling the library's recovery code (den-spec wire/recovery-code.md §6, §7), and redeeming
/// one (§8). The code and its derived keys stay in memory with the caller; this type never logs them.
@MainActor
// Recovery's ordered protocol, reconciliation and redemption share one capability-confined keeper.
// swiftlint:disable:next type_body_length
public final class RecoveryKeeper {
    /// A code made and sealed, held by the screen showing it.
    public struct Prepared: Sendable {
        public let code: String
        public let locator: String
        public let sealed: String
        public let createdAt: Int64
        /// Its last group, which the person types back.
        public var lastGroup: String { String(code.suffix(4)) }
    }

    public enum Begun: Equatable { case ok(baseLive: Set<String>), full, taken, failed, waits }
    public enum Confirmed: Equatable, Sendable { case ok, lost(String), failed }

    public struct Status: Equatable, Sendable {
        public struct Live: Equatable, Sendable {
            public let locator: String
            public let createdAt: Date
            public let by: String
            public let byName: String
            public let opens: Int
            public let lastOpenedAt: Date?
            /// Posted again by this reconcile: den-edge's count started over.
            public let reposted: Bool
        }
        public let live: Live?
        /// The live entry is missing at den-edge and could not be posted again.
        public let broken: Bool
        /// Shown once: a code changed or ended on another device, or a make here that didn't finish.
        public let notices: [String]
    }

    private let rows: any RecoveryRows
    private let client: RecoveryClient
    private let libraryID: String
    private let device: String
    private let defaults: UserDefaults
    private let now: () -> Date
    private let derive: @Sendable (String) throws -> RecoveryCode.Derived
    private let diagnostics: DenLog
    /// Locators being made in this launch. One made in an earlier launch that is still pending was abandoned (§7).
    private static var making: Set<String> = []
    private static let rounds = 5

    /// What a relaunch forgets of a make in progress (tests stand in for one).
    static func forgetMaking(_ locator: String) { making.remove(locator) }

    public init(rows: any RecoveryRows, client: RecoveryClient, libraryID: String, device: String,
                defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init,
                derive: @escaping @Sendable (String) throws -> RecoveryCode.Derived = RecoveryCode.derive,
                diagnostics: DenLog = .shared) {
        self.rows = rows
        self.client = client
        self.libraryID = libraryID
        self.device = device
        self.defaults = defaults
        self.now = now
        self.derive = derive
        self.diagnostics = diagnostics
    }

    private var millis: Int64 { Int64((now().timeIntervalSince1970 * 1000).rounded(.down)) }

    /// The entries of `set:recovery` as this device last read the row.
    public func entries() async -> [String: RecoveryEntry] {
        RecoveryEntry.entries(in: await rows.recoveryRow().row)
    }

    /// Whether making a code waits: the library is not on v4 yet, or a failed switch left it read-only (§10).
    public func makingWaits() async -> Bool { await rows.recoveryReadOnly() }

    // MARK: - writing the row

    /// One compare-and-set write, decided on the row as read; a conflict reads it again and decides again. False when
    /// den-edge wasn't reached or the row kept changing.
    private func update(_ decide: ([String: RecoveryEntry]) -> [String: RecoveryEntry?]?) async -> Bool {
        for _ in 0..<Self.rounds {
            let (row, seq) = await rows.recoveryRow()
            guard let changes = decide(RecoveryEntry.entries(in: row)), !changes.isEmpty else { return true }
            if await write(changes, over: row, basedOn: seq) { return true }
            // The same seq after a refusal: nothing newer came back, so den-edge wasn't reached.
            if await rows.recoveryRow().seq == seq { return false }
        }
        return false
    }

    private func write(_ changes: [String: RecoveryEntry?], over row: SettingsRow?, basedOn seq: Int) async -> Bool {
        var clock = HybridClock(device: device)
        for stamped in row?.values.values.map({ $0 }) ?? [] { clock.see(stamped.at) }
        guard let at = try? clock.issue(now: now()) else { return false }
        var next = row ?? SettingsRow(schema: 2, name: "recovery", values: [:])
        for (locator, entry) in changes {
            let value = entry.flatMap { try? JSONEncoder().encode($0) }.map { ConfigValue.string(String(decoding: $0, as: UTF8.self)) }
            next.values[locator] = WireStamped(value, at: at)
        }
        return await rows.writeRecovery(next, basedOn: seq)
    }

    private func ownLive(_ entries: [String: RecoveryEntry]) -> [(String, RecoveryEntry)] {
        entries.filter { $0.value.library == libraryID && $0.value.state == .live }.map { ($0.key, $0.value) }
    }

    // MARK: - making (§6)

    /// Step 1: a new code, its locator, and the library key sealed under it. Argon2id runs off the main actor; one that
    /// doesn't finish in time throws `DeriveTimedOut`.
    public func prepare(libraryKey: Data) async throws -> Prepared {
        let made = try RecoveryCode.make()
        let derived = try await Self.timedDerive(made.data, op: "make", derive: derive)
        let createdAt = millis
        let sealed = try RecoveryCode.seal(libraryKey: libraryKey, createdAt: createdAt, under: derived)
        return Prepared(code: made.code, locator: derived.locator, sealed: sealed, createdAt: createdAt)
    }

    /// A derivation past its time (den-spec recovery §3): this device can't run the code's Argon2id.
    public struct DeriveTimedOut: Error {}

    /// What the person is told when this device can't derive (§3).
    public nonisolated static let deviceCouldNot = (
        make: "This device couldn't make the code — try Den Web on a computer.",
        redeem: "This device couldn't open the code — try Den Web on a computer."
    )

    /// Argon2id off the main actor, given `timeout`; its operation, outcome and total wait/run time logged (and
    /// nothing else of it),
    /// so the Apple TV's numbers arrive in the device log of any build that makes or redeems a code (§3). The
    /// derivation itself can't be cancelled: past the timeout this answers `DeriveTimedOut` and its late result is
    /// dropped. Its process-wide lease remains held until that worker settles, so a retry waits without allocating a
    /// second Argon2 workspace. Other key derivations do not use this recovery-only lane.
    nonisolated static func timedDerive(_ data: String, op: String,
                                        timeout: Duration = .seconds(30),
                                        derive: @escaping @Sendable (String) throws -> RecoveryCode.Derived
                                            = RecoveryCode.derive) async throws -> RecoveryCode.Derived {
        let start = ContinuousClock.now
        // A non-positive budget is already expired. Starting the Argon2 task and a zero-duration
        // sleeper together makes the result scheduler-dependent: on a busy machine the expensive
        // derivation can win before the timer task is ever scheduled. Decide this boundary before
        // launching either task so the API's timeout contract is deterministic.
        guard timeout > .zero else {
            DenLog.shared.info(.library, "recovery: Argon2id op=\(op) outcome=timeout took 0ms")
            throw DeriveTimedOut()
        }
        // Queueing does not spend the device's Argon2 runtime budget: a deliberate retry may wait for an older,
        // non-cancellable worker and still receives the full timeout once its own worker is admitted.
        let lease = try await RecoveryDerivationGate.shared.acquire()
        let (results, continuation) = AsyncStream<Result<RecoveryCode.Derived, any Error>>.makeStream()
        // Offload the synchronous Argon2id derivation onto GCD rather than Swift's cooperative pool so
        // heavy C work (or a held test gate) cannot starve cooperative threads on low-core hosts.
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try derive(data) }
            Task {
                await RecoveryDerivationGate.shared.release(lease)
                continuation.yield(result)
            }
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            continuation.yield(.failure(DeriveTimedOut()))
        }
        var first = results.makeAsyncIterator()
        let result = await first.next() ?? .failure(DeriveTimedOut())
        timer.cancel()
        continuation.finish()
        let outcome = switch result {
        case .success: "ok"
        case .failure(let error): error is DeriveTimedOut ? "timeout" : "error"
        }
        let elapsed = start.duration(to: .now).formatted(.units(allowed: [.milliseconds], width: .narrow))
        DenLog.shared.info(.library, "recovery: Argon2id op=\(op) outcome=\(outcome) took \(elapsed)")
        return try result.get()
    }

    /// Steps 2–3: pending in the library first, then at den-edge. Waits on a library not yet on v4 (§10).
    public func begin(_ prepared: Prepared) async -> Begun {
        if await rows.recoveryReadOnly() { return .waits }
        Self.making.insert(prepared.locator)
        var baseLive: Set<String> = []
        let entry = RecoveryEntry(state: .pending, library: libraryID, sealed: prepared.sealed,
                                  createdAt: prepared.createdAt, by: device)
        let named = await update { entries in
            baseLive = Set(self.ownLive(entries).map(\.0))
            return [prepared.locator: entry]
        }
        guard named else {
            Self.making.remove(prepared.locator)
            return .failed
        }
        var posted = await client.post(locator: prepared.locator, sealed: prepared.sealed)
        if posted == .full {
            _ = await reconcile()
            posted = await client.post(locator: prepared.locator, sealed: prepared.sealed)
        }
        guard posted == .ok else {
            await abandon(prepared.locator)
            return posted == .full ? .full : posted == .taken ? .taken : .failed
        }
        return .ok(baseLive: baseLive)
    }

    /// Steps 5–6, once the last group was typed back: this entry live and the previous live one ended, in one
    /// compare-and-set. It loses to a code made meanwhile elsewhere, or to another device taking it for abandoned.
    public func confirm(_ prepared: Prepared, baseLive: Set<String>) async -> Confirmed {
        for _ in 0..<Self.rounds {
            let (row, seq) = await rows.recoveryRow()
            let entries = RecoveryEntry.entries(in: row)
            let live = ownLive(entries)
            let newer = live.first { !baseLive.contains($0.0) }
            guard let mine = entries[prepared.locator], mine.state == .pending, newer == nil else {
                await abandon(prepared.locator)
                let names = await rows.deviceNames()
                return .lost(newer.map { "This code wasn't saved — discard it, a code was just made on "
                    + "\(names[$0.1.by] ?? "another device")." } ?? "This code wasn't saved — discard it, setup took too long.")
            }
            var changes: [String: RecoveryEntry?] = [:]
            var promoted = mine
            promoted.state = .live
            changes[prepared.locator] = promoted
            for (locator, _) in live { changes[locator] = .some(nil) }
            if await write(changes, over: row, basedOn: seq) {
                Self.making.remove(prepared.locator)
                see(prepared.locator)
                for (locator, _) in live { await client.delete(locator: locator) }
                return .ok
            }
            if await rows.recoveryRow().seq == seq { return .failed }
        }
        return .failed
    }

    /// A make that won't finish: its pending entry nulled, and deleted at den-edge (§6 step 4).
    public func abandon(_ locator: String) async {
        Self.making.remove(locator)
        _ = await update { entries -> [String: RecoveryEntry?]? in
            entries[locator]?.state == .pending ? [locator: RecoveryEntry?.none] : nil
        }
        await client.delete(locator: locator)
    }

    /// Revokes this exact ceremony after its caller's local authority changed while confirmation was in flight.
    /// Unlike `turnOff`, this cannot remove a recovery code another device made in the meantime.
    @discardableResult
    public func discard(_ prepared: Prepared) async -> Bool {
        Self.making.remove(prepared.locator)
        var mayDeleteEdge = false
        var rejected = false
        let removed = await update { entries -> [String: RecoveryEntry?]? in
            guard let entry = entries[prepared.locator] else {
                mayDeleteEdge = true
                return [:]
            }
            guard entry.library == self.libraryID, entry.by == self.device,
                  entry.sealed == prepared.sealed else {
                rejected = true
                return nil
            }
            mayDeleteEdge = true
            return [prepared.locator: RecoveryEntry?.none]
        }
        // The library row is authoritative. Deleting den-edge first would let a later reconcile repost a ceremony
        // whose durable row could not be revoked. Preserve both sides when the compare-and-set cannot commit.
        guard removed, mayDeleteEdge, !rejected else { return false }
        await client.delete(locator: prepared.locator)
        return true
    }

    /// §6 *Turning off*: the live entry nulled, then deleted at den-edge.
    public func turnOff() async -> Bool {
        var ended: [String] = []
        let done = await update { entries in
            ended = self.ownLive(entries).map(\.0)
            return Dictionary(uniqueKeysWithValues: ended.map { ($0, RecoveryEntry?.none) })
        }
        guard done else { return false }
        see("")
        for locator in ended { await client.delete(locator: locator) }
        return true
    }

    // MARK: - reconcile (§7)

    private func abandoned(_ locator: String, _ entry: RecoveryEntry) -> Bool {
        guard entry.state == .pending else { return false }
        if millis - entry.createdAt > 60 * 60 * 1000 { return true }
        return entry.by == device && !Self.making.contains(locator)
    }

    /// One live entry of several (a merge after a generation change): the one den-edge lists, then the newest, then
    /// the byte-greater locator.
    private static func winner(_ live: [(String, RecoveryEntry)], listed: Set<String>) -> (String, RecoveryEntry)? {
        live.max { a, b in
            if listed.contains(a.0) != listed.contains(b.0) { return listed.contains(b.0) }
            if a.1.createdAt != b.1.createdAt { return a.1.createdAt < b.1.createdAt }
            return Array(a.0.utf8).lexicographicallyPrecedes(Array(b.0.utf8))
        }
    }

    /// den-edge's error code when the last `reconcile` was refused this device's member proof; nil otherwise.
    public private(set) var refused: String?

    /// den-edge made to match the row. A read-only or v3 library (§10) skips the row writes. Nil, having done nothing,
    /// when den-edge's entries or its log couldn't be read to the head in this pass: acting on a row read earlier could
    /// delete the person's current code and post a replaced one (§7 step 1). A refused proof also sets `refused`.
    public func reconcile() async -> Status? {
        guard let listedEntries = await listed() else { return nil }
        guard await rows.pullToHead() else {
            DenLog.shared.notice(.library, "recovery: the library log wasn't read to its head — reconcile skipped")
            return nil
        }
        let listed = Set(listedEntries.map(\.locator))
        let entries = RecoveryEntry.entries(in: await rows.recoveryRow().row)
        let own = entries.filter { $0.value.library == libraryID }
        let live = Self.winner(ownLive(entries), listed: listed)
        let gone = own.filter { abandoned($0.key, $0.value) }
        var named = Set(own.filter { $0.value.state == .pending && !abandoned($0.key, $0.value) }.keys)
        if let live { named.insert(live.0) }
        for locator in listed where !named.contains(locator) { await client.delete(locator: locator) }
        await nullEnded(keeping: live?.0)
        let names = await rows.deviceNames()
        var notices: [String] = []
        if gone.values.contains(where: { $0.by == device }) {
            notices.append("Your recovery code setup didn't finish. The code you saw doesn't work; make a new one.")
        }
        var reposted = false
        var broken = false
        if let live, !listed.contains(live.0) {
            reposted = await client.post(locator: live.0, sealed: live.1.sealed) == .ok
            broken = !reposted
        }
        let current = live?.0 ?? ""
        if let seen = lastSeen, !seen.isEmpty, seen != current {
            notices.append(live.map { "A new recovery code was made on \(names[$0.1.by] ?? "another device"). "
                + "The code you had no longer works." } ?? "Your recovery code was turned off on another device.")
        }
        see(current)
        let counted = live.flatMap { live in listedEntries.first { $0.locator == live.0 } }
        let ms = { (value: Int64) in Date(timeIntervalSince1970: Double(value) / 1000) }
        return Status(
            live: live.map {
                Status.Live(locator: $0.0, createdAt: ms($0.1.createdAt), by: $0.1.by,
                            byName: names[$0.1.by] ?? "another device",
                            opens: reposted ? 0 : counted?.opens ?? 0,
                            lastOpenedAt: reposted ? nil : counted?.lastOpenedAt.map(ms), reposted: reposted)
            },
            broken: broken, notices: notices)
    }

    /// den-edge's entries, or nil; a refused proof is logged with its reason and kept in `refused`.
    private func listed() async -> [RecoveryClient.Listed]? {
        refused = nil
        switch await client.list() {
        case .entries(let entries):
            return entries
        case .refused(let code):
            diagnostics.notice(.library, "recovery: den-edge refused this device's library member proof (403)")
            refused = code
            return nil
        case .failed:
            return nil
        }
    }

    /// Reconcile step 3: abandoned pending entries, other libraries' entries and every live entry but `live` nulled.
    /// Skipped where the library takes no row writes (§10).
    private func nullEnded(keeping live: String?) async {
        guard !(await rows.recoveryReadOnly()) else { return }
        _ = await update { current in
            var nulls: [String: RecoveryEntry?] = [:]
            for (locator, entry) in current {
                let foreign = entry.library != self.libraryID
                let stale = entry.state == .live && locator != live
                if foreign || stale || self.abandoned(locator, entry) { nulls[locator] = .some(nil) }
            }
            return nulls
        }
    }

    private var reconciledKey: String { "den.recovery.reconciledAt.\(libraryID)" }

    /// At launch, at most once a day (§7): whether to reconcile now.
    public func dueAtLaunch() -> Bool {
        let last = defaults.object(forKey: reconciledKey) as? Date ?? .distantPast
        return now().timeIntervalSince(last) >= 24 * 60 * 60
    }

    /// The day's launch reconcile answered, either successfully or with a refused proof. An offline launch
    /// doesn't use up the day.
    public func markReconciled() {
        defaults.set(now(), forKey: reconciledKey)
    }

    // MARK: - notice of change (§6)

    private var seenKey: String { "den.recovery.seen.\(libraryID)" }
    private var lastSeen: String? { defaults.string(forKey: seenKey) }
    private func see(_ locator: String) { defaults.set(locator, forKey: seenKey) }

    // MARK: - redeeming (§8)

    public enum RedeemError: Error, Equatable {
        case mistyped, checksum, unknownCode, rateLimited(TimeInterval), unreadable, libraryMoved, libraryMissing
        case unreachable, cancelled
        /// The derivation didn't finish in time on this device (§3).
        case device

        public var message: String {
            switch self {
            case .mistyped: "That isn't a whole recovery code: it's 24 letters and digits, in six groups of four."
            case .checksum: "That code has a typo. Check it against where you kept it."
            case .unknownCode: "This code doesn't open a library. Check it for a typo; it may also have been replaced or "
                + "turned off."
            case .rateLimited(let seconds): "Too many tries. Try again in \(Int((seconds / 60).rounded(.up))) min."
            case .unreadable: "Den couldn't open what this code points to. Try again later."
            case .libraryMoved: "This code is out of date: the library's key was reset after it was made."
            case .libraryMissing: "The library this code opens is no longer on Den. A device that still holds it can put "
                + "it back."
            case .unreachable: "Couldn't reach Den. Check that this device is online."
            case .cancelled: "Opening the recovery code was cancelled."
            case .device: RecoveryKeeper.deviceCouldNot.redeem
            }
        }
    }

    // Each guard is a deliberate cancellation boundary between expensive or externally observable recovery steps.
    // swiftlint:disable cyclomatic_complexity
    /// Steps 1–4: the code read, derived and opened, and the library it opens read once. The library key, or why not.
    public nonisolated static func redeem(_ text: String, http: any HTTPClient,
                                          baseURL: URL) async -> Result<Data, RedeemError> {
        let data: String
        switch RecoveryCode.read(text) {
        case .success(let read): data = read
        case .failure(.checksum): return .failure(.checksum)
        case .failure(.mistyped): return .failure(.mistyped)
        }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        guard let derived = await deriveToRedeem(data) else { return .failure(.device) }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let sealed: String
        let opened = await RecoveryClient(http: http, baseURL: baseURL, keys: nil).open(locator: derived.locator)
        guard !Task.isCancelled else { return .failure(.cancelled) }
        switch opened {
        case .sealed(let value): sealed = value
        case .unknown: return .failure(.unknownCode)
        case .rateLimited(let seconds): return .failure(.rateLimited(seconds))
        case .failed: return .failure(.unreachable)
        }
        guard let key = RecoveryCode.open(sealed, with: derived) else { return .failure(.unreadable) }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        if let refused = await readLibrary(key, http: http, baseURL: baseURL) { return .failure(refused) }
        guard !Task.isCancelled else { return .failure(.cancelled) }
        return .success(key)
    }
    // swiftlint:enable cyclomatic_complexity

    /// Step 2's derivation, or nil when this device couldn't finish it (§3); any other failure is logged.
    private nonisolated static func deriveToRedeem(_ data: String) async -> RecoveryCode.Derived? {
        do {
            return try await timedDerive(data, op: "redeem")
        } catch {
            if !(error is DeriveTimedOut) { DenLog.shared.error(.library, "recovery: the code couldn't be derived: \(DenLog.errorClass(error))") }
            return nil
        }
    }

    /// Step 4: the library the key opens, read once. Why it can't be, or nil when it can.
    private nonisolated static func readLibrary(_ key: Data, http: any HTTPClient, baseURL: URL) async -> RedeemError? {
        guard !Task.isCancelled else { return .cancelled }
        let keys = LibraryWire.Keys(libraryKey: .init(data: key))
        do {
            let page = try await LibraryLogClient(http: http, baseURL: baseURL, keys: keys).changes(since: 0, limit: 1)
            guard !Task.isCancelled else { return .cancelled }
            return page.missing ? .libraryMissing : nil
        } catch LibraryLogClient.LogError.libraryMoved {
            return .libraryMoved
        } catch {
            return Task.isCancelled ? .cancelled : .unreachable
        }
    }
}
