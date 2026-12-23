import Foundation

/// One addon's reply to a stream lookup, as den-core's `source_outcome` reads it.
enum SourceReply: Sendable {
    case answered(AddonStreamsResult)
    /// The addon answered, but requires a newer source-presentation contract than this client supports.
    case sourcePresentationUpdateRequired(address: String)
    /// No usable answer: a network error, a non-2xx, an unreadable body, or a cancelled request.
    case errored(address: String)
    /// Our own per-request timer ran out: the addon is up and its search is slow.
    case timedOut(address: String)
}

/// den-core's verdict on a title's source lookup (`source_outcome`). Swift gathers the replies and maps
/// the verdict onto the screens' states; what the replies mean is decided only in den-core, for every client.
struct SourceVerdict: Decodable, Equatable {
    enum Result: String, Decodable {
        case live, partial, degraded
        case staleHeld = "stale_held"
        case confirmedEmpty = "confirmed_empty"
        case failedRetryable = "failed_retryable"
        case noIMDb = "no_imdb"
    }

    struct Caveat: Decodable, Equatable {
        let staleSince: Int64?
        let missing: Int
        let late: Int
        let failedAddons: Int

        enum CodingKeys: String, CodingKey {
            case missing, late
            case staleSince = "stale_since"
            case failedAddons = "failed_addons"
        }

        var listCaveat: StreamListCaveat {
            StreamListCaveat(staleSince: staleSince.map { Date(timeIntervalSince1970: Double($0) / 1000) },
                             unansweredSources: missing, lateSources: late, failedAddons: failedAddons)
        }
    }

    let result: Result
    let scope: SourceFailureScope?
    let actions: [String]
    let caveat: Caveat?
    let mayMarkUnavailable: Bool

    enum CodingKeys: String, CodingKey {
        case result, scope, actions, caveat
        case mayMarkUnavailable = "may_mark_unavailable"
    }

    enum IMDb: String { case resolved, missing, lookupFailed = "lookup_failed" }

    static func evaluate(imdb: IMDb, replies: [SourceReply] = []) throws -> SourceVerdict {
        try SyncCore.call(["op": .string("source_outcome"), "imdb": .string(imdb.rawValue),
                           "replies": .array(replies.map(\.wire))])
    }
}

/// Provider-neutral scope for a degraded source lookup. Detailed upstream reasons stay diagnostics/display text.
public enum SourceFailureScope: String, Sendable, Equatable, Decodable {
    case source, service, session
}

extension SourceReply {
    var wire: JSONValue {
        switch self {
        case .errored, .sourcePresentationUpdateRequired: return .object(["reply": .string("errored")])
        case .timedOut: return .object(["reply": .string("timed_out")])
        case .answered(let result):
            var reply: [String: JSONValue] = ["reply": .string("answered"),
                                              "streams": .number(Double(result.streams.count))]
            if let reason = result.degradedReason { reply["degraded"] = .string(reason) }
            if let answer = result.answer {
                var wire: [String: JSONValue] = ["kind": .string(answer.kind.rawValue),
                                                 "missing": .number(Double(answer.unansweredSources)),
                                                 "late": .number(Double(answer.lateSources))]
                if let built = answer.outageBuiltAt {
                    wire["outage_built_at"] = .number((built.timeIntervalSince1970 * 1000).rounded(.down))
                }
                reply["answer"] = .object(wire)
            }
            return .object(reply)
        }
    }
}

/// How long a source lookup has waited (den-core `source_wait`): `loading`, then "taking longer than usual", then
/// the deadline, where the client stops waiting and offers Retry.
public enum SourceWaitPhase: String, Sendable, Equatable, Decodable {
    case loading, slow, deadline
}

struct SourceWaitDecision: Decodable, Equatable {
    let phase: SourceWaitPhase
    let nextMs: UInt64?
    let retryInMs: UInt64?

    enum CodingKeys: String, CodingKey {
        case phase
        case nextMs = "next_ms"
        case retryInMs = "retry_in_ms"
    }

    static func evaluate(elapsedMs: UInt64, attempt: Int, onlineRestored: Bool = false,
                         jitter: Double) throws -> SourceWaitDecision {
        try SyncCore.call(["op": .string("source_wait"), "elapsed_ms": .number(Double(elapsedMs)),
                           "attempt": .number(Double(attempt)), "online_restored": .bool(onlineRestored),
                           "jitter": .number(jitter)])
    }
}

/// How a lookup that a viewer waits on ended.
public enum SourceLookupEnd<Value: Sendable>: Sendable {
    case answered(Value)
    /// den-core's deadline passed first. The lookup was cancelled, so its requests are aborted, not just ignored.
    case deadline
}

/// Times one source lookup by den-core's wait policy. The clock is injected so the policy is tested without
/// sleeping; production sleeps for real. Each phase is reported once, as it begins — the "taking longer" notice
/// is announced once, never ticked.
public struct SourceWaitTimer: Sendable {
    public typealias Sleep = @Sendable (Duration) async throws -> Void
    /// The clock every wait of this policy sleeps on, including the automatic retry's delay.
    public let sleep: Sleep
    private let jitter: @Sendable () -> Double

    public init(sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
                jitter: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }) {
        self.sleep = sleep
        self.jitter = jitter
    }

    /// Run `lookup` until it answers or the deadline passes. `attempt` is 0 for a lookup's first request (a
    /// viewer's Retry is a new lookup) and 1 for its one automatic retry.
    public func run<Value: Sendable>(attempt: Int,
                                     onPhase: @escaping @MainActor @Sendable (SourceWaitPhase) -> Void,
                                     lookup: @escaping @Sendable () async -> Value) async -> SourceLookupEnd<Value> {
        let jitter = self.jitter
        let sleep = self.sleep
        let end = FirstEnd<Value>()
        let work = Task { await lookup() }
        let clock = Task {
            var elapsed: UInt64 = 0
            while !Task.isCancelled {
                let wait: SourceWaitDecision
                do {
                    wait = try SourceWaitDecision.evaluate(elapsedMs: elapsed, attempt: attempt, jitter: jitter())
                } catch {
                    // Without the policy there is no deadline to keep; the lookup's own transport bound ends it.
                    DenLog.shared.error(.addon, "sources: den-core refused the wait policy")
                    return
                }
                await onPhase(wait.phase)
                guard let next = wait.nextMs else {
                    // Answer at the deadline even if the lookup is slow to honour its cancellation.
                    work.cancel()
                    end.give(.deadline)
                    return
                }
                do { try await sleep(.milliseconds(next)) } catch { return }
                elapsed += next
            }
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                end.wait(continuation)
                Task {
                    let value = await work.value
                    // Stop the clock before answering, so no timer of this lookup outlives its answer.
                    clock.cancel()
                    end.give(.answered(value))
                }
            }
        } onCancel: {
            // The caller has gone: abort the lookup, and return once it has let go of its requests.
            work.cancel()
            clock.cancel()
        }
    }

    /// Resumes the waiting caller once, with whichever end comes first.
    private final class FirstEnd<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<SourceLookupEnd<Value>, Never>?
        private var given: SourceLookupEnd<Value>?

        func wait(_ waiting: CheckedContinuation<SourceLookupEnd<Value>, Never>) {
            let ready: SourceLookupEnd<Value>? = lock.withLock {
                if let given { return given }
                continuation = waiting
                return nil
            }
            if let ready { waiting.resume(returning: ready) }
        }

        func give(_ value: SourceLookupEnd<Value>) {
            let waiting: CheckedContinuation<SourceLookupEnd<Value>, Never>? = lock.withLock {
                guard given == nil else { return nil }
                given = value
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: value)
        }
    }

    /// The delay before the one automatic retry once connectivity returns, or nil when the lookup has had it.
    public func automaticRetryDelay(attempt: Int) -> Duration? {
        do {
            let wait = try SourceWaitDecision.evaluate(elapsedMs: 0, attempt: attempt, onlineRestored: true,
                                                       jitter: jitter())
            return wait.retryInMs.map { .milliseconds($0) }
        } catch {
            DenLog.shared.error(.addon, "sources: den-core refused the wait policy")
            return nil
        }
    }
}
