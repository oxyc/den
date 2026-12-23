import Foundation

extension TMDBWire {
    /// Appended title-screen subresources. Credits and recommendations are required because those calls used
    /// to fail the whole detail load. Videos deliberately decode best-effort, matching the former `try?` call.
    struct FullDetailAppend<Recommendation: Decodable>: Decodable {
        let credits: CreditsResponse
        let recommendations: Paged<Recommendation>
        let videos: VideosResponse?

        private enum CodingKeys: String, CodingKey { case credits, recommendations, videos }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            credits = try container.decode(CreditsResponse.self, forKey: .credits)
            recommendations = try container.decode(Paged<Recommendation>.self, forKey: .recommendations)
            videos = try? container.decode(VideosResponse.self, forKey: .videos)
        }
    }

    struct ExternalIDsResponse: Decodable {
        let imdbId: String?
        func toExternalIDs() -> ExternalIDs { ExternalIDs(imdb: IMDbID(imdbId)) }
    }
}
