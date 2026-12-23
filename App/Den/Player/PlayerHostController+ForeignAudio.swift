import AetherEngine
import DenKit
import Foundation

/// Whether the file now playing carries any audio the viewer can use: reported once per source to
/// `PlayerModel.audioIsForeign`, which decides whether an automatic pick moves on.
struct ForeignAudioWatch {
    /// This source's audio has been judged, whatever the answer.
    var judged = false
    var task: Task<Void, Never>?
}

extension PlayerHostController {
    /// How long the engine's audio track list must stand still before it is judged: it enumerates incrementally, and
    /// a list read half-way would call a release foreign when the matching track simply had not arrived.
    static let foreignAudioSettle: Duration = .milliseconds(1500)

    /// Called whenever the engine's audio tracks, its state or the title's metadata change. Judges the list once it has stopped changing.
    func scheduleForeignAudioCheck() {
        guard !foreignAudioWatch.judged, onForeignOnlyAudio != nil, !engine.audioTracks.isEmpty else { return }
        foreignAudioWatch.task?.cancel()
        let streamID = currentStreamID
        foreignAudioWatch.task = Task { [weak self] in
            try? await Task.sleep(for: Self.foreignAudioSettle)
            guard !Task.isCancelled else { return }
            self?.judgeAudioLanguages(streamID: streamID)
        }
    }

    private func judgeAudioLanguages(streamID: Int) {
        guard !foreignAudioWatch.judged, streamID == currentStreamID, case .playing = engine.state else { return }
        // A movie's original language is fetched after playback starts. Judged without it, a Polish film with Polish
        // audio would read as foreign to an English preference, so the check waits (`setMeta` schedules it again).
        guard meta.originalLanguage != nil else { return }
        let languages = engine.audioTracks.map(\.language)
        guard !languages.isEmpty else { return }
        foreignAudioWatch.judged = true
        guard let found = TrackAutoPick.foreignOnlyAudio(
            trackLanguages: languages, original: meta.originalLanguage,
            preferred: [meta.preferredAudioLanguage].compactMap { $0 }, kept: keptAudioLanguage)
        else { return }
        onForeignOnlyAudio?(found, streamID)
    }

    /// A new source is a new file: its audio is judged afresh.
    func resetForeignAudioWatch() {
        foreignAudioWatch.task?.cancel()
        foreignAudioWatch = ForeignAudioWatch()
    }
}
