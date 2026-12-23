import Foundation
import Testing
@testable import DenKit

@Suite("Den content links")
struct DenContentLinkTests {
    @Test("canonical and legacy media links preserve one identity and display title")
    func mediaForms() throws {
        let identifier = MediaIdentifier(550, .movie)
        let canonical = try #require(DenContentLink.mediaURL(identifier, title: "A&id=2 / Å"))

        #expect(DenContentLink.parse(canonical) == .media(identifier, title: "A&id=2 / Å"))
        #expect(DenContentLink.parse(URL(string: "den://media?type=movie&id=550&title=Legacy")!)
                == .media(identifier, title: "Legacy"))
        #expect(DenContentLink.parse(URL(string: "DEN://MEDIA/movie/550")!)
                == .media(identifier, title: ""))
    }

    @Test("search builders preserve punctuation, slashes and non-ASCII text")
    func searchForms() throws {
        let query = "A/B & C=Å?"
        let canonical = try #require(DenContentLink.searchURL(query))

        #expect(DenContentLink.parse(canonical) == .search(query))
        #expect(DenContentLink.parse(URL(string: "den://search/A%2FB%20%C3%85")!) == .search("A/B Å"))
        #expect(DenContentLink.parse(URL(string: "den://search")!) == .search(""))
    }

    @Test(
        "duplicate, mixed and malformed media identities are rejected",
        arguments: [
            "den://media?type=movie&id=1&id=2",
            "den://media?type=movie&type=tv&id=1",
            "den://media?type=movie&id=1&title=First&title=Second",
            "den://media/movie/1?type=movie&id=1",
            "den://media/movie/1?id=1",
            "den://media/movie/1/extra",
            "den://media?type=movie",
            "den://media?type=movie&id=",
            "den://media?type=movie&id=0",
            "den://media?type=movie&id=-1",
            "den://media?type=movie&id=999999999999999999999999999999999999",
            "den://media?type=person&id=1",
            "den://user@media/movie/1",
            "den://media:80/movie/1",
            "den://media/movie/1#other",
        ]
    )
    func rejectsMalformedMedia(_ raw: String) {
        #expect(DenContentLink.parse(URL(string: raw)!) == nil)
    }

    @Test(
        "ambiguous search and unrelated URLs are rejected",
        arguments: [
            "den://search?q=first&q=second",
            "den://search/path?q=other",
            "den://search?q=first&unused=one&unused=two",
            "den://bogus/movie/1",
            "https://example.com/media/movie/1",
        ]
    )
    func rejectsMalformedSearch(_ raw: String) {
        #expect(DenContentLink.parse(URL(string: raw)!) == nil)
    }

    @Test("every other host parses into one destination")
    func parsesDestinations() {
        func parse(_ raw: String) -> DenContentLink? { DenContentLink.parse(URL(string: raw)!) }
        #expect(parse("den://tab/movies") == .tab(.movies))
        #expect(parse("den://tab/settings") == .tab(.settings))
        #expect(parse("den://settings") == .settings(nil))
        #expect(parse("den://settings/") == .settings(nil))
        #expect(parse("den://settings/plugins") == .settings("plugins"))
        #expect(parse("den://service/8") == .service(8))
        #expect(parse("den://person/900") == .person(TMDBID(900)))
        #expect(parse("den://sources/movie/550") == .sources(MediaIdentifier(550, .movie)))
        #expect(parse("den://season/tv/1399/2") == .season(MediaIdentifier(1399, .tv), season: 2))
        #expect(parse("den://play/mp4") == .samplePlayback(mkv: false))
        #expect(parse("den://play/mkv-aether") == .samplePlayback(mkv: true))
        #expect(parse("den://play/") == .samplePlayback(mkv: false))
        #expect(parse("den://remote") == .remote)
        #expect(parse("DEN://PERSON/900") == .person(TMDBID(900)))
    }

    @Test(
        "malformed destinations are rejected",
        arguments: [
            "den://tab/", "den://tab/nope", "den://tab/home/extra",
            "den://settings/a/b",
            "den://service", "den://service/notanumber", "den://service/8/9",
            "den://person", "den://person/x", "den://person/0", "den://person/1/2",
            "den://sources/movie", "den://sources/person/1", "den://sources/movie/0",
            "den://season/tv/1399", "den://season/tv/1399/x",
            "den://person/900?a=1&a=2", "den://person/900#frag",
        ]
    )
    func rejectsMalformedDestinations(_ raw: String) {
        #expect(DenContentLink.parse(URL(string: raw)!) == nil)
    }

    @Test("builders refuse unsupported media identities")
    func builderValidation() {
        #expect(DenContentLink.mediaURL(MediaIdentifier(0, .movie)) == nil)
        #expect(DenContentLink.mediaURL(MediaIdentifier(-1, .tv)) == nil)
        #expect(DenContentLink.mediaURL(MediaIdentifier(1, .person)) == nil)
    }
}
