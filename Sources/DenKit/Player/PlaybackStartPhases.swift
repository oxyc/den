import Foundation

/// Where one playback start's time went, as the `perf: play: start phases` device-log line.
///
/// The first-frame line gives one number; a start is four waits in a row, owned by different pieces, and
/// telling them apart from that number was guesswork. Each phase runs from one mark to the next, so they add
/// up to the total, and a missing mark prints `?` rather than borrowing a neighbour's time:
///
/// - `den`: Play to Den handing the source to the engine — the debrid wait for an uncached release, the ask
///   before opening a cached one (which is the addon minting the link the engine then reuses), and any earlier
///   sources that failed.
/// - `open`: the engine reaching the source and probing its streams.
/// - `display`: from the probe to the engine's session being built. On a VOD load that is the engine writing
///   the display criteria and waiting for the TV's HDMI mode switch; segment production already runs beside it.
///   With `criteria preset` noted, Den wrote the same criteria at Play (`DisplayCriteriaPreset`), so this is
///   only what was left of a switch that ran beside `den` and `open`.
/// - `segment`: from the session being built to the first frame — what is left of producing the first segment.
public struct PlaybackStartPhases: Sendable, Equatable {
    /// Den handed the source to the engine.
    public var opened: ContinuousClock.Instant?
    /// The engine had probed the source's streams.
    public var probed: ContinuousClock.Instant?
    /// The engine had built its playback session.
    public var sessionBuilt: ContinuousClock.Instant?
    /// How long the ask before opening a reported-cached source took, when one was made.
    public var askMs: Int?
    /// How long the debrid fetch of an uncached source was waited for, when it was.
    public var waitMs: Int?
    /// Den wrote display criteria at Play for the source that was opened last.
    public var criteriaPreset = false

    public init() {}

    /// The line, without the `perf:` prefix the logger adds.
    public func line(started: ContinuousClock.Instant, firstFrame: ContinuousClock.Instant) -> String {
        let marks = [started, opened, probed, sessionBuilt, firstFrame]
        let names = ["den", "open", "display", "segment"]
        let parts = names.indices.map { i -> String in
            guard let from = marks[i], let to = marks[i + 1], to >= from else { return "\(names[i]) ?" }
            return "\(names[i]) \(Self.milliseconds(from, to))"
        }
        var notes: [String] = []
        if let askMs { notes.append("ask \(askMs)") }
        if let waitMs { notes.append("wait \(waitMs)") }
        if criteriaPreset { notes.append("criteria preset") }
        return "play: start phases \(Self.milliseconds(started, firstFrame))ms — " + parts.joined(separator: ", ")
            + (notes.isEmpty ? "" : " (den: " + notes.joined(separator: ", ") + ")")
    }

    private static func milliseconds(_ from: ContinuousClock.Instant, _ to: ContinuousClock.Instant) -> Int {
        Perf.milliseconds(from.duration(to: to))
    }
}
