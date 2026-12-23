import Foundation

/// Community-sourced intro/recap/outro segments (**SkipDB**), keyed by IMDb id — asked of **den-edge**, which
/// keeps them for every device.
///
/// Not skipdb.tv directly. A segment is the same answer for everyone, so den-edge asks once and serves the TV,
/// the web app and every other browser from one copy (`skipdb.rs`) — the arrangement the ratings and the
/// content warnings already have. The web app cannot reach skipdb.tv at all (its page policy names no
/// third-party origin), so sharing the route is also what lets both apps behave the same.
///
/// Timestamps come back in milliseconds and are converted to seconds here. A miss (no data, non-200, decode
/// failure) is a normal empty result, never an error — skip is a best-effort enhancement, not a required path.
public struct SkipDBClient: Sendable {
    private let http: any HTTPClient
    private let baseURL: URL
    private let decoder: JSONDecoder

    /// `baseURL` is den-edge's origin (`DenEdge.baseURL()`). Deliberately without a default: a caller that
    /// forgot one would quietly stop sharing the cache, which is the entire point of asking through den-edge.
    public init(httpClient: any HTTPClient, baseURL: URL) {
        self.http = httpClient
        self.baseURL = baseURL
        self.decoder = JSONDecoder()
    }

    /// Skip segments for a movie (omit season/episode) or a specific episode. Passing the stream's
    /// `durationSeconds` lets SkipDB align community segments to this exact encode (its `match` field),
    /// so we drop `out-of-range` matches as unreliable.
    public func segments(imdbID: IMDbID, season: Int? = nil, episode: Int? = nil,
                         durationSeconds: Int? = nil) async -> SkipSegments {
        let aligned = await ask(imdbID: imdbID, season: season, episode: episode,
                                durationSeconds: durationSeconds)
        let segments = aligned?.toSkipSegments() ?? .none
        if !segments.isEmpty { return segments }

        // Nothing survived the filter. SkipDB marks its times `out-of-range` — and deliberately does NOT
        // adjust them — when the runtime we sent is more than about ten seconds from the encode its
        // community timed, which for an arbitrary release is ordinary rather than rare. Asked with no
        // runtime at all it answers the reference times as `agnostic` instead. Those are worth offering
        // behind a Skip button even though they are too uncertain to fire on their own
        // (`SkipSegment.canAutoSkip`), and offering them beats the silence this used to produce: no button,
        // no log line, and nothing to tell anyone the segments existed.
        //
        // Only when the first answer HELD segments that were all dropped. A title SkipDB knows nothing
        // about would otherwise be asked for twice every time it played.
        guard durationSeconds != nil, aligned?.hasSegments == true else { return segments }
        return await ask(imdbID: imdbID, season: season, episode: episode, durationSeconds: nil)?
            .toSkipSegments() ?? .none
    }

    /// One ask of den-edge's `/skipdb/<tt…>[/<season>/<episode>]?duration=<secs>` (`skipdb.rs`), which forwards
    /// to SkipDB once and keeps the answer. Nil for a transport failure, a non-200, or a body that does not
    /// decode — all misses rather than errors, since skip is an enhancement and not a required path.
    private func ask(imdbID: IMDbID, season: Int?, episode: Int?,
                     durationSeconds: Int?) async -> SkipDBWire.Response? {
        // The episode is path, not query, because den-edge keys what it keeps on the path: the same episode
        // asked for by the TV and by a browser has to be one entry, or neither warms the other.
        var path = "skipdb/\(imdbID.rawValue)"
        if let season, let episode { path += "/\(season)/\(episode)" }
        guard var components = URLComponents(url: baseURL.appending(path: path),
                                             resolvingAgainstBaseURL: false) else { return nil }
        if let durationSeconds {
            components.queryItems = [URLQueryItem(name: "duration", value: String(durationSeconds))]
        }
        guard let url = components.url else { return nil }

        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await http.data(for: request), response.statusCode == 200,
              let wire = try? decoder.decode(SkipDBWire.Response.self, from: data) else { return nil }
        return wire
    }
}

/// Wire shapes for the `/api/segments` response (times in ms). Isolated from the domain model so the
/// public `SkipSegments` stays in seconds and free of the API's optional-soup.
enum SkipDBWire {
    struct Response: Decodable {
        let segments: Segments?

        struct Segments: Decodable {
            let intro: Segment?
            let recap: Segment?
            let outro: Segment?
            let preview: Segment?
        }

        struct Segment: Decodable {
            let startMS: Int
            let endMS: Int
            let match: String?
            let confidence: Double?
            enum CodingKeys: String, CodingKey {
                case startMS = "start_ms", endMS = "end_ms", match, confidence
            }
        }

        /// Whether the answer named any segment at all, however well it matched — the difference between
        /// "SkipDB has nothing for this title" and "it has times that did not fit the runtime we sent".
        /// That is what decides whether asking again without the runtime is worth a second request.
        var hasSegments: Bool {
            guard let segments else { return false }
            return segments.intro != nil || segments.recap != nil || segments.outro != nil
                || segments.preview != nil
        }

        func toSkipSegments() -> SkipSegments {
            var out: [SkipSegment.Kind: SkipSegment] = [:]
            func add(_ kind: SkipSegment.Kind, _ seg: Segment?) {
                guard let seg, seg.match != "out-of-range", seg.endMS > seg.startMS else { return }
                out[kind] = SkipSegment(kind: kind,
                                        start: Double(seg.startMS) / 1000,
                                        end: Double(seg.endMS) / 1000,
                                        confidence: seg.confidence ?? 1,
                                        match: seg.match)
            }
            add(.intro, segments?.intro)
            add(.recap, segments?.recap)
            add(.outro, segments?.outro)
            add(.preview, segments?.preview)
            return SkipSegments(out)
        }
    }
}
