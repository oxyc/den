import Foundation
import Testing
@testable import DenKit

@Suite("Audio only in a language nobody asked for")
struct ForeignOnlyAudioTests {
    private func verdict(_ tracks: [String?], original: String? = "en", preferred: [String] = ["en"],
                         kept: String? = nil) -> TrackAutoPick.ForeignOnlyAudio? {
        TrackAutoPick.foreignOnlyAudio(trackLanguages: tracks, original: original, preferred: preferred, kept: kept)
    }

    @Test("a Polish-only release of an English series, English preferred, is unsuitable")
    func theRealCase() {
        let found = verdict(["pol"])
        #expect(found == .init(tracks: ["pl"], wanted: ["en"]))
        #expect(found?.summary == "audio only in [pl], wanted [en]")
    }

    @Test("any track in the original or a preferred language is suitable")
    func wantedTrackPlays() {
        #expect(verdict(["eng", "pol"]) == nil)
        #expect(verdict(["pol", "fra"], original: "fr", preferred: []) == nil)
        #expect(verdict(["pol"], original: "ja", preferred: ["pl"]) == nil, "the preferred dub is what was asked for")
    }

    @Test("a track with no language tag means nothing can be said, so it plays")
    func untaggedPlays() {
        #expect(verdict(["und"]) == nil)
        #expect(verdict([""]) == nil)
        #expect(verdict([nil]) == nil)
        #expect(verdict(["pol", nil]) == nil)
        #expect(verdict(["pol", "und"]) == nil)
        #expect(verdict([]) == nil, "no tracks known yet")
    }

    @Test("the title's own language and the language already heard this session are never foreign")
    func originalAndKept() {
        #expect(verdict(["pol"], original: "pl", preferred: ["en"]) == nil)
        #expect(verdict(["pol"], kept: "pl") == nil)
        #expect(verdict(["pol"], kept: "pol") == nil, "a kept language compares like any other")
    }

    @Test("nothing to compare against keeps playing")
    func nothingWanted() {
        #expect(verdict(["pol"], original: nil, preferred: []) == nil)
        #expect(verdict(["pol"], original: "und", preferred: [""]) == nil)
        #expect(verdict(["pol"], original: nil, preferred: ["en"]) != nil, "a preference alone is enough to judge by")
        #expect(verdict(["pol"], original: "en", preferred: []) != nil, "so is the original alone")
    }

    @Test("639-2, 639-1, regional and named tags compare as one language")
    func codesCompare() {
        #expect(verdict(["eng"], original: "en", preferred: []) == nil)
        #expect(verdict(["en-US"], original: "eng", preferred: []) == nil)
        #expect(verdict(["English"], original: "en", preferred: []) == nil)
        #expect(verdict(["ger"], original: "de", preferred: []) == nil)
        #expect(verdict(["deu"], original: "ger", preferred: []) == nil)
        #expect(verdict(["pol", "pl"]) == .init(tracks: ["pl"], wanted: ["en"]), "repeats collapse")
    }

    @Test("an unsuitable source moves on without condemning, and is never judged twice")
    func sessionMovesOn() {
        var session = PlaybackSession(candidates: Array(repeating: .init(isReady: true), count: 3))
        #expect(session.audioUnsuitable() == .init(.next(1)))
        session.move(to: 1)
        #expect(session.audioUnsuitable() == .init(.next(2)))
        #expect(session.audioSkipped == [0, 1])
    }

    @Test("when every ready source is unsuitable the first is played, and it stays")
    func sessionExhausted() {
        var session = PlaybackSession(candidates: [.init(isReady: true), .init(isReady: true), .init(isReady: false)])
        #expect(session.audioUnsuitable() == .init(.next(1)))
        session.move(to: 1)
        #expect(session.audioUnsuitable() == .init(.next(0)), "the unready one is never opened")
        session.move(to: 0)
        #expect(session.audioUnsuitable() == .init(.open), "already judged: it plays rather than loops")
        #expect(session.audioSkipped == [0, 1])
    }

    @Test("a source the viewer chose is never moved off, and is not counted as passed over")
    func sessionViewerChoice() {
        var session = PlaybackSession(candidates: Array(repeating: .init(isReady: true), count: 2))
        session.viewerChosen = [0]
        #expect(session.audioUnsuitable() == .init(.open))
        #expect(session.audioSkipped.isEmpty)
    }

    @Test("a lone source that is unsuitable keeps playing")
    func sessionAlone() {
        var session = PlaybackSession(candidates: [.init(isReady: true)])
        #expect(session.audioUnsuitable() == .init(.open))
    }

    @Test("what was asked for lists the kept language first, then the preference, then the original")
    func wantedOrder() {
        #expect(verdict(["pol"], original: "fr", preferred: ["en", "fra"], kept: "de")
                == .init(tracks: ["pl"], wanted: ["de", "en", "fr"]))
    }
}
