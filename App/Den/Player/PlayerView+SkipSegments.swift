import DenKit
import SwiftUI

/// Intro / recap / credits segments for the title being played.
extension PlayerView {
    /// Resolves intro/recap/credits skip segments (SkipDB) for this title, keyed by its IMDb id.
    /// A manual Skip button shows whenever a segment is known; auto-skip follows the setting.
    func resolveSkipSegments() async {
        guard let mediaID else {
            DenLog.shared.debug(.player, "play[\(playTraceID)] skip lookup: no media id")
            return
        }
        DenLog.shared.info(.player, "play[\(playTraceID)] skip lookup: resolving IMDb id")
        guard let imdb = try? await app.discovery.detail(mediaID).imdb else {
            DenLog.shared.warning(.player, "play[\(playTraceID)] skip lookup: IMDb id unavailable")
            return
        }
        guard let model = await playerModelForSkipLookup() else { return }
        model.autoSkip = app.preferences.autoSkipSegments
        let skipDB = SkipDBClient(httpClient: app.http, baseURL: DenEdge.baseURL())

        // Ask immediately without duration: this produces a manual-safe, non-auto-skipping answer and avoids
        // losing a short intro while a physical Apple TV decoder is still discovering the runtime.
        await fetchSkipSegments(using: skipDB, imdb: imdb, model: model, duration: nil)
        // Then upgrade to encode-aligned timings as soon as duration arrives. Do not give up after a short
        // startup timeout: a cold remux or stream fallback can take longer than 15 s, and skipping the
        // aligned fetch leaves SkipDB stuck at unaligned confidence (0.75) where auto-skip never fires.
        while model.progress.duration <= 0, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard !Task.isCancelled else { return }
        await fetchSkipSegments(using: skipDB, imdb: imdb, model: model, duration: model.progress.duration)

        if !model.skipSegments.hasIntroAndOutro, let season = seasonNumber, let episode = episodeNumber {
            await requestSegmentScan(imdb: imdb, season: season, episode: episode)
        }
        await refreshSkipSegmentsAfterScan(using: skipDB, imdb: imdb, model: model)
    }

    private func playerModelForSkipLookup() async -> PlayerModel? {
        // The model is built in a sibling view task. Wait briefly rather than dropping an early answer into nil.
        for _ in 0..<40 where model == nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard !Task.isCancelled, let model else {
            DenLog.shared.warning(.player, "play[\(playTraceID)] skip lookup: player model unavailable")
            return nil
        }
        return model
    }

    private func fetchSkipSegments(using skipDB: SkipDBClient, imdb: IMDbID,
                                   model: PlayerModel, duration: Double?) async {
        DenLog.shared.info(.player, "play[\(playTraceID)] " + SkipSegmentDiagnostics.lookupRequest(
            alignment: duration == nil ? .unaligned : .aligned
        ))
        let found = await skipDB.segments(
            imdbID: imdb, season: seasonNumber, episode: episodeNumber,
            durationSeconds: duration.map(Int.init))
        guard !Task.isCancelled else { return }
        DenLog.shared.info(.player, "play[\(playTraceID)] " + SkipSegmentDiagnostics.lookupResult(found))
        model.skipSegments = model.skipSegments.adding(found)
    }

    private func refreshSkipSegmentsAfterScan(using skipDB: SkipDBClient, imdb: IMDbID,
                                              model: PlayerModel) async {
        // A miss starts a scan on the box (den-edge → den-remux) whose result lands ~20–60 s later, and the
        // credits are only scanned from the file's end, so ask again at ~45 s, ~120 s and 12 min before the end.
        for delay in [45.0, 75.0] where !model.skipSegments.hasIntroAndOutro {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            await fetchSkipSegments(using: skipDB, imdb: imdb, model: model,
                                    duration: model.progress.duration > 0 ? model.progress.duration : nil)
        }
        while !model.skipSegments.hasIntroAndOutro, !Task.isCancelled {
            let p = model.progress
            if p.duration > 0, p.time >= p.duration - 12 * 60 {
                await fetchSkipSegments(using: skipDB, imdb: imdb, model: model, duration: p.duration)
                return
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// Asks den-remux to detect this episode's intro and credits, once per play. Needs a Den Hearth install, which
    /// supplies Scout's release list. The log line carries the status only; the install URL holds the user's token.
    func requestSegmentScan(imdb: IMDbID, season: Int, episode: Int) async {
        guard let install = await app.segmentScanInstall() else {
            DenLog.shared.debug(.player, "segment scan: skipped, no Hearth install")
            return
        }
        let status = await SegmentScanClient(httpClient: app.http, baseURL: DenEdge.baseURL())
            .scan(imdbID: imdb, season: season, episode: episode, scoutInstall: install)
        DenLog.shared.info(.player, SkipSegmentDiagnostics.segmentScan(operation: .scan, status: status))
    }
}
