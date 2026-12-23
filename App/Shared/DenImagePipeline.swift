import DenKit
import Foundation
import Nuke
import UIKit

/// Configures the shared Nuke pipeline (CC-15 / V2-29; images are the biggest
/// perceived-speed lever): off-main decode to display-ready bitmaps, a bounded
/// **memory cap** (~120 MB — Apple TV 4K has 3 GB *shared* RAM; stay well under
/// ~1 GB resident; **validate on device**), and a large disk cache.
enum DenImagePipeline {
    private final class MetricsDelegate: ImagePipelineDelegate, @unchecked Sendable {
        func imageTask(_ task: ImageTask, didReceiveEvent event: ImageTask.Event, pipeline: ImagePipeline) {
            switch event {
            case .finished(.success(let response)):
                switch response.cacheType {
                case .memory?: Perf.signposter.emitEvent("image: memory hit")
                case .disk?: Perf.signposter.emitEvent("image: data-cache hit")
                case nil: Perf.signposter.emitEvent("image: HTTP or network")
                }
            case .finished(.failure):
                Perf.signposter.emitEvent("image: failed")
            case .cancelled:
                Perf.signposter.emitEvent("image: cancelled")
            case .preview, .progress:
                break
            }
        }
    }

    private static let metrics = MetricsDelegate()
    private final class TransportMetricsDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            didFinishCollecting metrics: URLSessionTaskMetrics
        ) {
            guard let source = metrics.transactionMetrics.last?.resourceFetchType else { return }
            switch source {
            case .localCache: Perf.signposter.emitEvent("image transport: URL cache")
            case .networkLoad: Perf.signposter.emitEvent("image transport: network")
            case .serverPush: Perf.signposter.emitEvent("image transport: server push")
            case .unknown: Perf.signposter.emitEvent("image transport: unknown")
            @unknown default: Perf.signposter.emitEvent("image transport: unknown")
            }
        }
    }
    private static let transportMetrics = TransportMetricsDelegate()
    private final class ObserverToken: @unchecked Sendable {
        let value: NSObjectProtocol
        init(_ value: NSObjectProtocol) { self.value = value }
        deinit { NotificationCenter.default.removeObserver(value) }
    }

    /// ~120 MB memory cap for decoded images.
    static let memoryCostLimit = 120 * 1024 * 1024
    /// 300 MB protocol-aware HTTP response cache.
    static let diskCapacity = 300 * 1024 * 1024
    static let responseMemoryCapacity = 48 * 1024 * 1024

    /// Pick the smallest TMDB poster rendition that covers the rendered pixel width. This is the native
    /// equivalent of Web's `srcset`: Retina phones usually need w500 for a 132-170pt card, while Apple TV's
    /// 200-220pt cards remain sharp with w342 at its 1x display scale. Poster walls never request `original`.
    static func posterSize(displayWidth: CGFloat?, displayScale: CGFloat) -> TMDBImage.PosterSize {
        guard let displayWidth else { return .w500 } // Flexible mobile grids can approach half the viewport.
        let pixels = displayWidth * displayScale
        if pixels <= 154 { return .w154 }
        if pixels <= 185 { return .w185 }
        if pixels <= 342 { return .w342 }
        return .w500
    }

    /// Horizontal rails deliberately match Web's portrait rendition. Their cards are briefly onscreen while
    /// scrolling, so decoding w500 for a 132-164pt slot costs substantially more than the small Retina sharpness
    /// gain. Flexible two-column grids and detail posters continue through `posterSize` and may request w500.
    static func railPosterSize(displayWidth: CGFloat, displayScale: CGFloat) -> TMDBImage.PosterSize {
        if displayWidth <= 185 { return .w342 }
        return posterSize(displayWidth: displayWidth, displayScale: displayScale)
    }

    /// A 4K display is the one place a 1280-wide backdrop visibly upscales — 3×, on the largest image in
    /// the app. tvOS lays out 1920×1080 points, so 4K output is a display scale of 2.
    static func isUHD(displayScale: CGFloat) -> Bool { displayScale >= 2 }

    /// The billboard / detail backdrop size: TMDB's original on a 4K display, w1280 otherwise.
    static func heroBackdropSize(displayScale: CGFloat) -> TMDBImage.BackdropSize {
        isUHD(displayScale: displayScale) ? .original : .w1280
    }

    /// A billboard slide's backdrop: the original only while its tab is on screen. A hidden tab's billboard, and
    /// every slide warmed ahead of time, use w1280, so a decoded 4K bitmap (~33 MB) exists only for what is shown.
    static func billboardBackdropSize(displayScale: CGFloat, onScreen: Bool) -> TMDBImage.BackdropSize {
        onScreen ? heroBackdropSize(displayScale: displayScale) : .w1280
    }

    /// Full-resolution hero art, kept apart from the poster cache: one decoded 4K bitmap is ~33 MB. Keeping only
    /// the current hero avoids retaining another full-screen bitmap after playback or navigation.
    private static let heroCache: ImageCache = {
        let cache = ImageCache()
        cache.costLimit = 36 * 1024 * 1024
        cache.countLimit = 1
        return cache
    }()

    static let hero: ImagePipeline = {
        return ImagePipeline(delegate: metrics) {
            $0.imageCache = heroCache
            $0.dataLoader = DenImagePipeline.cachedLoader()
            $0.isProgressiveDecodingEnabled = false
        }
    }()

    /// Let URLSession obey each origin's Cache-Control, ETag, Last-Modified and no-store directives. This gives
    /// artwork the same freshness contract as WebKit without Nuke's separate time-agnostic original-data cache.
    static func cachedLoader(configuration: URLSessionConfiguration = DataLoader.defaultConfiguration) -> DataLoader {
        configuration.requestCachePolicy = .useProtocolCachePolicy
        let loader = DataLoader(configuration: configuration)
        loader.delegate = transportMetrics
        return loader
    }

    static func configure(log: DenLog = .shared) {
        let testRun = TestRunEdgeGuard.isTestRun(arguments: ProcessInfo.processInfo.arguments,
                                                 environment: ProcessInfo.processInfo.environment)
        ImageCache.shared.costLimit = memoryCostLimit
        ImageCache.shared.countLimit = 400
        if !testRun {
            DataLoader.sharedUrlCache.memoryCapacity = responseMemoryCapacity
            DataLoader.sharedUrlCache.diskCapacity = diskCapacity
        }

        let configuration: URLSessionConfiguration
        if testRun {
            configuration = .ephemeral
            configuration.urlCache = URLCache(
                memoryCapacity: responseMemoryCapacity, diskCapacity: 0, diskPath: nil
            )
        } else {
            configuration = DataLoader.defaultConfiguration
        }

        let pipeline = ImagePipeline(delegate: metrics) {
            $0.dataLoader = cachedLoader(configuration: configuration)
            $0.isProgressiveDecodingEnabled = false   // posters aren't progressive
            // Nuke's defaults serialize all image decoding. A shelf can reveal 8-12 cached JPEGs together;
            // one decoder makes those otherwise-local hits visibly waterfall while most phone/TV cores sit idle.
            $0.imageDecodingQueue.maxConcurrentOperationCount = 3
            $0.imageProcessingQueue.maxConcurrentOperationCount = 3
            $0.imageDecompressingQueue.maxConcurrentOperationCount = 3
        }
        ImagePipeline.shared = pipeline
        _ = memoryWarningObserver
        log.info(.app, "image pipeline configured (mem cap \(memoryCostLimit / 1_048_576)MB)")
    }

    /// Decoded-image retention around a playback session. Costs are Nuke's byte estimates, not process memory.
    static func logCacheSizes(_ event: String, log: DenLog = .shared) {
        log.info(.perf, "image caches \(event): shared=\(ImageCache.shared.totalCount) image(s)/"
                 + "\(megabytes(ImageCache.shared.totalCost))MB, hero=\(heroCache.totalCount) image(s)/"
                 + "\(megabytes(heroCache.totalCost))MB")
    }

    private static func megabytes(_ bytes: Int) -> String {
        String(format: "%.1f", Double(bytes) / 1_048_576)
    }

    /// Nuke also reacts to memory pressure, but owning the response here guarantees both the shared and separate
    /// hero caches are emptied together and leaves one diagnostic line with what was released.
    private static let memoryWarningObserver = ObserverToken(
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { _ in
            let shared = ImageCache.shared.totalCost
            let hero = heroCache.totalCost
            ImageCache.shared.removeAll()
            heroCache.removeAll()
            DenLog.shared.notice(.perf, "memory warning: emptied image caches (shared="
                                 + "\(megabytes(shared))MB, hero=\(megabytes(hero))MB)")
        }
    )
}
