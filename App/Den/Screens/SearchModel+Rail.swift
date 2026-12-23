import DenKit

/// The rail's categories. Built again only when the scope or the hidden genres change: the rail asks on every render.
extension SearchModel {
    struct ChipsKey: Equatable {
        let scope: SearchScope
        let excluded: Set<Int>
    }

    /// Genre chips for the current scope (defaults to movie genres under "All"). Hidden genres
    /// (Settings → Content) are dropped — a category you've hidden shouldn't appear in the rail.
    var chips: [Genre] {
        chipsMemo(ChipsKey(scope: scope, excluded: preferences.excludedGenreIDs)) { key in
            GenreCatalog.exploreChips(key.scope.mediaType ?? .movie).filter { !key.excluded.contains($0.id) }
        }
    }

    /// Recipe chips (DT-A) expressible for the current Movie/Series facet ("All" = every recipe in its type;
    /// categories with no TV form are hidden under Series rather than showing movies).
    var recipeChips: [Recipe] {
        recipeChipsMemo(scope) { scope in
            let all = RecipeCatalog.exploreChips()
            guard let mt = scope.mediaType else { return all }
            return all.filter { $0.query.retargeted(to: mt) != nil }
        }
    }
}
