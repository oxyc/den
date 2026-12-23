import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Person filmography localization")
struct PersonFilmographyLocalizationTests {
    private func entry(_ id: Int, role: String, department: String) -> FilmographyEntry {
        FilmographyEntry(item: MediaItem(identifier: MediaIdentifier(id, .movie), title: "T\(id)", overview: "",
                                         posterPath: "/p.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil),
                         role: role, department: department)
    }

    @Test("every role heading and media filter resolves in Spanish and Swedish, and English stays as is",
          arguments: ["es", "sv"])
    func headingsAreTranslated(language: String) {
        let sections = PersonModel.creditSections([
            entry(1, role: "A", department: "Acting"), entry(2, role: "Director", department: "Directing"),
            entry(3, role: "Writer", department: "Writing"), entry(4, role: "Screenplay", department: "Writing"),
            entry(5, role: "Producer", department: "Production"), entry(6, role: "Gaffer", department: "Lighting"),
        ], knownFor: nil)
        #expect(sections.count == 6)
        let translated = Locale(identifier: language)
        let english = Locale(identifier: "en")
        for key in sections.map(\.title) + ["Show in filmography"] {
            #expect(AppLocalization.string(key, locale: english) == key)
            #expect(AppLocalization.string(key, locale: translated) != key, "\(key) is not translated for \(language)")
        }
        for filter in MediaTypeFilter.allCases where filter != .series {
            #expect(AppLocalization.string(filter.rawValue, locale: translated) != filter.rawValue)
        }
    }
}
