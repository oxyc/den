import Foundation
import Testing
@testable import DenKit

/// The one judgement worth making about a release's audio: is it a dub? Measured examples throughout —
/// these are releases the addon actually offered for a Swedish series and for US shows.
@Suite("Audio verdict — is this release dubbed?")
struct AudioVerdictTests {
    private func probed(audio: [String], untagged: Int = 0) -> StreamMetadata {
        var m = StreamMetadata()
        m.wasProbed = true
        m.audioLanguages = audio
        m.untaggedAudioTracks = untagged
        return m
    }

    @Test("the case this exists for: an Italian dub of a Swedish series")
    func test_dubIsNamed() {
        #expect(AudioJudgement.verdict(for: probed(audio: ["it"]), original: "sv") == .dubbed(only: "it"))
    }

    @Test("several foreign languages and no original: dubbed, but no single language to name")
    func test_multipleDubs() {
        #expect(AudioJudgement.verdict(for: probed(audio: ["it", "de"]), original: "sv") == .dubbed(only: nil))
    }

    @Test("the original language present is the good case, however many dubs ride along")
    func test_originalPresent() {
        #expect(AudioJudgement.verdict(for: probed(audio: ["sv", "it", "de"]), original: "sv") == .wanted)
    }

    @Test("an untagged track counts as the original — a muxer that didn't label it rarely dubbed it")
    func test_untaggedCountsAsOriginal() {
        // Measured: a Breaking Bad release reporting [ru, uk] plus one untagged track, which ffprobe
        // reads as English. Warning about that would be wrong.
        #expect(AudioJudgement.verdict(for: probed(audio: ["ru", "uk"], untagged: 1), original: "en") == .wanted)
    }

    @Test("the viewer's own preference counts as wanted — an Italian speaker isn't being dubbed at")
    func test_preferenceWins() {
        #expect(AudioJudgement.verdict(for: probed(audio: ["it"]), original: "sv", preferred: "it") == .wanted)
    }

    @Test("never probed says nothing at all")
    func test_unprobedIsSilent() {
        var bare = StreamMetadata()
        bare.audioLanguages = []
        #expect(AudioJudgement.verdict(for: bare, original: "sv") == .unknown)
    }

    @Test("probed but the container named nothing — an AVI — is unknown, not a dub")
    func test_probedButNamelessIsUnknown() {
        #expect(AudioJudgement.verdict(for: probed(audio: []), original: "sv") == .unknown)
    }

    @Test("with no original language known, nothing can be a dub of it")
    func test_noOriginalMeansNoJudgement() {
        #expect(AudioJudgement.verdict(for: probed(audio: ["it"]), original: nil) == .unknown)
    }

    @Test("three-letter and two-letter codes are the same language")
    func test_codeFormsMatch() {
        #expect(AudioJudgement.verdict(for: probed(audio: ["swe"]), original: "sv") == .wanted)
    }
}
