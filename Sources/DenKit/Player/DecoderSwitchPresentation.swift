/// The "Switching decoder…" cover's state for one exact engine load, shared by both native players.
///
/// The engine reports a software-path escalation as an event, and the cover holds until that path shows a frame
/// or the load settles another way. The backend object is reused across a source fallback and Change Release, so
/// a latch kept on the backend survived into the replacement: when the replacement started before the latch's
/// lazy settle read the intervening `.idle`, a replacement playing on the native route never met a clearing
/// condition and the cover stayed up over a healthy picture forever (#833). Each load now takes a token; stopping
/// or reloading replaces it, and an escalation carrying a retired token cannot arm the load that replaced it.
public struct DecoderSwitchPresentation: Sendable, Equatable {
    public private(set) var session: UInt64 = 0
    private var pendingSession: UInt64?

    public init() {}

    /// Start a new load (or end the current one): any switch in flight belongs to the load being left.
    @discardableResult
    public mutating func replaceSession() -> UInt64 {
        session &+= 1
        pendingSession = nil
        return session
    }

    /// An escalation arrived for the load holding `expectedSession`. Returns false when that load has been retired.
    @discardableResult
    public mutating func beginSwitch(for expectedSession: UInt64) -> Bool {
        guard expectedSession == session else { return false }
        pendingSession = expectedSession
        return true
    }

    /// Whether the cover should show. `settled` is the engine having shown the new path's first frame, or having
    /// failed, ended or gone idle; once settled the switch stays retired until another escalation.
    public mutating func isSwitching(settled: Bool) -> Bool {
        guard pendingSession == session else { pendingSession = nil; return false }
        if settled { pendingSession = nil }
        return !settled
    }
}
