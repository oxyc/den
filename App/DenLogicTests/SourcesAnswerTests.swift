import DenKit
import Foundation
import Testing
@testable import Den

/// Which state and copy the Sources screen lands on for each kind of answer. "No sources" is a claim that
/// every source was asked; anything short of that must not say it.
@MainActor
@Suite("Sources screen — answer kind")
struct SourcesAnswerTests {
    struct FixedSources: SourcesProviding {
        let result: SourcesResolution
        func sources(for id: MediaIdentifier) async -> [RankedStream] { [] }
        func availability(for id: MediaIdentifier) async -> StreamAvailabilityState { .unknown }
        func resolveSources(for id: MediaIdentifier) async -> SourcesResolution { result }
    }

    private let one = [RankedStream(stream: AddonStream(id: "s", url: URL(string: "https://x/a.mkv")!, title: "A",
                                                        behaviorHints: .none),
                                    metadata: StreamMetadata())]

    private func load(_ result: SourcesResolution) async -> SourcesModel {
        let model = SourcesModel(id: MediaIdentifier(1, .movie), provider: FixedSources(result: result))
        await model.load()
        return model
    }

    @Test("unanswered sources are a retryable failure that says so, never 'no sources'")
    func test_unanswered() async {
        let model = await load(.sourcesUnanswered)
        guard case .failed(let message) = model.state else { Issue.record("expected a failure"); return }
        #expect(message == SourcesNotice.unanswered)
        #expect(message.contains("didn’t answer"))
    }

    @Test("a confirmed empty is still the real negative")
    func test_empty() async {
        let model = await load(.noSources)
        guard case .empty = model.state else { Issue.record("expected empty"); return }
        #expect(model.emptyReason == .noSources)
    }

    @Test("an incompatible source-presentation contract shows the terminal update state")
    func test_updateRequired() async {
        let model = await load(.updateRequired)
        guard case .empty = model.state else { Issue.record("expected the update state"); return }
        #expect(model.emptyReason == .updateRequired)
        #expect(model.emptyReason.title == "Update Required")
        #expect(model.emptyReason.message == "Update Den to use these sources.")
        #expect(model.emptyReason.actionLabel == nil, "retrying the same client cannot resolve incompatibility")
    }

    @Test("a refused rebuild is a retryable limited state, never an empty claim")
    func test_refreshLimited() async {
        let model = await load(.refreshLimited)
        guard case .failed(let message) = model.state else {
            Issue.record("expected a retryable failure"); return
        }
        #expect(message == SourcesNotice.limited)
        #expect(!message.lowercased().contains("no sources"))
    }

    @Test("a stale or partial list shows, with its caveat; a plain one has none")
    func test_caveatCarried() async {
        let caveat = StreamListCaveat(staleSince: Date(timeIntervalSince1970: 0), unansweredSources: 1)
        let stale = await load(.streams(one, caveat: caveat))
        guard case .loaded(let rows) = stale.state else { Issue.record("expected a list"); return }
        #expect(rows.count == 1)
        #expect(stale.caveat == caveat)
        // An addon without `den` resolves exactly as before: a list and nothing to say about it.
        let plain = await load(.streams(one))
        #expect(plain.caveat == .none)
        #expect(SourcesModel.caveatNote(plain.caveat) == nil)
    }

    @Test("the caveat note: age for a stale list, a count for missed sources")
    func test_caveatNote() {
        let now = Date(timeIntervalSince1970: 100_000)
        let hoursAgo = now.addingTimeInterval(-3 * 3600 - 120)
        #expect(SourcesModel.caveatNote(StreamListCaveat(staleSince: hoursAgo, unansweredSources: 0), now: now)
            == "This list is from 3 h ago.")
        #expect(SourcesModel.caveatNote(StreamListCaveat(staleSince: nil, unansweredSources: 1), now: now)
            == "1 source didn’t answer, so this list may be short.")
        #expect(SourcesModel.caveatNote(StreamListCaveat(staleSince: now.addingTimeInterval(-600),
                                                         unansweredSources: 2), now: now)
            == "This list is from 10 min ago. 2 sources didn’t answer, so this list may be short.")
        #expect(SourcesModel.caveatNote(StreamListCaveat(staleSince: nil, unansweredSources: 0, failedAddons: 2),
                                        now: now) == "2 plugins didn’t answer, so this list may be short.")
        // A source still answering when an early list went out is not one that failed: no note.
        #expect(SourcesModel.caveatNote(StreamListCaveat(staleSince: nil, unansweredSources: 0, lateSources: 1),
                                        now: now) == nil)
    }

    @Test("ages read in minutes, hours, then days")
    func test_age() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(SourcesModel.age(now.addingTimeInterval(-5), now: now) == "1 min ago")
        #expect(SourcesModel.age(now.addingTimeInterval(-59 * 60), now: now) == "59 min ago")
        #expect(SourcesModel.age(now.addingTimeInterval(-47 * 3600), now: now) == "47 h ago")
        #expect(SourcesModel.age(now.addingTimeInterval(-72 * 3600), now: now) == "3 days ago")
        // A build time ahead of the device's clock is not a negative age.
        #expect(SourcesModel.age(now.addingTimeInterval(600), now: now) == "1 min ago")
    }

    @Test("a Play press says why there's nothing to play, and only a real none says 'no source'")
    func test_playNotice() {
        let none = "No source found for S1E2."
        #expect(SourcesResolution.sourcesUnanswered.playNotice(noSource: none) == SourcesNotice.unanswered)
        #expect(SourcesResolution.unreachable.playNotice(noSource: none) == SourcesNotice.unknown)
        #expect(SourcesResolution.degraded(scope: .source).playNotice(noSource: none)
            == SourcesNotice.degraded(.source))
        #expect(SourcesResolution.noStreamAddons.playNotice(noSource: none)
            == "No stream plugins added yet — add one in Settings.")
        #expect(SourcesResolution.noSources.playNotice(noSource: none) == none)
        #expect(SourcesResolution.notOnIMDb.playNotice(noSource: none) == none)
        #expect(SourcesResolution.streams([]).playNotice(noSource: none) == none)
    }

    @Test("an episode not yet at its air date says when it airs when nothing is found, and only then")
    func test_playNotice_nearAirDate() {
        let none = "No source found for that episode."
        let sunday = TMDBDate.parse("2026-11-01")!
        let airs = AirWindow.airsNotice(sunday)
        #expect(airs.hasPrefix("Airs "))
        #expect(SourcesResolution.noSources.playNotice(noSource: none, airWindow: .near(sunday)) == airs)
        // An aired episode with nothing is the plain "no source".
        #expect(SourcesResolution.noSources.playNotice(noSource: none, airWindow: .aired) == none)
        // A failure to ask is still reported as one: "airs Sunday" would hide a down plugin.
        #expect(SourcesResolution.unreachable.playNotice(noSource: none, airWindow: .near(sunday))
            == SourcesResolution.unreachable.playNotice(noSource: none))
        #expect(SourcesResolution.notOnIMDb.playNotice(noSource: none, airWindow: .near(sunday)) == none)
    }

    @Test("only a non-empty list is playable, whatever its caveat")
    func test_playable() {
        let stale = StreamListCaveat(staleSince: Date(timeIntervalSince1970: 0), unansweredSources: 2)
        #expect(SourcesResolution.streams(one, caveat: stale).playable?.count == 1)
        #expect(SourcesResolution.streams([]).playable == nil)
        #expect(SourcesResolution.sourcesUnanswered.playable == nil)
        #expect(SourcesResolution.noSources.playable == nil)
    }

    @Test("unanswered is never cached and never hides a title")
    func test_unansweredIsTransient() async {
        let inner = StreamResolverTests.CountingSources(.sourcesUnanswered)
        let resolver = StreamResolver(inner: inner, ttl: 90)
        let id = MediaIdentifier(9, .movie)
        #expect(await resolver.availability(for: id) == .unknown)
        _ = await resolver.resolveSources(for: id)
        #expect(inner.calls == 2)
    }
}
