import Foundation

/// One official classification observation published with the Atlas title record. `rating` is the
/// authority's original label; `normalizedAge` is Atlas's conservative filtering value and must not replace
/// that label in presentation. The remaining fields identify the assessed cut when the authority provides them.
public struct AtlasMaturityRating: Sendable, Hashable {
    public let authority: String
    public let authorityID: String
    public let rating: String
    public let normalizedAge: Int?
    public let assessed: String?
    public let runtimeMinutes: Int?
    public let format: String?
    /// The country or region the authority classifies for. Only a box-local provider's observation names it;
    /// a published label carries its authority's name alone.
    public let jurisdiction: String?

    public init(authority: String, authorityID: String, rating: String, normalizedAge: Int? = nil,
                assessed: String? = nil, runtimeMinutes: Int? = nil, format: String? = nil,
                jurisdiction: String? = nil) {
        self.authority = authority
        self.authorityID = authorityID
        self.rating = rating
        self.normalizedAge = normalizedAge
        self.assessed = assessed
        self.runtimeMinutes = runtimeMinutes
        self.format = format
        self.jurisdiction = jurisdiction
    }
}

/// Atlas's maturity answer for one title. The conservative minimum is filtering data; the observations are
/// the original public-authority labels a detail page may present as provenance.
public struct AtlasTitleMaturity: Sendable, Equatable {
    public let minimumAge: Int?
    public let ratings: [AtlasMaturityRating]
    /// Atlas's policy-aware direct-read answer. Older Atlas versions omit it, in which case clients fall back
    /// to the numeric age rule they used before 0.96.
    public let eligible: Bool?
    /// Observations a box-local provider fetched live (`runtimeMaturityRatings`), kept apart from the published
    /// `ratings` so each keeps its own provenance. Empty when no provider applied or Atlas predates the field.
    public let runtimeRatings: [AtlasMaturityRating]

    public init(minimumAge: Int?, ratings: [AtlasMaturityRating], eligible: Bool? = nil,
                runtimeRatings: [AtlasMaturityRating] = []) {
        self.minimumAge = minimumAge
        self.ratings = ratings
        self.eligible = eligible
        self.runtimeRatings = runtimeRatings
    }
}

/// The typed result of a presentation lookup: an Atlas from before the title route is quiet absence, while every
/// other failure throws so the screen can offer Retry.
public enum AtlasMaturityOutcome: Sendable, Equatable {
    case unsupported
    case available(AtlasTitleMaturity)
}

/// Which official rating a title shows and where it came from, decided once for every Apple target (the Web
/// clients apply the same order). Published labels lead in Atlas's order; a live provider's observation follows
/// unless it repeats a published one. Atlas's normalized age is filtering data and is never part of the line.
public enum MaturityProvenance {
    public static func presented(_ answer: AtlasTitleMaturity) -> [AtlasMaturityRating] {
        var seen = Set(answer.ratings.map { Self.key($0) })
        var result = answer.ratings
        for live in answer.runtimeRatings where seen.insert(Self.key(live)).inserted { result.append(live) }
        return result
    }

    /// "Authority label (cut, jurisdiction)" per observation, in order. `minutes` renders the localized runtime.
    public static func line(_ ratings: [AtlasMaturityRating], minutes: (Int) -> String) -> String {
        ratings.map { rating in
            var context: [String] = []
            if let format = rating.format, !format.isEmpty { context.append(format) }
            if let runtime = rating.runtimeMinutes { context.append(minutes(runtime)) }
            if let jurisdiction = rating.jurisdiction, !jurisdiction.isEmpty {
                context.append(jurisdiction.uppercased())
            }
            let suffix = context.isEmpty ? "" : " (\(context.joined(separator: ", ")))"
            return "\(rating.authority) \(rating.rating)\(suffix)"
        }.joined(separator: "  ·  ")
    }

    private static func key(_ rating: AtlasMaturityRating) -> String { "\(rating.authorityID)\u{1F}\(rating.rating)" }
}

extension AddonClient {
    /// den-atlas `GET /index/title/{movie|series}/{id}.json` (0.95.0+) — the conservative filtering age and
    /// every redistributable official observation behind it. An older Atlas omits both fields and decodes as
    /// unknown/empty, so adding presentation never makes Detail depend on the new store format.
    public func titleMaturity(_ identifier: MediaIdentifier) async throws -> AtlasTitleMaturity {
        let segment = identifier.mediaType == .tv ? "series" : "movie"
        let url = try policyURL("index/title/\(segment)/\(identifier.id.rawValue).json")
        guard url.scheme == "https" || Self.isLocalHost(url) else { throw AddonError.insecureScheme }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, _) = try await send(request, maxBytes: 256 * 1024)
        let answer = try decode(Wire.TitleMaturityResponse.self, data)
        return AtlasTitleMaturity(minimumAge: answer.minimumAge, ratings: Self.observations(answer.maturityRatings),
                                  eligible: answer.eligible,
                                  runtimeRatings: Self.observations(answer.runtimeMaturityRatings))
    }

    private static func observations(_ wire: [Wire.MaturityRating]?) -> [AtlasMaturityRating] {
        (wire ?? []).compactMap { observation -> AtlasMaturityRating? in
            guard let authority = observation.authority?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !authority.isEmpty,
                  let authorityID = observation.authorityID?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !authorityID.isEmpty,
                  let rating = observation.rating?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rating.isEmpty else { return nil }
            return AtlasMaturityRating(authority: authority, authorityID: authorityID, rating: rating,
                                       normalizedAge: observation.normalizedAge, assessed: observation.assessed,
                                       runtimeMinutes: observation.runtimeMinutes, format: observation.format,
                                       jurisdiction: observation.jurisdiction)
        }
    }
}
