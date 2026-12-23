import DenKit

/// The Search grid's cards for one explicit destination, at most `cap` of them, and how many matching results
/// there are in all. Kept from one render to the next: a page appended to the same list (`SearchModel.resultsGeneration`)
/// takes only the new results, and the same list again takes nothing. Anything else is sliced again from scratch.
@MainActor
final class SearchResultsSlice {
    private(set) var shown: [SearchItem] = []
    private(set) var resultCount = 0
    private var generation: Int?
    private var consumed = 0

    func update(_ results: [SearchItem], generation: Int, cap: Int,
                destination: SearchModel.Destination = .titles) {
        if generation == self.generation, results.count >= consumed {
            guard results.count > consumed else { return }
            take(results[consumed...], cap: cap, destination: destination)
        } else {
            shown = []
            resultCount = 0
            take(results[...], cap: cap, destination: destination)
        }
        self.generation = generation
        consumed = results.count
    }

    private func take(_ results: ArraySlice<SearchItem>, cap: Int, destination: SearchModel.Destination) {
        let matching = results.filter { item in
            switch (destination, item) {
            case (.titles, .media), (.people, .person): true
            default: false
            }
        }
        resultCount += matching.count
        if shown.count < cap { shown.append(contentsOf: matching.prefix(cap - shown.count)) }
    }
}
