import AVFoundation
import Combine
import DenKit
import DenLibraryClient
import Foundation
import Observation
import UIKit

extension MobileNativePlaybackCoordinator {
    static func validSources(_ sources: [MobilePlaybackSource]) -> [MobilePlaybackSource] {
        var seen = Set<String>()
        return sources.filter { source in
            let hasLabel = !source.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasPresentationDetail = source.usesSourcePresentation
                && !(source.detail?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            return !source.id.isEmpty && (hasLabel || hasPresentationDetail) && seen.insert(source.id).inserted
        }
    }

    // The resume lookup deliberately receives and revalidates the exact state, library, and profile authority.
    // swiftlint:disable:next function_parameter_count
    static func resumeStart(
        item: MediaItem, episode: EpisodeCoord?, runtimeMinutes: Int?,
        runtimeContext: MobileEpisodeRuntimeContext?, state: MobileAppState,
        library: LibraryModel, context: MobileContentContext
    ) async -> TimeInterval {
        guard context.isCurrent(in: state, library: library) else { return 0 }
        guard let episode else { return library.resumeStart(for: item.identifier, runtimeMinutes: runtimeMinutes) }
        let projection: EpisodeLibraryModel?
        if let session = state.pairedLibrarySession, session.library === library {
            projection = session.episodes
        } else if state.localLibrary === library {
            projection = state.localEpisodes
        } else {
            projection = nil
        }
        guard let projection else { return 0 }
        let selection = await projection.selections(for: item.identifier)
            .first(where: { $0.coord == episode })
        guard context.isCurrent(in: state, library: library) else { return 0 }
        // Only the episode's own runtime: the series' average would restart a long finale partway through.
        return PlaybackResume.episodeStart(
            progress: selection?.progress ?? 0, seconds: selection?.seconds,
            episodeRuntimeMinutes: runtimeContext?.exact[episode]
        )
    }

    /// The release an automatic Play opens: the one a movie was last played from on this device, so a resume lands in
    /// the same cut (`MovieReleaseMemory`, as Apple TV's Play does); else the top of the ranked list, unless the
    /// delivery rate measured on this network says it can't play through (`DeliveryRate.autoPickIndex`). The picker
    /// keeps the ranked order. Fallback walks forward from a ranked pick, and from the top of the list after a failed
    /// last-played one (`MobileAddonCapabilityBridge.fallbackOrder`).
    static func automaticChoice(
        _ sources: [MobilePlaybackSource], runtime: TimeInterval?, ceilingMbps: Double?
    ) -> MobilePlaybackSource? {
        let sources = sources.filter(\.canPlay)
        guard !sources.isEmpty else { return nil }
        if let lastPlayed = sources.first(where: \.lastPlayed) { return lastPlayed }
        let index = DeliveryRate.autoPickIndex(
            sizes: sources.map(\.facts.sizeBytes),
            ready: sources.map { $0.facts.readiness == .ready },
            runtime: runtime, ceilingMbps: ceilingMbps,
            tiers: sources.map(\.facts.availabilityTier)
        )
        guard let index else { return sources.first }
        DenLog.shared.info(.player, "mobile auto-pick: release \(index + 1)/\(sources.count) — the top one is not "
            + "ready, reports a weaker availability tier, or is too heavy for the measured "
            + "\(String(format: "%.1f", ceilingMbps ?? 0)) Mbps")
        return sources[index]
    }

    static func expectedRuntime(minutes: Int?) -> TimeInterval? {
        guard let minutes, minutes > 0 else { return nil }
        let seconds = TimeInterval(minutes) * 60
        return seconds.isFinite ? seconds : nil
    }

    /// What plays after `current` (`EpisodeLibraryModel.nextEpisode`: the shared policy's answer over the TMDB shape).
    static func episode(after current: EpisodeCoord?, series: MediaIdentifier,
                        in projection: EpisodeLibraryModel?) async -> EpisodeCoord? {
        guard let current, let projection else { return nil }
        return await projection.nextEpisode(after: current, for: series)
    }
}
