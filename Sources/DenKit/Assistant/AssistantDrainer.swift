import Foundation

/// The rows an assistant's request is checked against (den-spec wire/assistant-v1.md §5), as this device last read
/// them, with this device's own records (§6 *The device's own records*).
public struct AssistantRowSet: Sendable, Equatable {
    /// `set:assistant`: the drop-box keys.
    public var assistant: SettingsRow?
    /// `set:assistant-grants`.
    public var grants: SettingsRow?
    /// `set:assistant-applied`.
    public var applied: SettingsRow?
    /// `set:assistant-read`: the connections that may read the library (§15).
    public var read: SettingsRow?
    /// `set:assistant-play`: the connections that may play on the TV (§16).
    public var play: SettingsRow?
    /// Every grant this device has seen revoked or revoked itself.
    public var localRevoked: Set<String>
    /// Every applied entry this device recorded or read, by request id.
    public var localApplied: [String: ConfigValue]

    public init(assistant: SettingsRow? = nil, grants: SettingsRow? = nil, applied: SettingsRow? = nil,
                read: SettingsRow? = nil, play: SettingsRow? = nil, localRevoked: Set<String> = [],
                localApplied: [String: ConfigValue] = [:]) {
        self.assistant = assistant
        self.grants = grants
        self.applied = applied
        self.read = read
        self.play = play
        self.localRevoked = localRevoked
        self.localApplied = localApplied
    }
}

/// What draining needs of the library log: a read to its head, the rows, and the device's records.
public protocol AssistantRows: Sendable {
    /// What the rows say about assistants, locally: the drain asks nothing of den-edge without a live write grant.
    func assistantActivity(now: Date) async -> AssistantActivity
    /// A read of the log; true only when it reached the head in this pass (§6 *Draining*).
    func pullToHead() async -> Bool
    /// The rows as last read. Reading them records what they show of revocations and applied requests.
    func assistantRows(now: Date) async -> AssistantRowSet
    /// Record an applied request, as `assistant_open` accepted it: into the device's applied set at once, and into
    /// `set:assistant-applied` with a fresh stamp in the next push — the same batch as the request's effect (§6).
    func recordApplied(setting: String, value: ConfigValue, now: Date) async -> Bool
    /// Drop the named entries from the device's applied set and from `set:assistant-applied` (§5).
    func removeApplied(_ ids: [String], now: Date) async -> Bool
    /// Send what is pending to den-edge, so an acknowledged request's effect and record have reached it.
    func flush() async
}

/// A household split into profiles, drained as den-spec assistant-v1 §15 publishes it: the connection rows — the
/// drop-box keys, grants, read and play records, and this device's revocations — stay whole household rows
/// (profiles-v1 §6.1), so they open and check the household's queue; `set:assistant-applied` and the records of what
/// this device applied are Owner's (§6.1), as are the request's effects (§4: assistant activity targets Owner). The
/// queue and the library id it is sealed for are still the household's: the library the connection was made for.
public struct SplitHouseholdAssistantRows: AssistantRows {
    private let household: any AssistantRows
    private let owner: any AssistantRows

    public init(household: any AssistantRows, owner: any AssistantRows) {
        self.household = household
        self.owner = owner
    }

    public func assistantActivity(now: Date) async -> AssistantActivity {
        await household.assistantActivity(now: now)
    }

    /// Both logs: a revocation in the household's, an entry applied in Owner's.
    public func pullToHead() async -> Bool {
        let household = await household.pullToHead()
        let owner = await owner.pullToHead()
        return household && owner
    }

    public func assistantRows(now: Date) async -> AssistantRowSet {
        var set = await household.assistantRows(now: now)
        let lists = await owner.assistantRows(now: now)
        set.applied = lists.applied
        set.localApplied = lists.localApplied
        set.localRevoked.formUnion(lists.localRevoked)
        return set
    }

    public func recordApplied(setting: String, value: ConfigValue, now: Date) async -> Bool {
        await owner.recordApplied(setting: setting, value: value, now: now)
    }

    public func removeApplied(_ ids: [String], now: Date) async -> Bool {
        await owner.removeApplied(ids, now: now)
    }

    /// Owner's log carries the effects and the applied entries.
    public func flush() async {
        await owner.flush()
    }
}

/// What performing a request made of the title, for the notice the app shows.
public struct AssistantPerformed: Sendable, Equatable {
    public let title: String?
    /// Why the TV did not do what was asked, for a reason of its own (a parental limit, a trailer that does not
    /// exist). The request is handled all the same — recorded, so a replay is refused, and acknowledged.
    public let refusal: String?

    public init(title: String? = nil, refusal: String? = nil) {
        self.title = title
        self.refusal = refusal
    }
}

/// Performs an accepted request through the path a person's own tap on that title takes, as of the request's time,
/// so the library's write, tracker delivery and the removals latch apply unchanged (§6 *Performing*).
@MainActor
public protocol AssistantEffects {
    /// Non-nil only after the requested state is durable, already durably satisfied as of the request, or explicitly
    /// refused as `AssistantPerformed.refusal`. Nil for storage refusal, stale authority, cancellation, a failed
    /// cascade, or a title that cannot be named: the request is neither recorded nor acknowledged and is delivered
    /// again.
    func perform(_ action: AssistantAction, at: Date) async -> AssistantPerformed?
    /// As `perform(_:at:)`, for a request the TV reports results of (den-spec play-results-v1): `results` is that
    /// request's reporter, which a play path sends `preparing` and `failed` through and hands to the player it makes.
    /// Nil for a request with no results to send.
    func perform(_ action: AssistantAction, at: Date, results: PlayResultReporter?) async -> AssistantPerformed?
}

extension AssistantEffects {
    public func perform(_ action: AssistantAction, at: Date, results: PlayResultReporter?) async -> AssistantPerformed? {
        await perform(action, at: at)
    }
}

/// Drains the library's assistant queue (den-spec wire/assistant-v1.md §6, §9): opens each request with den-core,
/// performs the accepted ones, records them, and acknowledges what it has handled. The TV is the always-on drainer.
@MainActor
public final class AssistantDrainer {
    /// A request that was performed, for the quiet notice the app shows.
    public struct Applied: Sendable, Equatable {
        public let action: AssistantAction
        /// The assistant's name as the grant gave it; nil when the grant row has none to read.
        public let client: String?
        /// The title's name, when it could be resolved.
        public let title: String?
        /// Why the TV did not do it, when it refused for a reason of its own.
        public let refusal: String?

        public init(action: AssistantAction, client: String?, title: String?, refusal: String? = nil) {
            self.action = action
            self.client = client
            self.title = title
            self.refusal = refusal
        }
    }

    /// How long a den-edge without the queue is left alone.
    static let unsupportedPause: TimeInterval = 60 * 60
    /// Applied entries are pruned at most this often (§5).
    static let pruneInterval: TimeInterval = 24 * 60 * 60

    public var onApplied: ((Applied) -> Void)?

    private let client: AssistantClient
    private let rows: any AssistantRows
    private let effects: any AssistantEffects
    private let libraryID: String
    private let device: String
    private let queue: AssistantQueue
    private let lane: () -> AssistantLane?
    private let awakeSince: () -> Date
    private let results: PlayResults?
    private let now: () -> Date
    private var pausedUntil: Date?
    private var lastPrune: Date?

    /// `queue` is the library's (every device) or the TV's (only a TV, while Den is in front: §16). `lane` is this TV's
    /// own lane of the TV queue (§16 *TV lanes*), read at every drain so a new name or play key takes at once; nil
    /// drains the shared TV queue. `awakeSince` is when the TV last woke or came to the foreground; a play made before
    /// it is stale, however recent. `results` is where a TV's play requests report what became of them (den-spec
    /// play-results-v1); the TV queue only, and only for a lane that advertised results to den-edge.
    public init(client: AssistantClient, rows: any AssistantRows, effects: any AssistantEffects, libraryID: String,
                device: String, queue: AssistantQueue = .library, lane: @escaping () -> AssistantLane? = { nil },
                awakeSince: @escaping () -> Date = { .distantPast }, results: PlayResults? = nil,
                now: @escaping () -> Date = Date.init) {
        self.client = client
        self.rows = rows
        self.effects = effects
        self.libraryID = libraryID
        self.device = device
        self.queue = queue
        self.lane = lane
        self.awakeSince = awakeSince
        self.results = results
        self.now = now
    }

    /// One drain. True when it handled a request that was news, so the poll goes round again at once; false when
    /// the queue was empty or nothing could be handled, so the poll keeps its own cadence.
    @discardableResult
    public func drain(wait: Int? = nil) async -> Bool {
        await poll(wait: wait) == .changed
    }

    /// One drain, as the held poll paces it (`HeldPoll.Outcome`): `.changed` when it handled a request that was
    /// news; `.quiet` for an empty answer to a held drain; `.unheld` when nothing was asked (paused, no live grant
    /// or play record, no queue at this den-edge) or only replays came back; `.failed` when the drain failed or the
    /// library log couldn't be read to its head, so the requests wait.
    public func poll(wait: Int? = nil) async -> HeldPoll.Outcome {
        if let pausedUntil, now() < pausedUntil { return .unheld }
        // No live grant, no request: a library nobody has connected an assistant to costs nothing here. The TV's queue
        // is drained only for a live play record (§16); the library's for a live write grant.
        let activity = await rows.assistantActivity(now: now())
        guard !Task.isCancelled else { return .cancelled }
        guard queue == .tv ? activity.plays : activity.writes else { return .unheld }
        if queue == .library { await pruneIfDue() }
        // One lane for the whole drain: what is acknowledged is what was drained.
        let lane = queue == .tv ? lane() : nil
        switch await client.drain(queue: queue, lane: lane, wait: wait) {
        case .unsupported:
            DenLog.shared.notice(.library, "assistant: den-edge has no assistant queue — not asking again for an hour")
            pausedUntil = now().addingTimeInterval(Self.unsupportedPause)
            return .unheld
        case .unavailable:
            return .failed
        case .failed(let retryAfter):
            if let retryAfter { pausedUntil = now().addingTimeInterval(retryAfter) }
            return Task.isCancelled ? .cancelled : .failed
        case .messages(let messages):
            guard !Task.isCancelled else { return .cancelled }
            guard !messages.isEmpty else { return wait == nil ? .unheld : .quiet }
            return await handle(messages, lane: lane)
        }
    }

    /// Handle the messages by request time, then by `seq`, and acknowledge up to the seq before the lowest message
    /// left queued — one that could not be performed or recorded, or is `from_future` — or up to the last one. A
    /// message handled past that point is delivered again and refused as a replay.
    private func handle(_ messages: [AssistantMessage], lane: AssistantLane?) async -> HeldPoll.Outcome {
        // The rows must be current before a request is judged against them (§6 *Draining*).
        guard await rows.pullToHead() else {
            DenLog.shared.info(.library, "assistant: the library log wasn't read to its head — \(messages.count) waiting")
            return Task.isCancelled ? .cancelled : .failed
        }
        var queued: [Int] = []
        var applied = false
        var news = false
        for message in await ordered(messages) {
            guard !Task.isCancelled else { return news ? .changed : .cancelled }
            let dealt = await open(message)
            switch dealt {
            case .applied: applied = true; news = true
            case .rejected: news = true
            case .replay: break
            case .queued: queued.append(message.seq)
            }
        }
        let ceiling = queued.min().map { $0 - 1 } ?? messages.map(\.seq).max() ?? 0
        if let first = messages.map(\.seq).min(), ceiling >= first {
            if applied { await rows.flush() }
            await client.acknowledge(upTo: ceiling, queue: queue, lane: lane)
        }
        // A drain that answered with messages wasn't held, so replays and requests left queued are no held quiet.
        return news ? .changed : .unheld
    }

    /// Accepted requests by `at`, then `seq`; the ones that don't open as accepts come first, by `seq`.
    private func ordered(_ messages: [AssistantMessage]) async -> [AssistantMessage] {
        let set = await rows.assistantRows(now: now())
        let keyed = messages.map { message -> (message: AssistantMessage, at: Int64) in
            guard case .accept(let accept)? = try? opened(message, set).outcome else { return (message, .min) }
            return (message, accept.at)
        }
        return keyed.sorted { ($0.at, $0.message.seq) < ($1.at, $1.message.seq) }.map(\.message)
    }

    private func opened(_ message: AssistantMessage, _ set: AssistantRowSet) throws -> AssistantOpened {
        try SyncCore.assistantOpen(library: libraryID, device: device, sealed: message.sealed, rows: set, queue: queue,
                                   awakeSince: awakeSince(), now: now())
    }

    private enum Dealt: Equatable {
        /// Performed and recorded.
        case applied
        /// Refused, and to be acknowledged.
        case rejected
        /// Refused as already applied: delivered again after a neighbour that stayed queued, and no news.
        case replay
        /// Neither performed nor refused; it stays queued and is tried again.
        case queued
    }

    private func open(_ message: AssistantMessage) async -> Dealt {
        let set = await rows.assistantRows(now: now())
        guard !Task.isCancelled else { return .queued }
        let opened: AssistantOpened
        do {
            opened = try self.opened(message, set)
        } catch {
            DenLog.shared.error(.library, "assistant: den-core couldn't read a request: \(DenLog.errorClass(error))")
            return .queued
        }
        switch opened.outcome {
        case .reject(let reason):
            // The reason alone: never the request's content.
            if reason == "from_future" {
                DenLog.shared.error(.library, "assistant: a request is more than 5 minutes ahead of this TV's clock — "
                                    + "either clock is wrong. It stays queued and applies once they agree")
                return .queued
            }
            DenLog.shared.info(.library, "assistant: rejected \(reason)")
            return reason == "replay" ? .replay : .rejected
        case .accept(let accept):
            guard let action = AssistantAction(op: accept.op, args: accept.args) else {
                DenLog.shared.error(.library, "assistant: accepted \(accept.op) is no action this build performs")
                return .queued
            }
            let at = Date(timeIntervalSince1970: (Double(accept.stamp.t) + 0.5) / 1000)   // the half keeps the millisecond
            guard !Task.isCancelled else { return .queued }
            guard let performed = await effects.perform(action, at: at, results: reporter(for: accept.id)) else {
                DenLog.shared.info(.library, "assistant: \(accept.op) couldn't be performed yet — it stays queued")
                return .queued
            }
            // Once the external effect landed, cancellation must not turn it back into queued work: that would
            // perform it again on the next drain. Finish the small durable receipt in a fresh task whose cancellation
            // state is independent of the profile runtime that owned this drain.
            let recorded = await Task { @MainActor [rows, now] in
                await rows.recordApplied(setting: accept.setting, value: accept.value, now: now())
            }.value
            guard recorded else {
                DenLog.shared.error(.library, "assistant: \(accept.op) was performed but not recorded — it stays queued")
                return .queued
            }
            DenLog.shared.info(.library, "assistant: applied \(accept.op) \(action.title.type.rawValue):\(action.title.id) "
                               + "grant=\(accept.grant.prefix(8))")
            onApplied?(Applied(action: action, client: Self.clientName(grant: accept.grant, in: set.grants),
                               title: performed.title, refusal: performed.refusal))
            return .applied
        }
    }

    /// Only a lane drain advertises results, and only a request den-core accepted has an id to trust.
    private func reporter(for requestID: String) -> PlayResultReporter? {
        queue == .tv && lane() != nil ? results?.reporter(for: requestID) : nil
    }

    /// The assistant's name from its grant, for the notice. Best effort: the grant already passed den-core's checks.
    static func clientName(grant: String, in row: SettingsRow?) -> String? {
        guard case .string(let json)? = row?.values[grant]?.value,
              case .object(let fields)? = try? JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)),
              case .string(let name)? = fields["client"] else { return nil }
        return name
    }

    /// Entries whose request is too old to be replayed guard nothing, so they go — at most once a day.
    private func pruneIfDue() async {
        if let lastPrune, now().timeIntervalSince(lastPrune) < Self.pruneInterval { return }
        let set = await rows.assistantRows(now: now())
        // A log not read yet has no row to prune: ask again at the next drain rather than wait a day.
        guard set.applied != nil else { return }
        lastPrune = now()
        do {
            let stale = try SyncCore.assistantPrune(applied: set.applied, localApplied: set.localApplied, now: now())
            guard !stale.isEmpty else { return }
            if await rows.removeApplied(stale, now: now()) {
                DenLog.shared.info(.library, "assistant: pruned \(stale.count) applied entries")
            } else {
                lastPrune = nil   // not written: asked again with the next drain
            }
        } catch {
            DenLog.shared.error(.library, "assistant: pruning the applied entries failed: \(DenLog.errorClass(error))")
        }
    }
}
