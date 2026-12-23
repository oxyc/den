import Foundation
import Testing
@testable import DenKit

/// A person's combined credits can carry `adult: true` rows; the filmography must never show them, while a credit
/// with no flag (or `false`) stays.
@Suite("Filmography adult credits")
struct FilmographyAdultTests {
    private static let json = """
    {"cast":[
      {"id":1,"media_type":"movie","title":"Adult Movie","poster_path":"/a.jpg","adult":true,"character":"A"},
      {"id":2,"media_type":"movie","title":"Plain Movie","poster_path":"/b.jpg","adult":false,"character":"B"},
      {"id":3,"media_type":"tv","name":"Flagless Series","poster_path":null,"character":"C"},
      {"id":4,"media_type":"tv","name":"Adult Series","poster_path":"/d.jpg","adult":true,"character":"D"}
    ],"crew":[
      {"id":1,"media_type":"movie","title":"Adult Movie","poster_path":"/a.jpg","adult":true,"job":"Director",
       "department":"Directing"}
    ]}
    """

    private func entries() throws -> [FilmographyEntry] {
        let response = try JSONDecoder.tmdb.decode(TMDBWire.CombinedCreditsResponse.self, from: Data(Self.json.utf8))
        return (response.cast + response.crew).compactMap { $0.toEntry() }
    }

    @Test("the wire flag reaches the entry, and an absent flag is not adult")
    func decodesAdultFlag() throws {
        let byID = Dictionary(grouping: try entries(), by: { $0.item.tmdbID.rawValue })
        #expect(byID[1]?.allSatisfy(\.item.adult) == true)
        #expect(byID[2]?.first?.item.adult == false)
        #expect(byID[3]?.first?.item.adult == false)
    }

    @Test("the shared discovery rule drops adult credits and keeps poster-less ones")
    func visibleFilmographyDropsAdult() throws {
        let shown = ContentDiscoveryPreferences.visible(filmography: try entries())
        #expect(shown.map(\.item.tmdbID.rawValue).sorted() == [2, 3])
    }
}
