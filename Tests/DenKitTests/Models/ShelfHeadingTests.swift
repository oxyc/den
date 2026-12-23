import Foundation
import Testing
@testable import DenKit

@Suite("Semantic shelf headings")
struct ShelfHeadingTests {
    private func encode(_ heading: ShelfHeading) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(heading)
    }

    @Test("canonical args decode and encode deterministically")
    func canonicalWireShapeRoundTripsStringAndIntegerArguments() throws {
        let json = Data(#"{"id":"atlas.catalog.popular_on","args":{"service":"Netflix","rank":3},"fallback":"Popular on Netflix"}"#.utf8)
        let heading = try JSONDecoder().decode(ShelfHeading.self, from: json)

        #expect(heading.id == "atlas.catalog.popular_on")
        #expect(heading.args["service"] == .string("Netflix"))
        #expect(heading.args["rank"] == .integer(3))
        #expect(try encode(heading) == Data(
            #"{"args":{"rank":3,"service":"Netflix"},"fallback":"Popular on Netflix","id":"atlas.catalog.popular_on"}"#.utf8
        ))

        let empty = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(
            ShelfHeading.fixed("shelf.watchlist", "Watchlist")
        )) as? [String: Any])
        #expect((empty["args"] as? [String: Any])?.isEmpty == true)
    }

    /// SwiftUI compares a view's stored heading by its bytes. Two headings for the same shelf made apart — a parent's
    /// `body` making `.fixed(...)` on each pass — must be the same bytes, or the view holding it redraws every pass.
    @Test("two argument-free headings for the same shelf are the same bytes")
    func argumentFreeHeadingsShareStorage() {
        let first = ShelfHeading.fixed("shelf.watchlist", "Watchlist")
        let second = ShelfHeading.fixed("shelf.watchlist", "Watchlist")
        let bytes = { (heading: ShelfHeading) in withUnsafeBytes(of: heading) { Array($0) } }
        withExtendedLifetime((first, second)) {
            #expect(bytes(first) == bytes(second))
        }
    }

    @Test("the exact transitional arguments shape decodes but re-encodes canonically")
    func rolloutArgumentsAliasStillDecodes() throws {
        let json = Data(
            #"{"id":"recommendation.because_watched","arguments":{"title":"Dune"},"fallback":"Because you watched Dune"}"#.utf8
        )
        let heading = try JSONDecoder().decode(ShelfHeading.self, from: json)
        #expect(heading.arguments == ["title": "Dune"])
        #expect(try encode(heading) == Data(
            #"{"args":{"title":"Dune"},"fallback":"Because you watched Dune","id":"recommendation.because_watched"}"#.utf8
        ))
    }

    @Test("a legacy string normalizes and encodes without inferring English semantics")
    func legacyStringNormalizesWithoutInferringEnglishSemantics() throws {
        let heading = try JSONDecoder().decode(ShelfHeading.self, from: Data(#""Continue Watching""#.utf8))
        #expect(heading.id == "den.legacy")
        #expect(heading.args.isEmpty)
        #expect(heading.fallback == "Continue Watching")
        #expect(try encode(heading) == Data(
            #"{"args":{},"fallback":"Continue Watching","id":"den.legacy"}"#.utf8
        ))
    }

    @Test("unknown fields are rejected instead of being hidden by CodingKeys")
    func unknownFieldsAreRejected() {
        let json = Data(
            #"{"id":"shelf.watchlist","args":{},"fallback":"Watchlist","locale":"sv"}"#.utf8
        )
        #expect(throws: (any Error).self) { try JSONDecoder().decode(ShelfHeading.self, from: json) }
    }

    @Test("canonical and transitional argument members cannot be mixed")
    func simultaneousArgumentShapesAreRejected() {
        let json = Data(
            #"{"id":"shelf.watchlist","args":{},"arguments":{},"fallback":"Watchlist"}"#.utf8
        )
        #expect(throws: (any Error).self) { try JSONDecoder().decode(ShelfHeading.self, from: json) }
    }

    @Test("native decoding and normalization match every pinned den-spec headings-v1 vector")
    func denSpecVectors() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "spec/vectors/headings-v1.json"))
        let vectors = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let valid = try #require(vectors["validCases"] as? [[String: Any]])
        let invalid = try #require(vectors["invalidCases"] as? [[String: Any]])
        for vector in valid {
            let name = try #require(vector["name"] as? String)
            let value = try #require(vector["value"])
            let normalized = try #require(vector["normalized"])
            let input = try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
            let heading = try JSONDecoder().decode(ShelfHeading.self, from: input)
            let expected = try JSONSerialization.data(withJSONObject: normalized, options: .sortedKeys)
            #expect(try encode(heading) == expected, "\(name)")
        }
        for vector in invalid {
            let name = try #require(vector["name"] as? String)
            let value = try #require(vector["value"])
            let input = try JSONSerialization.data(withJSONObject: value, options: .fragmentsAllowed)
            #expect(throws: (any Error).self, "\(name)") {
                try JSONDecoder().decode(ShelfHeading.self, from: input)
            }
        }
    }

    @Test func malformedKnownHeadingUsesWholeFallback() {
        let heading = ShelfHeading(id: "recommendation.because_watched", fallback: "Recommendation")
        #expect(heading.localized(locale: Locale(identifier: "es")) == "Recommendation")
        #expect(heading.localized(locale: Locale(identifier: "sv")) == "Recommendation")
    }

    @Test func malformedIdentifiersAreRejected() {
        for id in ["Shelf.Home", "shelf..home", "shelf.home-", "shelf/homed", "svenska.å"] {
            let json = Data(#"{"id":"\#(id)","args":{},"fallback":"Home"}"#.utf8)
            #expect(throws: (any Error).self) { try JSONDecoder().decode(ShelfHeading.self, from: json) }
        }
    }

    @Test func unknownIdentifiersUseEnglishFallback() throws {
        let heading = ShelfHeading(id: "future.catalog.heading", fallback: "Future heading")
        #expect(heading.localized(locale: Locale(identifier: "es")) == "Future heading")
        #expect(heading.localized(locale: Locale(identifier: "sv")) == "Future heading")
    }
}
