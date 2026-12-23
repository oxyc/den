@testable import Den
import DenKit
import Foundation
import Nuke
import Testing

@Suite("Mobile image cache parity", .serialized)
struct MobileImagePipelineTests {
    @Test("shared artwork honors HTTP caching instead of serially encoding processed copies")
    func sharedArtworkUsesHTTPResponseCache() {
        DenImagePipeline.configure()

        let configuration = ImagePipeline.shared.configuration
        let loader = configuration.dataLoader as? DataLoader
        #expect(loader != nil)
        #expect(loader?.session.configuration.requestCachePolicy == .useProtocolCachePolicy)
        #expect(configuration.dataCache == nil)
        // A hosted test run gets its own memory-only response cache, so no test writes the device's shared
        // on-disk artwork cache; the shipped app uses `DataLoader.sharedUrlCache` at `diskCapacity` instead.
        let cache = loader?.session.configuration.urlCache
        #expect(cache != nil)
        #expect(cache !== DataLoader.sharedUrlCache)
        #expect(cache?.memoryCapacity == DenImagePipeline.responseMemoryCapacity)
        #expect(cache?.diskCapacity == 0)
        #expect(configuration.imageDecodingQueue.maxConcurrentOperationCount == 3)
        #expect(configuration.imageProcessingQueue.maxConcurrentOperationCount == 3)
        #expect(configuration.imageDecompressingQueue.maxConcurrentOperationCount == 3)
    }

    @Test("poster URLs choose the smallest source that covers the rendered pixels")
    func posterSourceSelection() {
        #expect(DenImagePipeline.posterSize(displayWidth: 132, displayScale: 3) == .w500)
        #expect(DenImagePipeline.posterSize(displayWidth: 164, displayScale: 2) == .w342)
        #expect(DenImagePipeline.posterSize(displayWidth: 220, displayScale: 1) == .w342)
        #expect(DenImagePipeline.posterSize(displayWidth: nil, displayScale: 3) == .w500)
        #expect(DenImagePipeline.posterSize(displayWidth: 900, displayScale: 3) == .w500)
        #expect(DenImagePipeline.railPosterSize(displayWidth: 132, displayScale: 3) == .w342)
        #expect(DenImagePipeline.railPosterSize(displayWidth: 164, displayScale: 2) == .w342)
        #expect(DenImagePipeline.railPosterSize(displayWidth: 220, displayScale: 3) == .w500)
    }

    @Test("visible and prefetched posters share the view-scale request and cache identity")
    @MainActor
    func posterRequestUsesServerSizedImageDirectly() throws {
        let item = MediaItem(
            identifier: MediaIdentifier(1, .movie), title: "Poster", overview: "",
            posterPath: "/poster.jpg", backdropPath: nil, voteAverage: 0, releaseDate: nil
        )
        let visibleURL = try #require(MobilePosterCard.posterURL(item, width: 220, displayScale: 2))
        let request = try #require(MobilePosterCard.posterRequest(item, width: 220, displayScale: 2))
        let repeated = try #require(MobilePosterCard.posterRequest(item, width: 220, displayScale: 2))
        let oneXURL = try #require(MobilePosterCard.posterURL(item, width: 220, displayScale: 1))

        #expect(visibleURL.path.contains("/w500/"))
        #expect(oneXURL.path.contains("/w342/"))
        #expect(request.urlRequest?.url == visibleURL)
        #expect(request.imageId == visibleURL.absoluteString)
        #expect(repeated.imageId == request.imageId, "an unchanged view scale keeps the same Nuke cache identity")
        #expect(request.processors.isEmpty)
    }

    @Test("custom artwork sessions retain origin-driven response caching")
    func artworkCacheControlConfiguration() {
        let cache = URLCache(memoryCapacity: 1_048_576, diskCapacity: 1_048_576)
        let configuration = URLSessionConfiguration.default
        configuration.urlCache = cache
        let loader = DenImagePipeline.cachedLoader(configuration: configuration)
        #expect(loader.session.configuration.requestCachePolicy == .useProtocolCachePolicy)
        #expect(loader.session.configuration.urlCache === cache)
        #expect(loader.session.configuration.urlCache?.memoryCapacity == 1_048_576)
    }
}
