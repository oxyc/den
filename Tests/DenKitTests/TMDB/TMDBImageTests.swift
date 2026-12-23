import Foundation
import Testing
@testable import DenKit

@Suite("TMDB image URLs")
struct TMDBImageTests {
    let img = TMDBImage()

    @Test("builds right-sized poster/backdrop/profile/still URLs")
    func test_image_builds() {
        #expect(img.poster("/abc.jpg")?.absoluteString == "https://image.tmdb.org/t/p/w342/abc.jpg")
        #expect(img.poster("/abc.jpg", .w185)?.absoluteString == "https://image.tmdb.org/t/p/w185/abc.jpg")
        #expect(img.backdrop("/b.jpg", .w1280)?.absoluteString == "https://image.tmdb.org/t/p/w1280/b.jpg")
        #expect(img.profile("/p.jpg")?.absoluteString == "https://image.tmdb.org/t/p/w185/p.jpg")
        #expect(img.still("/s.jpg")?.absoluteString == "https://image.tmdb.org/t/p/w300/s.jpg")
        #expect(img.still("/s.jpg", .w500)?.absoluteString == "https://image.tmdb.org/t/p/w500/s.jpg")
    }

    @Test("tolerates a path without a leading slash")
    func test_image_noLeadingSlash() {
        #expect(img.poster("abc.jpg")?.absoluteString == "https://image.tmdb.org/t/p/w342/abc.jpg")
    }

    @Test("nil/empty path → nil URL (no broken image request)")
    func test_image_nilEmpty() {
        #expect(img.poster(nil) == nil)
        #expect(img.poster("") == nil)
        #expect(img.backdrop(nil) == nil)
    }

    @Test("honors a custom base URL (from /configuration)")
    func test_image_customBase() {
        let custom = TMDBImage(baseURL: URL(string: "https://cdn.example/img/")!)
        #expect(custom.poster("/x.jpg", .w500)?.absoluteString == "https://cdn.example/img/w500/x.jpg")
    }
}
