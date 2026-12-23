import DenKit
import Foundation

extension EpisodeProgressStore {
    /// Give marks that arrived with no display a name, so Continue Watching can show them at all.
    ///
    /// A mark's display is local decoration: the wire carries progress, seconds and un-watch stamps, never
    /// text (`spec/wire/library-v2.md` §3, "What rows don't carry"). So a mark synced from another device — or
    /// restored onto this one after a reinstall — arrives nameless, and `continueWatching()` drops anything
    /// with an empty title. The position is present and correct, and the row shows nothing: exactly how a
    /// half-watched series "disappears" after reinstalling while its seconds sit safely in the log.
    ///
    /// The web already repairs this from TMDB, which is why the two apps show different lists rather than the
    /// same short one. This mirrors `LibraryModel.hydrateMissingDisplay` deliberately, rather than inventing a
    /// second repair: one series resolved once per session, decoration only, never touching progress.
    func hydrateMissingContinueDisplay() async {
        await ready()
        guard resolveDisplay != nil else { return }
        // Walked off the main thread: it reads every mark and every watched episode's key (8,130 on the Apple TV),
        // and a log merge at launch asks for it inside the frame that follows the shell's first.
        let (marks, watchedKeys, shapes) = (self.marks, self.watchedKeys, self.shapes)
        let namesBySeries = await Task.detached(priority: .utility) {
            Self.seriesNeedingDisplay(marks: marks, watchedKeys: watchedKeys, shapes: shapes)
        }.value
        await hydrateMissingContinueDisplay(namesBySeries)
    }

    /// Each series with a nameless mark, with those marks' keys, and each series known only through watched flags
    /// whose layout carries no title either.
    nonisolated static func seriesNeedingDisplay(marks: [String: Mark], watchedKeys: Set<String>,
                                                 shapes: [String: SeriesShape]) -> [MediaIdentifier: Set<String>] {
        var namesBySeries: [MediaIdentifier: Set<String>] = [:]
        for (name, mark) in marks where mark.title.isEmpty {
            guard let type = MediaType(rawValue: mark.type) else { continue }
            namesBySeries[MediaIdentifier(mark.id, type), default: []].insert(name)
        }
        // A series known only through watched flags has no mark to carry a name at all — a tracker pull writes
        // flags and nothing else — so its display lives on the shape and has to be asked for here too.
        for episodeKey in watchedKeys where marks[episodeKey] == nil {
            let parts = episodeKey.split(separator: ":").map(String.init)
            guard parts.count == 4, let type = MediaType(rawValue: parts[0]), let rawID = Int(parts[1]) else { continue }
            let id = MediaIdentifier(rawID, type)
            guard shapes[EpisodeMirror.titleKey(id)]?.title?.isEmpty ?? true else { continue }
            if namesBySeries[id] == nil { namesBySeries[id] = [] }
        }
        return namesBySeries
    }

    /// Name `namesBySeries`: each unnamed series with its nameless marks' keys (none for one known only through
    /// flags). At launch these come from the off-main projection (`WatchedProjection.seriesNeedingDisplay`), so
    /// the main thread does not walk every mark and flag to find them.
    ///
    /// Runs after any repair already under way. A series that one is naming is skipped here (`hydratingDisplay`), so
    /// without the wait a caller returned before its name was in place: a log merge starts a repair of its own
    /// (`nameWhatArrivedNameless`), and a caller awaiting this right after found the series claimed and came back to
    /// a Continue Watching that still lacked it.
    func hydrateMissingContinueDisplay(_ namesBySeries: [MediaIdentifier: Set<String>]) async {
        let previous = displayHydration
        let run = Task { [weak self] in
            await previous?.value
            await self?.nameUnnamedSeries(namesBySeries)
        }
        displayHydration = run
        await run.value
    }

    private func nameUnnamedSeries(_ namesBySeries: [MediaIdentifier: Set<String>]) async {
        guard let resolveDisplay else { return }
        let pending = namesBySeries.keys.filter { !hydratingDisplay.contains($0) }
        guard !pending.isEmpty else { return }
        pending.forEach { hydratingDisplay.insert($0) }
        let limit = 6
        var resolved: [(MediaIdentifier, MediaItem?)] = []
        resolved.reserveCapacity(pending.count)
        await withTaskGroup(of: (MediaIdentifier, MediaItem?).self) { group in
            var next = 0
            while next < min(limit, pending.count) {
                let id = pending[next]
                next += 1
                group.addTask { (id, await resolveDisplay(id)) }
            }
            for await result in group {
                resolved.append(result)
                if next < pending.count, !Task.isCancelled {
                    let id = pending[next]
                    next += 1
                    group.addTask { (id, await resolveDisplay(id)) }
                }
            }
        }
        var succeeded = Set<MediaIdentifier>()
        for (id, item) in resolved {
            guard let item else { continue }
            // Decoration only: the rows' progress, seconds and stamps are untouched.
            noteDisplay(item, for: id)
            succeeded.insert(id)
        }
        // Release misses and any unstarted cancelled IDs so a later pass can retry them.
        for id in pending where !succeeded.contains(id) {
            hydratingDisplay.remove(id)
        }
        if !succeeded.isEmpty { onChange?() }
        // Said out loud: this ran silently, which is why "did it run and miss, or never run at all?" could only
        // be answered by reading the code rather than the log.
        DenLog.shared.info(.library, "continue watching: named \(succeeded.count) of \(pending.count) unnamed series")
    }

    /// Note the season layout of series known only through watched flags.
    ///
    /// A shape is recorded when a series page loads, and nothing has opened these — their watch state arrived
    /// from a tracker or another device. Without a layout the row cannot say which episode comes next, so it
    /// drops the series: on one device that was fourteen series reported as "no episode after S1E2 in 0
    /// seasons". Deliberately a separate pass from the display repair, because a series can be named and
    /// still shapeless, which is exactly the state a device is left in once that repair has run.
    func refreshSeriesShapes() async {
        await ready()
        guard resolveShape != nil else { return }
        let now = now()
        var candidates: [MediaIdentifier] = []
        for (seriesKey, state) in continueStates() {
            let parts = seriesKey.split(separator: ":").map(String.init)
            guard parts.count == 2, let type = MediaType(rawValue: parts[0]), let rawID = Int(parts[1]),
                  type == .tv else { continue }
            let id = MediaIdentifier(rawID, type)
            if Self.needsLayout(shape: shapes[titleKey(id)], state: state, now: now) { candidates.append(id) }
        }
        await refreshSeriesShapes(candidates)
    }

    /// Fetch the layouts of `candidates`, the series `needsLayout` picked — at launch from the off-main projection
    /// (`WatchedProjection.seriesNeedingLayout`), so the main thread does not walk every series to find them.
    func refreshSeriesShapes(_ candidates: [MediaIdentifier]) async {
        guard let resolveShape else { return }
        let pending = candidates.filter { !hydratingShape.contains($0) }
        guard !pending.isEmpty else { return }
        pending.forEach { hydratingShape.insert($0) }
        let limit = 6
        var resolved: [(MediaIdentifier, MediaDetail?)] = []
        resolved.reserveCapacity(pending.count)
        await withTaskGroup(of: (MediaIdentifier, MediaDetail?).self) { group in
            var next = 0
            while next < min(limit, pending.count) {
                let id = pending[next]
                next += 1
                group.addTask { (id, await resolveShape(id)) }
            }
            for await result in group {
                resolved.append(result)
                if next < pending.count, !Task.isCancelled {
                    let id = pending[next]
                    next += 1
                    group.addTask { (id, await resolveShape(id)) }
                }
            }
        }
        var succeeded = Set<MediaIdentifier>()
        for (id, detail) in resolved {
            // A miss is usually transient, so let a later pass try again rather than making it permanent.
            guard let detail, !detail.seasons.isEmpty else { continue }
            noteShape(detail)
            succeeded.insert(id)
        }
        for id in pending where !succeeded.contains(id) {
            hydratingShape.remove(id)
        }
        if !succeeded.isEmpty { onChange?() }
        DenLog.shared.info(.library, "continue watching: refreshed \(succeeded.count) of \(pending.count) season layouts")
    }
}
