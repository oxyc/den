import Foundation

/// When leaving a title counts as having finished it.
///
/// A raw `time / duration` left an episode stopped in its end credits at 0.9-something, under the
/// watched threshold, so it stayed in Continue Watching and resumed into its own credits. Where the
/// credits begin is known more often than not, so reaching them is the finish line.
public enum WatchCompletion {
    /// Names a container chapter gets when it holds the end credits.
    private static let creditsChapterNames: Set<String> = [
        "credits", "end credits", "closing credits", "ending", "ending credits", "end", "outro", "ed",
    ]

    /// Where the end credits start, or nil when nothing says.
    ///
    /// SkipDB's outro wins; otherwise a chapter named like the credits. Either must sit in the back half,
    /// so a mislabelled early chapter can't mark something finished twenty minutes in.
    public static func creditsStart(outro: TimeInterval?, chapters: [(name: String, start: TimeInterval)],
                                    duration: TimeInterval) -> TimeInterval? {
        guard duration > 0 else { return nil }
        let plausible = { (start: TimeInterval) in start >= duration / 2 && start < duration }
        if let outro, plausible(outro) { return outro }
        return creditsChapter(chapters: chapters, duration: duration)?.start
    }

    /// The end credits as a skippable segment, from a chapter named like them: it runs to the next chapter (a
    /// post-credits scene keeps its own) or to the end. What the Skip Credits button offers when SkipDB has no
    /// outro. Confidence 1: a chapter is the file's own mark, so its times fit this encode exactly.
    public static func creditsChapter(chapters: [(name: String, start: TimeInterval)],
                                      duration: TimeInterval) -> SkipSegment? {
        guard duration > 0 else { return nil }
        let starts = chapters.map(\.start).sorted()
        guard let start = chapters
            .filter({ creditsChapterNames.contains($0.name.trimmingCharacters(in: .whitespaces).lowercased()) })
            .map(\.start)
            .filter({ $0 >= duration / 2 && $0 < duration })
            .min() else { return nil }
        let end = starts.first { $0 > start } ?? duration
        return SkipSegment(kind: .outro, start: start, end: end)
    }

    /// Whether the playhead has reached the end credits: the `creditsReached` both native players hand to
    /// `PlaybackProgressPersistencePolicy`, judged from SkipDB's outro and the file's chapters the same way on each.
    public static func reachedCredits(time: TimeInterval, duration: TimeInterval, outro: TimeInterval?,
                                      chapters: [(name: String, start: TimeInterval)]) -> Bool {
        guard let start = creditsStart(outro: outro, chapters: chapters, duration: duration) else { return false }
        return time >= start
    }
}
