import DenKit

extension DetailModel {
    /// The cursor counts `mixed` ids, including corpus titles without drawable cards.
    struct SuggestionTail {
        var skip = 0
        var total: Int?
        var served: Set<MediaIdentifier> = []
        var pending: [MediaItem] = []
    }

    private static let suggestionPageSize = TitleRelatedRows.pageSize
    private static let suggestionMaxFetch = 80

    /// Load the first non-empty fan-picks page. A real empty answer and an answer emptied by the rows above
    /// both mean no row; a transport/decoding failure is logged and also leaves no misleading fallback row.
    func loadSuggestions(admit: ([MediaItem]) -> [MediaItem]) async {
        do {
            let items = try await nextSuggestions(admit: admit)
            guard !items.isEmpty else { return }
            insertLeading(MediaRow(id: Self.suggestionsRowID,
                                   heading: .fixed("shelf.you_might_also_like", "You Might Also Like"),
                                   items: items))
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            DenLog.shared.warning(.addon, "you might also like for \(id) failed: \(error)")
        }
    }

    /// The next visible page of fan picks, excluding every title already shown above this row. Filtered
    /// chunks grow adaptively so a pathological row takes at most four requests to exhaust Atlas's 200-title
    /// bound, while ordinary pages still request only the 20 cards the row displays at once.
    func nextSuggestions(admit: ([MediaItem]) -> [MediaItem]) async throws -> [MediaItem] {
        guard let atlas = index().atlas else { return [] }
        if let buffered = takeSuggestionPage(admit: admit), !buffered.isEmpty { return buffered }
        var fetchSize = Self.suggestionPageSize
        while suggestionTail.skip < (suggestionTail.total ?? .max) {
            let previousSkip = suggestionTail.skip
            let remaining = suggestionTail.total.map { max(1, $0 - previousSkip) } ?? fetchSize
            let limit = min(fetchSize, remaining)
            let page = try await atlas.suggestions(for: id, skip: previousSkip, limit: limit)
            suggestionTail.skip = page.nextSkip
            suggestionTail.total = page.total
            suggestionTail.pending.append(contentsOf: page.titles)
            if let fresh = takeSuggestionPage(admit: admit), !fresh.isEmpty { return fresh }
            if page.nextSkip >= page.total || page.nextSkip <= previousSkip { return [] }
            fetchSize = min(fetchSize * 2, Self.suggestionMaxFetch)
        }
        return []
    }

    private func takeSuggestionPage(admit: ([MediaItem]) -> [MediaItem]) -> [MediaItem]? {
        guard !suggestionTail.pending.isEmpty else { return nil }
        let blocked = suggestionBlockedIDs()
        var seen = suggestionTail.served
        let visible = admit(suggestionTail.pending.filter {
            $0.identifier != id && !blocked.contains($0.identifier) && seen.insert($0.identifier).inserted
        })
        let page = Array(visible.prefix(Self.suggestionPageSize))
        suggestionTail.pending = Array(visible.dropFirst(Self.suggestionPageSize))
        suggestionTail.served.formUnion(page.map(\.identifier))
        return page
    }

    /// The fan-picks pager's cross-row exclusion set. `moreLikeThisShown` includes appended pages that live
    /// privately in `PosterRow` and therefore are absent from `relatedRows`.
    private func suggestionBlockedIDs() -> Set<MediaIdentifier> {
        let franchise = relatedRows.filter { Self.leadingRank($0.id) == 0 }.flatMap(\.items).map(\.identifier)
        let versions = relatedRows.filter { $0.id == Self.versionsRowID }.flatMap(\.items)
        return TitleRelatedRows.fanPicksBlocked(title: id, franchise: Set(franchise), versions: versions,
                                                moreLikeThisShown: moreLikeThisShown)
    }
}
