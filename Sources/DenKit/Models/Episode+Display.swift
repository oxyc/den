import Foundation

public extension Episode {
    /// The overview with a redundant leading label stripped — TMDB descriptions sometimes begin
    /// with e.g. "Season 1 Minisode 3: …", which just repeats the episode metadata. Strips a
    /// short leading "<label>:" prefix when the label looks like a season/episode marker or
    /// echoes the episode name, so the row shows the actual description.
    var cleanedOverview: String {
        Episode.strippingLabelPrefix(overview, name: name)
    }

    static func strippingLabelPrefix(_ overview: String, name: String) -> String {
        guard let colon = overview.firstIndex(of: ":") else { return overview }
        let prefix = overview[overview.startIndex..<colon].trimmingCharacters(in: .whitespaces)
        guard !prefix.isEmpty, prefix.count <= 50 else { return overview }

        let lowered = prefix.lowercased()
        let markers = ["season", "episode", "minisode", "webisode", "part", "chapter", "special"]
        let looksLikeLabel = markers.contains { lowered.contains($0) }
            || prefix.localizedCaseInsensitiveContains(name)
            || (!name.isEmpty && name.localizedCaseInsensitiveContains(prefix))
        guard looksLikeLabel else { return overview }

        let rest = overview[overview.index(after: colon)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return rest.isEmpty ? overview : rest
    }
}
