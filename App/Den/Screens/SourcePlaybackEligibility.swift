import DenKit
import Foundation

/// The candidates a manual Sources selection is allowed to hand to the player. Legacy responses retain their
/// standard Stremio playback behaviour; once an addon advertises source-presentation, only its explicit play action
/// grants playback, including for candidates the player would reach automatically after the selected URL fails.
enum SourcePlaybackEligibility {
    static func playableSources(in sources: [RankedStream]) -> [RankedStream] {
        sources.filter(canPlay)
    }

    static func candidates(in sources: [RankedStream], selected: RankedStream) -> [URL] {
        guard canPlay(selected) else { return [] }
        return sources.drop { $0.stream.url != selected.stream.url }
            .filter(canPlay)
            .map(\.stream.url)
    }

    static func canPlay(_ source: RankedStream) -> Bool {
        source.stream.sourceControl?.primaryAction == .play || source.stream.sourceControl == nil
    }
}
