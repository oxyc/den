@testable import DenKit
import Testing

@Suite("Shared subtitle selection")
struct SubtitleSelectionPolicyTests {
    /// The choice for a final inventory, through den-core's `subtitle_pick`.
    private func pick(context: SubtitleSelectionPolicy.Context, embedded: [SubtitleSelectionPolicy.Embedded],
                      external: [SubtitleSelectionPolicy.External]) -> SubtitleSelectionPolicy.Choice? {
        let outcome = SubtitleSelectionPolicy.outcome(context: context, embedded: embedded, external: external,
                                                      externalInventorySettled: true)
        if case .pick(let choice) = outcome { return choice }
        return nil
    }

    @Test("embedded wins an equal-quality tie with an external subtitle")
    func embeddedTie() {
        let choice = pick(
            context: .init(preferredLanguage: "en", isExplicit: true, viewerLanguages: ["sv"],
                           audioLanguage: "he", originalLanguage: "he"),
            embedded: [.init(language: "eng")],
            external: [.init(language: "en", hashMatch: true)]
        )
        #expect(choice == .embedded(0))
    }

    @Test("an own track tagged und, empty or missing is English and beats an English download")
    func untaggedOwnTrackIsEnglish() {
        let context = SubtitleSelectionPolicy.Context(
            preferredLanguage: "en", isExplicit: true, viewerLanguages: ["en"], audioLanguage: "en",
            originalLanguage: "en",
            filename: "Brothers.S01E08.On.the.Road.Again.Again.2160p.Apple.TV+.WEB-DL.DDP.5.1.Atmos.DV.H.265-BlackTV.mkv")
        for tag in ["und", "", nil] as [String?] {
            #expect(pick(context: context, embedded: [.init(language: tag)],
                         external: [.init(language: "en", hashMatch: true)]) == .embedded(0))
        }
    }

    @Test("a file name naming another language keeps an untagged own track from being English")
    func filenameNamesAnotherLanguage() {
        let context = SubtitleSelectionPolicy.Context(
            preferredLanguage: "en", isExplicit: true, viewerLanguages: ["en"], audioLanguage: "de",
            originalLanguage: "de", filename: "Dark.S01E01.GERMAN.1080p.WEB.x264.mkv")
        #expect(pick(context: context, embedded: [.init(language: "und")],
                     external: [.init(language: "en")]) == .external(0))
    }

    @Test("automatic choice uses viewer language then English")
    func automaticLanguage() {
        let swedish = pick(
            context: .init(preferredLanguage: nil, isExplicit: false, viewerLanguages: ["sv-SE"],
                           audioLanguage: "he", originalLanguage: "he"),
            embedded: [.init(language: "en"), .init(language: "swe")], external: []
        )
        let english = pick(
            context: .init(preferredLanguage: nil, isExplicit: false, viewerLanguages: ["sv-SE"],
                           audioLanguage: "he", originalLanguage: "he"),
            embedded: [.init(language: "en")], external: []
        )
        #expect(swedish == .embedded(1))
        #expect(english == .embedded(0))
    }

    @Test("dub context chooses partial external while original audio chooses full embedded")
    func dubContext() {
        let candidates: [SubtitleSelectionPolicy.Embedded] = [.init(language: "en")]
        let external: [SubtitleSelectionPolicy.External] = [.init(language: "en", isPartial: true)]
        let original = pick(
            context: .init(preferredLanguage: "en", isExplicit: true, viewerLanguages: ["en"],
                           audioLanguage: "he", originalLanguage: "he"),
            embedded: candidates, external: external
        )
        let dub = pick(
            context: .init(preferredLanguage: "en", isExplicit: true, viewerLanguages: ["en"],
                           audioLanguage: "en", originalLanguage: "he"),
            embedded: candidates, external: external
        )
        #expect(original == .embedded(0))
        #expect(dub == .external(0))
    }

    @Test("automatic same-language original audio stays off but dub uses forced captions")
    func automaticSameLanguage() {
        let original = pick(
            context: .init(preferredLanguage: nil, isExplicit: false, viewerLanguages: ["en-US"],
                           audioLanguage: "en", originalLanguage: "en"),
            embedded: [.init(language: "en", isForced: true)], external: []
        )
        let dub = pick(
            context: .init(preferredLanguage: nil, isExplicit: false, viewerLanguages: ["en-US"],
                           audioLanguage: "en", originalLanguage: "he"),
            embedded: [.init(language: "en", isForced: true)], external: []
        )
        #expect(original == nil)
        #expect(dub == .embedded(0))
    }

    // MARK: - Incremental outcome (#902)

    private let finnish = SubtitleSelectionPolicy.Context(
        preferredLanguage: "fi", isExplicit: true, viewerLanguages: ["en"],
        audioLanguage: "en", originalLanguage: "en")

    @Test("explicit language with no match stays pending while the addon lookup is outstanding, then picks it")
    func pendingThenMatch() {
        let embedded: [SubtitleSelectionPolicy.Embedded] = [.init(language: "en")]
        #expect(SubtitleSelectionPolicy.outcome(
            context: finnish, embedded: embedded, external: [], externalInventorySettled: false) == .pending)
        #expect(SubtitleSelectionPolicy.outcome(
            context: finnish, embedded: embedded, external: [.init(language: "fi")],
            externalInventorySettled: true) == .pick(.external(0)))
    }

    @Test("a match arriving before the lookup is marked settled is still picked")
    func matchBeforeSettled() {
        #expect(SubtitleSelectionPolicy.outcome(
            context: finnish, embedded: [], external: [.init(language: "fi")],
            externalInventorySettled: false) == .pick(.external(0)))
    }

    @Test("explicit language settles once the lookup is final and nothing matches")
    func settledEmpty() {
        #expect(SubtitleSelectionPolicy.outcome(
            context: finnish, embedded: [.init(language: "en")], external: [.init(language: "sv")],
            externalInventorySettled: true) == .settled)
    }

    @Test("explicit Off is terminal before any inventory arrives")
    func explicitOffSettlesImmediately() {
        let off = SubtitleSelectionPolicy.Context(
            preferredLanguage: nil, isExplicit: true, viewerLanguages: ["en"],
            audioLanguage: "he", originalLanguage: "he")
        #expect(SubtitleSelectionPolicy.outcome(
            context: off, embedded: [], external: [], externalInventorySettled: false) == .settled)
    }

    @Test("automatic mode never settles: audio and inventory can still change its answer")
    func automaticStaysPending() {
        let automatic = SubtitleSelectionPolicy.Context(
            preferredLanguage: nil, isExplicit: false, viewerLanguages: ["sv"],
            audioLanguage: "he", originalLanguage: "he")
        #expect(SubtitleSelectionPolicy.outcome(
            context: automatic, embedded: [], external: [], externalInventorySettled: true) == .pending)
    }
}
