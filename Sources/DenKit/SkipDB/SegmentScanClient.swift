import Foundation

/// Asks **den-remux** to detect an episode's intro and credits from its audio, for an episode SkipDB has
/// nothing for. The request goes through den-edge's `/remux` relay, like the browser's, and is authorised by
/// the den-scout install itself: den-remux uses it to find releases to scan, and validates it the way it
/// validates a browser's remux session.
///
/// Fire-and-forget. The answer says only whether a scan is now underway; the detected segments arrive later
/// through `SkipDBClient`, which is how this client's caller reads them.
public struct SegmentScanClient: Sendable {
    /// Whether a manifest can supply Scout's release list to the segment scanner: one supporting `.segmentScan`, which
    /// without `denCapabilities` means Den Hearth's id. Its first builds' `com.den.addon` is refused by
    /// `AddonClient.manifest()`.
    public static func acceptsScoutManifest(_ manifest: AddonManifest) -> Bool {
        manifest.supports(.segmentScan)
    }

    public enum Status: String, Sendable, Equatable {
        /// The scan was accepted and is waiting its turn.
        case queued
        /// A scan of this episode is already underway.
        case running
        /// Segments were already detected for this episode.
        case done
        /// A scan ran and found no intro or credits.
        case none
        /// den-remux has no capacity for another scan (503).
        case busy
        /// The scout install was not accepted (401).
        case unauthorized
        /// The request was malformed (400).
        case invalid
        /// No den-scout install is configured, so nothing was sent.
        case noInstall
        /// A transport failure or an answer that is none of the above.
        case failed
    }

    private let http: any HTTPClient
    private let baseURL: URL

    /// `baseURL` is den-edge's origin (`DenEdge.baseURL()`).
    public init(httpClient: any HTTPClient, baseURL: URL) {
        self.http = httpClient
        self.baseURL = baseURL
    }

    /// The scout install as den-remux takes it: the manifest's origin and config segment, without
    /// `/manifest.json` or a trailing slash.
    public static func installURL(fromManifest manifestURL: URL) -> String {
        var base = manifestURL.deletingLastPathComponent().absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        return base
    }

    /// One scan request. `scoutInstall` nil sends nothing and answers `.noInstall`.
    public func scan(imdbID: IMDbID, season: Int, episode: Int, scoutInstall: String?) async -> Status {
        guard let scoutInstall, !scoutInstall.isEmpty else { return .noInstall }
        var request = URLRequest(url: baseURL.appending(path: "remux/segments/scan"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let body = Body(imdb: imdbID.rawValue, season: season, episode: episode, scout: scoutInstall)
        guard let encoded = try? JSONEncoder().encode(body) else { return .failed }
        request.httpBody = encoded

        guard let (data, response) = try? await http.data(for: request) else { return .failed }
        switch response.statusCode {
        case 202:
            return (try? JSONDecoder().decode(Answer.self, from: data)).flatMap { Status(rawValue: $0.status) }
                ?? .failed
        case 400: return .invalid
        case 401: return .unauthorized
        case 503: return .busy
        default: return .failed
        }
    }

    /// Scan an episode before it plays — a binge's next episode, while the current one still has half its runtime
    /// to go — unless SkipDB already knows its intro and credits. Nil when it does and nothing was asked.
    ///
    /// A scan reads the episode's opening minutes and its last eight from the debrid as fast as it will send
    /// them, so asked for as the episode starts it races playback for the very bytes playback reads first:
    /// Jordskott S1E3 auto-advanced into a scan that read 1.1 GB of the same file and stood frozen at 4 s for most
    /// of a minute. Asked ahead, the scan has long finished, and the start finds the segments already known.
    public func scanAhead(using skipDB: SkipDBClient, imdbID: IMDbID, season: Int, episode: Int,
                          scoutInstall: String?) async -> Status? {
        guard let scoutInstall, !scoutInstall.isEmpty else { return .noInstall }
        guard await !skipDB.segments(imdbID: imdbID, season: season, episode: episode).hasIntroAndOutro else {
            return nil
        }
        return await scan(imdbID: imdbID, season: season, episode: episode, scoutInstall: scoutInstall)
    }

    private struct Body: Encodable {
        let imdb: String
        let season: Int
        let episode: Int
        let scout: String
    }

    private struct Answer: Decodable {
        let status: String
    }
}
