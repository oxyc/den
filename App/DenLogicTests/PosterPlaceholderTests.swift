import Testing
@testable import Den

/// A poster card prints its title under the artwork, so the artwork's placeholder names the title only where
/// there is no artwork to wait for. Labelling a still-loading box showed every title twice on a slow row.
@MainActor
@Suite("Poster placeholder")
struct PosterPlaceholderTests {
    @Test("a poster that is still loading shows an unlabelled box")
    func loadingIsUnlabelled() {
        #expect(!PosterImage.labelsPlaceholder(hasArtwork: true, failed: false))
    }

    @Test("a title with no artwork, or artwork that failed, is named in the box")
    func missingArtworkIsLabelled() {
        #expect(PosterImage.labelsPlaceholder(hasArtwork: false, failed: false))
        #expect(PosterImage.labelsPlaceholder(hasArtwork: true, failed: true))
    }
}
