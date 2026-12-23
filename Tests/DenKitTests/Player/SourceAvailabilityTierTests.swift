import Foundation
import Testing
@testable import DenKit

/// The optional availability tier on `denSource` (`SourceAvailabilityTier`): how it decodes beside readiness and
/// actions, and how an automatic pick prefers among sources that need preparing.
@Suite("Source availability tier")
struct SourceAvailabilityTierTests {
    private let base = URL(string: "https://hearth.example/config")!

    /// One stream's `denSource`: `availability` is the raw JSON value, or nil to omit it.
    private struct Source {
        let readiness: String
        let actions: String
        let availability: String?
        init(_ readiness: String, _ actions: String, _ availability: String?) {
            self.readiness = readiness
            self.actions = actions
            self.availability = availability
        }
    }

    /// Decode a Hearth stream answer the way the apps do.
    private func controls(_ sources: [Source]) async throws -> [SourceControl?] {
        let streams = sources.enumerated().map { index, source in
            let availability = source.availability.map { #","availability":\#($0)"# } ?? ""
            return #"{"name":"1080p","url":"https://hearth.example/p/ticket\#(index)","denSource":{"#
                + #""contentRef":"video-opaque","sourceOptionId":"src_\#(index)","#
                + #""readiness":"\#(source.readiness)","actions":[\#(source.actions)]\#(availability)}}"#
        }
        let body = #"{"denSourcePresentation":{"version":1,"minimumClientVersion":1,"interfaceLocale":"en-US"},"#
            + #""streams":[\#(streams.joined(separator: ","))]}"#
        let http = MockHTTPClient().on("/stream/movie/", .json(body))
        let client = AddonClient(httpClient: http, baseURL: base,
                                 hearthManifestURL: base.appendingPathComponent("manifest.json"),
                                 sourcePresentationLocale: "en-US")
        return try await client.streams(type: .movie, id: "tt1").map(\.sourceControl)
    }

    @Test("a denSource carrying availability keeps its readiness and actions, and gains the tier")
    func tierDecodesBesideReadiness() async throws {
        let decoded = try await controls([
            Source("unavailable", #""prepare""#, #""fair""#),
            Source("ready", #""play""#, #""instant""#),
            Source("preparing", "", #""weak""#),
        ])
        #expect(decoded == [
            SourceControl(sourceOptionID: "src_0", contentRef: "video-opaque", readiness: .unavailable,
                          actions: [.prepare], availabilityTier: .fair),
            SourceControl(sourceOptionID: "src_1", contentRef: "video-opaque", readiness: .ready,
                          actions: [.play], availabilityTier: .instant),
            SourceControl(sourceOptionID: "src_2", contentRef: "video-opaque", readiness: .preparing,
                          actions: [], availabilityTier: .weak),
        ])
    }

    @Test("an unknown, mistyped or null availability is no tier, never an unknown source or a dropped one")
    func unknownTierKeepsTheSource() async throws {
        let decoded = try await controls([
            Source("unavailable", #""prepare""#, #""excellent""#),
            Source("unavailable", #""prepare""#, "3"),
            Source("unavailable", #""prepare""#, #"{"tier":"strong"}"#),
            Source("unavailable", #""prepare""#, "null"),
            Source("unavailable", #""prepare""#, nil),
        ])
        #expect(decoded.count == 5, "every source is still listed")
        for (index, control) in decoded.enumerated() {
            #expect(control == SourceControl(sourceOptionID: "src_\(index)", contentRef: "video-opaque",
                                             readiness: .unavailable, actions: [.prepare]),
                    "source \(index) keeps its readiness and its prepare action, with no tier")
        }
    }

    @Test("the three-bar glyph: instant and strong full, fair two, weak one, unavailable none")
    func bars() {
        #expect(SourceAvailabilityTier.allCases.map(\.bars) == [3, 3, 2, 1, 0])
    }

    @Test("nothing ready: auto-pick prepares strong before fair before weak, the ranking breaking ties")
    func autoPickPrefersStrongerTiers() {
        func pick(_ tiers: [SourceAvailabilityTier?], ready: [Bool]? = nil) -> Int? {
            DeliveryRate.autoPickIndex(sizes: tiers.map { _ in nil }, ready: ready ?? tiers.map { _ in false },
                                       runtime: nil, ceilingMbps: nil, tiers: tiers)
        }
        #expect(pick([.weak, .fair, .strong]) == 2)
        #expect(pick([.fair, .strong, .strong]) == 1, "the higher-ranked of two strong sources")
        #expect(pick([.strong, .strong, .weak]) == nil, "the top source is already the best: rank order")
        #expect(pick([.unavailable, .weak]) == 1, "a source that can't be prepared now comes last")
        #expect(pick([.weak, nil, .fair]) == 2, "a source reporting no tier is passed over for one that does")
        #expect(pick([nil, .strong]) == nil, "the top source reports no tier: the ranking stands")
        #expect(pick([]) == nil)
        #expect(pick([.weak, .strong, nil], ready: [false, false, true]) == 2,
                "a ready source still beats every source that needs preparing")
    }

    @Test("the Detail note names the best tier among the sources that need preparing")
    func bestPreparationTier() {
        let ready = SourceControl(sourceOptionID: "a", readiness: .ready, actions: [.play], availabilityTier: .instant)
        let weak = SourceControl(sourceOptionID: "b", readiness: .unavailable, actions: [.prepare],
                                 availabilityTier: .weak)
        let fair = SourceControl(sourceOptionID: "c", readiness: .preparing, actions: [], availabilityTier: .fair)
        let dead = SourceControl(sourceOptionID: "d", readiness: .unavailable, actions: [], availabilityTier: .strong)
        #expect(SourceAvailability.bestPreparationTier(controls: [ready, weak, fair, dead, nil]) == .fair,
                "ready and undeliverable sources aren't prepared, so their tiers don't count")
        #expect(SourceAvailability.bestPreparationTier(controls: [ready, nil]) == nil)
        let untiered = SourceControl(sourceOptionID: "e", readiness: .unavailable, actions: [.prepare])
        #expect(SourceAvailability.bestPreparationTier(controls: [untiered]) == nil)
    }
}
