import Foundation

/// Stops a tracker that is refusing everything from being asked hundreds of times a day.
///
/// A rejected API key answers every call identically and instantly, so each retry is a request that cannot
/// succeed — one device logged **436 failed reads and 58 failed writes in a single day** against an account
/// whose key had been revoked. That is pure noise: it buries real failures in the log, wastes the sync
/// window, and is exactly the traffic pattern a service throttles or bans for.
///
/// Deliberately narrow. Only a *terminal* answer — one that says the credential itself is not accepted —
/// opens the circuit; a timeout, a 5xx or a rate-limit is the service having a bad minute and must keep
/// retrying. And it always reopens on its own, because a key fixed on the website has no way to tell Den.
public actor TrackerCircuit {
    public static let shared = TrackerCircuit()

    /// How long a tracker is left alone after it refuses the credential.
    public static let cooldown: TimeInterval = 1800
    /// Statuses that mean "this credential is not accepted", as opposed to "not right now".
    public static func isTerminal(status: Int) -> Bool { status == 401 || status == 403 }

    private var openUntil: [TrackerID: Date] = [:]

    public init() {}

    /// Whether calls to this tracker should be attempted at all.
    public func isOpen(_ id: TrackerID, now: Date = Date()) -> Bool {
        guard let until = openUntil[id] else { return false }
        if now >= until {
            openUntil[id] = nil
            return false
        }
        return true
    }

    /// Record a refusal. Opens the circuit for `cooldown`.
    public func refused(_ id: TrackerID, status: Int, now: Date = Date(), log: DenLog = .shared) {
        guard Self.isTerminal(status: status) else { return }
        let alreadyOpen = openUntil[id].map { now < $0 } ?? false
        openUntil[id] = now.addingTimeInterval(Self.cooldown)
        guard !alreadyOpen else { return }
        log.error(.auth, "\(id.rawValue) refused the credential (HTTP \(status)) — pausing its requests for "
                  + "\(Int(Self.cooldown / 60)) min. Fix the key, or reconnect, to resume sooner.")
    }

    /// A call succeeded, so whatever was wrong isn't any more.
    public func succeeded(_ id: TrackerID) {
        openUntil[id] = nil
    }

    /// Test seam: forget everything.
    public func reset() { openUntil.removeAll() }
}
