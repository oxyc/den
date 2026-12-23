import Foundation

/// When a title page's play button says "Resume" rather than "Play", the same on every client. A series resumes
/// once any of its episodes is watched (the button carries on from where the viewer is, whichever episode is
/// open on the page); a film resumes while it is in progress.
public enum TitlePrimaryAction {
    /// A series with at least one watched episode, from its watch state; nil (not known yet) plays.
    public static func seriesResumes(_ state: SeriesWatchState?) -> Bool {
        (state?.watchedCount ?? 0) > 0
    }

    /// How far into a film the viewer is while it is in progress; nil once watched or not started.
    public static func movieResumeFraction(_ record: LibraryRecord?) -> Double? {
        guard let record, record.status.value == .inProgress else { return nil }
        return record.progress.value
    }

    /// Whether the play button of a `mediaType` title says "Resume".
    public static func resumes(mediaType: MediaType, series: SeriesWatchState?, record: LibraryRecord?) -> Bool {
        switch mediaType {
        case .tv: seriesResumes(series)
        case .movie: movieResumeFraction(record) != nil
        case .person: false
        }
    }
}
