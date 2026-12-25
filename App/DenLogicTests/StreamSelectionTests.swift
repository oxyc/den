import AetherEngine
import DenKit
import Foundation
import Testing
import UIKit
@testable import Den

@MainActor
@Suite("Stream selection, speed indicators, and slow-stream switching")
struct StreamSelectionTests {
    private static let mib = 1_048_576
    private static let gib = 1_073_741_824

    private func makeStream(id: Int, resolution: Resolution, sizeGiB: Double?,
                            readiness: SourceListReadiness? = .ready,
                            tier: SourceAvailabilityTier? = .instant) -> PlayerHost.Stream {
        var meta = StreamMetadata()
        meta.resolution = resolution
        if let sizeGiB { meta.sizeBytes = Int(sizeGiB * Double(Self.gib)) }
        let control = readiness.map {
            SourceControl(sourceOptionID: "opt-\(id)", readiness: $0, actions: $0 == .ready ? [.play] : [.prepare],
                          availabilityTier: tier)
        }
        return PlayerHost.Stream(id: id, label: "Release \(id)", metadata: meta,
                                 presentation: SourcePresentation(name: "Release \(id)"),
                                 sourceControl: control)
    }

    @Test("liveStreams preserves real SourcePresentation and SourceControl metadata")
    func liveStreamsCarriesPresentationAndControl() {
        let url = URL(string: "https://example.com/home-alone.mkv")!
        let presentation = SourcePresentation(name: "4K BluRay", description: "TrueHD · 54 GB")
        let control = SourceControl(sourceOptionID: "opt-ha", readiness: .ready, actions: [.play],
                                    availabilityTier: .instant)

        let streams = PlayerView.liveStreams(
            candidates: [url],
            label: { _ in "4K BluRay" },
            metadata: [:],
            presentations: [url: presentation],
            controls: [url: control],
            isDead: { _ in false }
        )

        #expect(streams.count == 1)
        #expect(streams[0].presentation == presentation)
        #expect(streams[0].sourceControl == control)
    }

    @Test("StreamRow bitrate and speed-fit indicators match DeliveryRate headroom")
    func streamRowBitrateAndSpeedFit() {
        let runtime: TimeInterval = 6_000   // 100 min movie
        let heavyBytes = 45 * Self.gib      // ~64 Mbps
        let lightBytes = 8 * Self.gib       // ~11.5 Mbps

        let heavyMbps = StreamRow.estimatedMbps(sizeBytes: heavyBytes, runtime: runtime)
        let lightMbps = StreamRow.estimatedMbps(sizeBytes: lightBytes, runtime: runtime)
        #expect(heavyMbps != nil && heavyMbps! > 60)
        #expect(lightMbps != nil && lightMbps! > 10 && lightMbps! < 13)
        #expect(StreamRow.sizeSummary(bytes: lightBytes, estimatedMbps: lightMbps) == "8.0 GB · ~11 Mbps")
        #expect(StreamRow.sizeSummary(bytes: lightBytes, estimatedMbps: nil) == "8.0 GB")

        #expect(StreamRow.speedFit(sizeBytes: lightBytes, runtime: runtime, linkMbps: 15) == .fits)
        #expect(StreamRow.speedFit(sizeBytes: heavyBytes, runtime: runtime, linkMbps: 15) == .mayBuffer)
        #expect(StreamRow.speedFit(sizeBytes: heavyBytes, runtime: runtime, linkMbps: nil) == nil)
    }

    @Test("Smallest first puts ready smaller streams first and tier filters narrow the list")
    func streamSelectionSortingAndFiltering() {
        let streams = [
            makeStream(id: 0, resolution: .uhd4k, sizeGiB: 55),
            makeStream(id: 1, resolution: .uhd4k, sizeGiB: 48),
            makeStream(id: 2, resolution: .fullHD1080, sizeGiB: 2, readiness: .preparing, tier: .strong),
            makeStream(id: 3, resolution: .fullHD1080, sizeGiB: 9),
            makeStream(id: 4, resolution: .uhd4k, sizeGiB: 14),
            makeStream(id: 5, resolution: .hd720, sizeGiB: nil),
        ]

        #expect(StreamSelectionView.availableTiers(in: streams) == [.uhd4k, .fullHD1080, .hd720])

        let smallest = StreamSelectionView.visibleStreams(streams, tier: nil, sort: .smallest)
        #expect(smallest.map(\.id) == [3, 4, 1, 0, 5, 2],
                "ready streams sorted ascending by size (unknown last), followed by non-ready downloads")

        let only1080 = StreamSelectionView.visibleStreams(streams, tier: .fullHD1080, sort: .quality)
        #expect(only1080.map(\.id) == [2, 3])
    }

    @Test("initialFocus lands on the recommended smaller stream when available, else current")
    func streamSelectionInitialFocus() {
        let streams = [
            makeStream(id: 0, resolution: .uhd4k, sizeGiB: 55),
            makeStream(id: 1, resolution: .fullHD1080, sizeGiB: 8),
        ]
        #expect(StreamSelectionView.initialFocus(current: 0, recommendedSmallerID: 1, streams: streams)
                == .recommended(1))
        #expect(StreamSelectionView.initialFocus(current: 0, recommendedSmallerID: nil, streams: streams)
                == .stream(0))
        #expect(StreamSelectionView.initialFocus(current: 1, recommendedSmallerID: 1, streams: streams)
                == .stream(1))
    }

    @Test("transport bar surfaces one-click smaller release action and avoids redundant rebuilds")
    func transportBarSmallerStreamAction() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        onShowStreams: {}, onShowDetails: nil, onExit: {})
        host.setStreams([
            makeStream(id: 0, resolution: .uhd4k, sizeGiB: 55),
            makeStream(id: 1, resolution: .fullHD1080, sizeGiB: 8),
        ], current: 0)

        var firstCalls = 0
        var secondCalls = 0
        host.setSmallerStreamAction(title: "Smaller (8.0 GB)", action: { firstCalls += 1 })
        let items = host.transportBarCustomMenuItems.compactMap { $0 as? UIAction }
        let smallerIdx = try #require(items.firstIndex { $0.title == "Smaller (8.0 GB)" })
        let streamsIdx = try #require(items.firstIndex { $0.title == "Streams" })
        #expect(smallerIdx < streamsIdx, "quick switch appears immediately before Streams")

        let builtAction = items[smallerIdx]
        host.setSmallerStreamAction(title: "Smaller (8.0 GB)", action: { secondCalls += 1 })
        let afterRefresh = host.transportBarCustomMenuItems.compactMap { $0 as? UIAction }
        #expect(afterRefresh[smallerIdx] === builtAction, "fresh closure with same title must not rebuild menu")

        builtAction.performWithSender(nil, target: nil)
        #expect(firstCalls == 0)
        #expect(secondCalls == 1)

        host.setSmallerStreamAction(title: nil, action: nil)
        #expect(!host.transportBarCustomMenuItems.compactMap { $0 as? UIAction }.contains { $0.title == "Smaller (8.0 GB)" })
    }

    @Test("mid-playback shortfall enables quick switch, prompts on hold, and resumes at playhead")
    func midPlaybackSlowStreamPromptAndQuickSwitch() async {
        let urlBig = URL(string: "https://example.com/big.mkv")!
        let urlSmall = URL(string: "https://example.com/small.mkv")!
        let model = PlayerModel(
            candidates: [urlBig, urlSmall],
            sizes: [urlBig: 45 * Self.gib, urlSmall: 8 * Self.gib],
            sourceReadiness: [urlBig: .ready, urlSmall: .ready],
            makeBackend: { kind in
                let stub = StubBackend(kind: kind)
                stub.loadResults = [true]
                return stub
            }
        )
        model.expectedRuntime = 6_000
        model.videoConfirmed = true
        model.state = .playing
        model.progress = PlaybackProgress(time: 600, duration: 6_000)

        // Spend the single automatic speed switch so `holdToBuffer` takes over on starvation.
        _ = model.playbackSession.switchForSpeed()
        let now = ProcessInfo.processInfo.systemUptime
        // Feed two origin samples 6 s apart at ~12 Mbps (< ~60 Mbps needed) with a dry buffer so hold triggers.
        model.playbackSession.sample(originBytes: 0, bufferSeconds: 0.2, playedMbps: 60, at: now - 6)
        model.playbackSession.sample(originBytes: 9_000_000, bufferSeconds: 0.2, playedMbps: 60, at: now)
        let hold = model.playbackSession.holdToBuffer(bufferSeconds: 0.2, enginePaused: false, started: true,
                                                      duration: 6_000, position: 600, at: now)
        guard case .begin = hold else {
            Issue.record("expected holdToBuffer to begin once the automatic switch budget is spent")
            return
        }
        model.updateBufferStatus(PlaybackTelemetry(engine: "test", bitrateMbps: 60, throughputMbps: 12,
                                                   bufferSeconds: 0.2, originBytes: 9_000_000))

        #expect(model.slowStream.isShort)
        #expect(model.slowStream.noticePresented)
        #expect(model.speedSwitchSuggestion?.index == 1)
        #expect(model.measuredLinkMbps != nil)

        await model.playSmallerSource(1)
        #expect(model.currentStreamIndex == 1)
        #expect(model.effectiveStartAt == 600)
        #expect(!model.slowStream.noticePresented)
        #expect(!model.slowStream.isShort)
    }

    @Test("waiting past the shortfall threshold prompts to switch even without a hold")
    func waitingOnShortfallPromptsToSwitch() {
        let urlBig = URL(string: "https://example.com/big.mkv")!
        let urlSmall = URL(string: "https://example.com/small.mkv")!
        let model = PlayerModel(
            candidates: [urlBig, urlSmall],
            sizes: [urlBig: 45 * Self.gib, urlSmall: 8 * Self.gib],
            sourceReadiness: [urlBig: .ready, urlSmall: .ready]
        )
        model.expectedRuntime = 6_000
        model.videoConfirmed = true
        model.state = .playing
        model.progress = PlaybackProgress(time: 600, duration: 6_000)
        model.playheadMovedAt = Date().addingTimeInterval(-12)

        let now = ProcessInfo.processInfo.systemUptime
        model.playbackSession.sample(originBytes: 0, bufferSeconds: 0.2, playedMbps: 60, at: now - 6)
        model.playbackSession.sample(originBytes: 9_000_000, bufferSeconds: 0.2, playedMbps: 60, at: now)
        model.updateBufferStatus(PlaybackTelemetry(engine: "test", bitrateMbps: 60, throughputMbps: 12,
                                                   bufferSeconds: 0.2, originBytes: 9_000_000))

        #expect(model.slowStream.isShort)
        #expect(model.slowStream.noticePresented)
        #expect(model.speedSwitchSuggestion?.index == 1)
    }
}
