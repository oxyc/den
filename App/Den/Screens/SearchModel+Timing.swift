import DenKit
import Foundation

/// What starts a text search and how long it takes to answer.
///
/// `scheduled` is the text the pending or last search is for and `started` the one a search actually began on,
/// so an edit that leaves the text the same, or a submit of text already searched, starts nothing new. The burst
/// is the keystrokes since the last search started: how many, whether any delivered more than one character at
/// once (dictation, a paste, a provisional string replaced), and a timing open since the latest one.
struct SearchInput {
    var scheduled: String?
    var started: String?
    /// When the running search first painted results.
    var firstResultsAt: ContinuousClock.Instant?
    /// When the running search settled: every detail its results waited on had landed.
    var detailsLandedAt: ContinuousClock.Instant?
    private(set) var keystrokes = 0
    private(set) var insertedAtOnce = false
    private(set) var timing: Perf.Span?
    private(set) var settledTiming: Perf.Span?

    mutating func note(_ old: String, _ new: String) {
        keystrokes += 1
        let oneCharacter = abs(new.count - old.count) <= 1 && (new.hasPrefix(old) || old.hasPrefix(new))
        if !oneCharacter { insertedAtOnce = true }
        // Measured from the LAST keystroke: what the viewer waits after they stop
        timing.map(Perf.discard)
        settledTiming.map(Perf.discard)
        timing = Perf.begin("search: keystroke to results")
        settledTiming = Perf.begin("search: keystroke to all details")
    }

    /// A snapshot of the running search was handled: `shown` when it put results on screen, `settled` when it was
    /// the last, with every detail landed.
    mutating func noteSnapshot(shown: Bool, settled: Bool) {
        if shown { firstResultsAt = firstResultsAt ?? .now }
        if settled { detailsLandedAt = .now }
    }

    /// This input as it stood, with the burst then begun afresh for the keystrokes that follow.
    mutating func takeBurst() -> SearchInput {
        defer { keystrokes = 0; insertedAtOnce = false; timing = nil; settledTiming = nil }
        return self
    }
}

extension SearchModel {
    /// `run()`, logged as two lines from the last keystroke, the typing pause included, with how the text arrived:
    /// `perf: search: keystroke to results` ends when the first results are on screen (cards by name, posters
    /// still arriving), and `perf: search: keystroke to all details` when every poster and detail has landed.
    func timedRun() async {
        let burst = input.takeBurst()
        let timing = burst.timing ?? Perf.begin("search: keystroke to results")
        let settledTiming = burst.settledTiming ?? Perf.begin("search: keystroke to all details")
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        input.started = text
        input.firstResultsAt = nil
        input.detailsLandedAt = nil
        await run()
        guard !Task.isCancelled else { Perf.discard(timing); return Perf.discard(settledTiming) }   // superseded: the newer query is timed
        var count = 0
        if case .loaded(let items) = state { count = items.count }
        let how = burst.insertedAtOnce ? "inserted at once (dictation or paste)" : "typed"
        let summary = "\(count) results · \(text.count) chars · \(burst.keystrokes) keystrokes, \(how)"
        // A search that showed nothing was "done" when it ended, so both lines still close.
        let shown = Perf.end(timing, at: input.firstResultsAt ?? .now, "\(summary)\(input.firstResultsAt == nil ? " · none shown" : "")")
        Perf.end(settledTiming, at: input.detailsLandedAt ?? .now, summary)
        PerformanceAudit.report(journey: .navigation, stage: .content, route: .search, durationMs: shown)
    }

    /// The keyboard's search key (and a query handed over by a deep link): search now, unless this text has
    /// already been searched — dictation commonly submits the words it has just typed.
    func submitSearch() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != input.started || isBrowsing else { return }
        searchTask?.cancel()
        input.scheduled = trimmed
        searchTask = Task { [weak self] in await self?.timedRun() }
    }
}
