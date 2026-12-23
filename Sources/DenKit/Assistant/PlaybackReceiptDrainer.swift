import Foundation

public struct PlaybackReceiptRowSet: Sendable, Equatable {
    public var assistant: SettingsRow?
    public var applied: SettingsRow?
    public var localApplied: [String: ConfigValue]

    public init(assistant: SettingsRow? = nil, applied: SettingsRow? = nil,
                localApplied: [String: ConfigValue] = [:]) {
        self.assistant = assistant
        self.applied = applied
        self.localApplied = localApplied
    }
}

public protocol PlaybackReceiptRows: Sendable {
    func pullToHead() async -> Bool
    func playbackReceiptRows() async -> PlaybackReceiptRowSet
    func recordPlaybackReceipt(setting: String, value: ConfigValue, now: Date) async -> Bool
    /// Read the replay marker back from its durable store. A successful write alone must never make the host
    /// announce recovery or let Edge discard the only copy of a completion.
    func containsPlaybackReceipt(setting: String, value: ConfigValue) async throws -> Bool
    func flush() async
}

public struct SplitHouseholdPlaybackReceiptRows: PlaybackReceiptRows {
    private let household: any PlaybackReceiptRows
    private let owner: any PlaybackReceiptRows

    public init(household: any PlaybackReceiptRows, owner: any PlaybackReceiptRows) {
        self.household = household
        self.owner = owner
    }

    public func pullToHead() async -> Bool {
        let householdReached = await household.pullToHead()
        let ownerReached = await owner.pullToHead()
        return householdReached && ownerReached
    }

    public func playbackReceiptRows() async -> PlaybackReceiptRowSet {
        var rows = await household.playbackReceiptRows()
        let effects = await owner.playbackReceiptRows()
        rows.applied = effects.applied
        rows.localApplied = effects.localApplied
        return rows
    }

    public func recordPlaybackReceipt(setting: String, value: ConfigValue, now: Date) async -> Bool {
        await owner.recordPlaybackReceipt(setting: setting, value: value, now: now)
    }

    public func containsPlaybackReceipt(setting: String, value: ConfigValue) async throws -> Bool {
        try await owner.containsPlaybackReceipt(setting: setting, value: value)
    }

    public func flush() async { await owner.flush() }
}

public struct PlaybackReceiptEffect: Sendable, Equatable {
    public let title: MediaIdentifier
    public let season: Int?
    public let episode: Int?
    public let progress: Double
    public let seconds: Double
    public let endedAt: Date
}

@MainActor
public protocol PlaybackReceiptEffects: Sendable {
    /// Apply through the ordinary local progress path. False leaves the receipt queued for another attempt.
    func apply(_ receipt: PlaybackReceiptEffect) async -> Bool
}

public enum PlaybackReceiptFailure: Equatable, Sendable {
    case dropbox
    case transport
    case localRead
    case effect
    case persistence
    case durableReadback
    case acknowledgement
}

public enum PlaybackReceiptDrainOutcome: Equatable, Sendable {
    case empty
    case completed
    case alreadyApplied
    case rejected
    case pending(PlaybackReceiptFailure)
    case cancelled
    case unsupported
    case unavailable
}

/// Bounded, display-safe state shared by the Apple hosts. It carries no receipt, media, decoder, or player data.
public enum PlaybackReceiptRecoveryState: Equatable, Sendable {
    case idle
    case pending
    case failed
    case recovered

    public static func resolved(_ outcome: PlaybackReceiptDrainOutcome, retry: Bool) -> Self {
        switch outcome {
        case .pending: .failed
        case .completed, .alreadyApplied: retry ? .recovered : .idle
        case .empty, .rejected, .unsupported, .unavailable, .cancelled: .idle
        }
    }
}

/// Opens Edge's ciphertext on-device and applies its progress through the same path as the local player.
@MainActor
public final class PlaybackReceiptDrainer {
    private let client: AssistantClient
    private let rows: any PlaybackReceiptRows
    private let effects: any PlaybackReceiptEffects
    private let libraryID: String
    private let device: String
    private let now: () -> Date
    private let isCurrent: @MainActor () -> Bool
    private var pausedUntil: Date?

    public init(client: AssistantClient, rows: any PlaybackReceiptRows, effects: any PlaybackReceiptEffects,
                libraryID: String, device: String, now: @escaping () -> Date = Date.init,
                isCurrent: @escaping @MainActor () -> Bool = { true }) {
        self.client = client
        self.rows = rows
        self.effects = effects
        self.libraryID = libraryID
        self.device = device
        self.now = now
        self.isCurrent = isCurrent
    }

    @discardableResult
    public func drain(wait: Int? = nil) async -> Bool {
        switch await drainOutcome(wait: wait) {
        case .completed, .alreadyApplied, .rejected: true
        default: false
        }
    }

    /// One bounded attempt. `retry` bypasses only the local Retry-After hold and never starts a loop.
    public func drainOutcome(wait: Int? = nil, retry: Bool = false) async -> PlaybackReceiptDrainOutcome {
        guard !Task.isCancelled, isCurrent() else { return .cancelled }
        if !retry, let pausedUntil, now() < pausedUntil { return .pending(.transport) }
        switch await client.drainPlaybackReceipts(wait: wait) {
        case .unsupported:
            pausedUntil = now().addingTimeInterval(AssistantDrainer.unsupportedPause)
            return .unsupported
        case .unavailable:
            return .unavailable
        case .failed(let retryAfter):
            if let retryAfter { pausedUntil = now().addingTimeInterval(retryAfter) }
            return Task.isCancelled || !isCurrent() ? .cancelled : .pending(.transport)
        case .messages(let messages):
            guard !Task.isCancelled, isCurrent() else { return .cancelled }
            guard !messages.isEmpty else { return .empty }
            guard await rows.pullToHead() else { return .pending(.localRead) }
            guard !Task.isCancelled, isCurrent() else { return .cancelled }
            return await handle(messages)
        }
    }

    private func handle(_ messages: [AssistantMessage]) async -> PlaybackReceiptDrainOutcome {
        var queued: [Int] = []
        var failure: PlaybackReceiptFailure?
        var applied = false
        var replayed = false
        var rejected = false
        for message in messages.sorted(by: { $0.seq < $1.seq }) {
            guard !Task.isCancelled, isCurrent() else { return .cancelled }
            switch await open(message) {
            case .applied: applied = true
            case .rejected: rejected = true
            case .replay: replayed = true
            case .queued(let reason):
                queued.append(message.seq)
                failure = failure ?? reason
            }
        }
        let ceiling = queued.min().map { $0 - 1 } ?? messages.map(\.seq).max() ?? 0
        if let first = messages.map(\.seq).min(), ceiling >= first, isCurrent() {
            if applied { await rows.flush() }
            guard !Task.isCancelled, isCurrent() else { return .cancelled }
            guard await client.acknowledgePlaybackReceipts(upTo: ceiling) else {
                return .pending(.acknowledgement)
            }
        }
        if let failure { return .pending(failure) }
        if applied { return .completed }
        if replayed { return .alreadyApplied }
        return rejected ? .rejected : .empty
    }

    private enum Dealt {
        case applied, rejected, replay
        case queued(PlaybackReceiptFailure)
    }

    private func open(_ message: AssistantMessage) async -> Dealt {
        guard isCurrent() else { return .queued(.localRead) }
        let set = await rows.playbackReceiptRows()
        guard isCurrent() else { return .queued(.localRead) }
        let opened: SyncCore.PlaybackReceiptOpened
        do {
            opened = try SyncCore.playbackReceiptOpen(library: libraryID, device: device, sealed: message.sealed,
                                                      rows: set, now: now())
        } catch {
            DenLog.shared.error(.library, "playback receipt: den-core couldn't open one: \(DenLog.errorClass(error))")
            return .queued(.localRead)
        }
        if let reason = opened.reject {
            if reason == "from_future" { return .queued(.localRead) }
            return reason == "replay" ? .replay : .rejected
        }
        guard let accept = opened.accept else { return .queued(.localRead) }
        let effect = PlaybackReceiptEffect(
            title: MediaIdentifier(accept.title.id, accept.title.type), season: accept.season,
            episode: accept.episode, progress: accept.write.value, seconds: accept.write.seconds,
            endedAt: Date(timeIntervalSince1970: Double(accept.endedAt) / 1000)
        )
        guard isCurrent() else { return .queued(.effect) }
        guard await effects.apply(effect) else { return .queued(.effect) }
        guard isCurrent() else { return .queued(.persistence) }
        let recorded = await Task { @MainActor [rows, now] in
            await rows.recordPlaybackReceipt(setting: accept.setting, value: accept.value, now: now())
        }.value
        guard recorded else { return .queued(.persistence) }
        guard isCurrent() else { return .queued(.durableReadback) }
        do {
            guard try await rows.containsPlaybackReceipt(setting: accept.setting, value: accept.value) else {
                return .queued(.durableReadback)
            }
        } catch { return .queued(.durableReadback) }
        return isCurrent() ? .applied : .queued(.durableReadback)
    }
}
