import Foundation
import Testing
@testable import DenKit

@Suite("Attribution")
struct AttributionTests {
    private func manifest(_ json: String) async throws -> AddonManifest {
        let mock = MockHTTPClient().on("/manifest.json", .ok(Data(json.utf8)))
        return try await AddonClient(httpClient: mock, baseURL: URL(string: "https://addon.example")!).manifest()
    }

    private func addon(_ id: String, _ attributions: [Attribution] = []) -> AddonManifest {
        AddonManifest(id: id, name: id, version: "1", resources: ["catalog"], types: ["movie"],
                      attributions: attributions)
    }

    private let openSubtitles = Attribution(text: "Subtitles from OpenSubtitles.com.",
                                            link: "OpenSubtitles.com", url: "https://www.opensubtitles.com")
    private let kinoCheck = Attribution(text: "Trailers found with KinoCheck.",
                                        link: "KinoCheck", url: "https://www.kinocheck.com")

    // MARK: - Decoding

    @Test("denAttribution decodes in order, with link and https url")
    func test_decodes() async throws {
        let m = try await manifest(#"""
        {"id":"com.den.atlas","resources":["catalog"],"denAttribution":[
          {"text":"Streaming availability by JustWatch.","link":"JustWatch","url":"https://www.justwatch.com"},
          {"text":"Trailers found with KinoCheck."}]}
        """#)
        #expect(m.attributions.map(\.text) == ["Streaming availability by JustWatch.", "Trailers found with KinoCheck."])
        #expect(m.attributions[0].link == "JustWatch")
        #expect(m.attributions[0].url == URL(string: "https://www.justwatch.com"))
        #expect(m.attributions[1].link == nil)
        #expect(m.attributions[1].url == nil)
    }

    @Test("a malformed entry costs that entry, not the manifest")
    func test_malformedEntries() async throws {
        let m = try await manifest(#"""
        {"id":"com.den.hearth","resources":["meta"],"denAttribution":[
          "Trailers found with KinoCheck.",
          {"link":"KinoCheck"},
          {"text":42},
          {"text":"   "},
          {"text":"Bad link.","link":7},
          {"text":"Kept."}]}
        """#)
        #expect(m.id == "com.den.hearth")
        #expect(m.attributions == [Attribution(text: "Kept.")])
    }

    @Test("a denAttribution that isn't a list is ignored, the manifest still loads")
    func test_notAList() async throws {
        let m = try await manifest(#"{"id":"x","resources":["meta"],"denAttribution":{"text":"x"}}"#)
        #expect(m.id == "x")
        #expect(m.attributions.isEmpty)
    }

    @Test("a non-https url is dropped; the statement stays")
    func test_nonHTTPSURL() async throws {
        let m = try await manifest(#"""
        {"id":"x","resources":["meta"],"denAttribution":[
          {"text":"A.","link":"A","url":"http://a.example"},
          {"text":"B.","link":"B","url":"javascript:alert(1)"},
          {"text":"C.","url":"not a url"}]}
        """#)
        #expect(m.attributions.map(\.text) == ["A.", "B.", "C."])
        #expect(m.attributions.allSatisfy { $0.url == nil })
    }

    @Test("an absent denAttribution is an empty list")
    func test_absent() async throws {
        #expect(try await manifest(#"{"id":"x","resources":["stream"]}"#).attributions.isEmpty)
    }

    // MARK: - Display text

    @Test("the address is spelled out after the linked words, unless the text names it already")
    func test_displayText() {
        #expect(SourceCredits.wikipedia.displayText == "Discovery data (subgenres, moods, and \u{201C}more like this\u{201D}) "
            + "is derived from Wikipedia article text, used under CC BY-SA 4.0 (creativecommons.org/licenses/by-sa/4.0) "
            + "and modified.")
        #expect(SourceCredits.movieOfTheNight.displayText == "Streaming availability information is provided by "
            + "Streaming Availability API by Movie of the Night (movieofthenight.com/about/api).")
        #expect(openSubtitles.displayText == "Subtitles from OpenSubtitles.com.")
        #expect(Attribution(text: "Data by Foo.", url: "https://foo.example/").displayText == "Data by Foo (foo.example).")
        #expect(Attribution(text: "Plain.").displayText == "Plain.")
    }

    // MARK: - Credit list

    private let own = [SourceCredits.tmdb, SourceCredits.wikipedia, SourceCredits.justWatch, SourceCredits.omdb,
                       SourceCredits.doesTheDogDie, SourceCredits.skipDB, SourceCredits.tvmaze]

    @Test("with nothing installed, only the client's own standing credits")
    func test_ownOnly() {
        #expect(SourceCredits.list(addons: []) == own)
    }

    @Test("addon credits follow in addon order, a repeated statement shown once")
    func test_addonOrderAndDedupe() {
        let atlas = addon("com.den.atlas", SourceCredits.atlasFallback)
        let list = SourceCredits.list(addons: [
            addon("com.den.subtitles", [openSubtitles]),
            addon("com.den.reel", [kinoCheck, openSubtitles]),
            atlas,
        ])
        #expect(list == own + [openSubtitles, kinoCheck, SourceCredits.movieOfTheNight])
    }

    @Test("an addon whose manifest isn't loaded stands in with den-atlas's credits")
    func test_unloadedFallsBack() {
        let list = SourceCredits.list(addons: [addon("com.den.reel", [kinoCheck]), nil])
        #expect(list == own + [kinoCheck, SourceCredits.movieOfTheNight])
    }

    @Test("den-atlas without denAttribution falls back to its credits; another addon without it adds none")
    func test_atlasWithoutField() {
        #expect(SourceCredits.list(addons: [addon("com.den.atlas")]) == own + [SourceCredits.movieOfTheNight])
        #expect(SourceCredits.list(addons: [addon("com.den.scout")]) == own)
    }

    @Test("a manifest declaring capabilities is atlas exactly when it supports the dataset (capabilities-v1)")
    func test_datasetCapability() {
        func declaring(_ id: String, _ capabilities: Set<String>) -> AddonManifest {
            AddonManifest(id: id, name: id, version: "1", resources: ["catalog"], types: ["movie"],
                          capabilities: capabilities)
        }
        #expect(SourceCredits.list(addons: [declaring("com.den.atlas", ["dataset"])])
                == own + [SourceCredits.movieOfTheNight])
        #expect(SourceCredits.list(addons: [declaring("com.den.atlas", [])]) == own)
        #expect(SourceCredits.list(addons: [declaring("com.den.hearth", ["trailers"])]) == own)
    }

    @Test("den-atlas's own list replaces the fallback")
    func test_atlasListWins() {
        let list = SourceCredits.list(addons: [addon("com.den.atlas", [SourceCredits.justWatch])])
        #expect(list == own)
    }
}
