import Foundation

/// Persists recent den-atlas release schedules across launches so Continue Watching keeps caught-up weekly series
/// on its very first live projection instead of dropping them until `checkNewEpisodes` finishes its network pass.
public enum AiringScheduleCache {
    private static let key = "den.airingSchedules.v1"
    private static let maxAge: TimeInterval = 7 * 24 * 60 * 60
    private static let refreshInterval: TimeInterval = 24 * 60 * 60
    private static let maxEntries = 256

    private struct Stored: Codable {
        let savedAt: Date
        let airing: SeriesAiring
    }

    public static func load(from defaults: UserDefaults = .standard, now: Date = Date()) -> [TMDBID: SeriesAiring] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: Stored].self, from: data) else { return [:] }
        let cutoff = now.addingTimeInterval(-maxAge)
        var result: [TMDBID: SeriesAiring] = [:]
        for (rawID, entry) in decoded where entry.savedAt >= cutoff {
            if let id = Int(rawID), id > 0 { result[TMDBID(id)] = entry.airing }
        }
        return result
    }

    @discardableResult
    public static func save(_ schedules: [TMDBID: SeriesAiring], to defaults: UserDefaults = .standard,
                            now: Date = Date()) -> [TMDBID: SeriesAiring] {
        let cutoff = now.addingTimeInterval(-maxAge)
        let existing: [String: Stored] = defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([String: Stored].self, from: $0) } ?? [:]
        var merged = existing.filter { $0.value.savedAt >= cutoff }
        guard !schedules.isEmpty else {
            return decodeMerged(merged)
        }
        var changed = merged.count != existing.count
        let freshFloor = now.addingTimeInterval(-refreshInterval)
        for (id, airing) in schedules {
            let entryKey = String(id.rawValue)
            if let current = merged[entryKey], current.airing == airing, current.savedAt >= freshFloor {
                continue
            }
            merged[entryKey] = Stored(savedAt: now, airing: airing)
            changed = true
        }
        if merged.count > maxEntries {
            let kept = merged.sorted { $0.value.savedAt > $1.value.savedAt }.prefix(maxEntries)
            merged = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
            changed = true
        }
        if changed, let encoded = try? JSONEncoder().encode(merged) {
            defaults.set(encoded, forKey: key)
        }
        return decodeMerged(merged)
    }

    private static func decodeMerged(_ stored: [String: Stored]) -> [TMDBID: SeriesAiring] {
        var result: [TMDBID: SeriesAiring] = [:]
        for (rawID, entry) in stored {
            if let id = Int(rawID), id > 0 { result[TMDBID(id)] = entry.airing }
        }
        return result
    }
}
