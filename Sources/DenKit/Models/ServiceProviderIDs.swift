import Foundation

public extension Array where Element == ServiceDirectory.Resolved {
    /// Every TMDB provider id these picks fold in: each service's own id, plus its tier/channel variants.
    ///
    /// The variants are the point. A saved pick is only an id, and which tier TMDB calls the primary one
    /// ("Netflix Standard with Ads" versus Netflix) moves with its `display_priority` — which is exactly why
    /// `WatchService.variantIDs` exists for the picker. A row filtered on `service.id` alone would quietly stop
    /// matching for whichever households picked the other tier, and a shelf that is silently narrower than its
    /// heading claims is worse than an unfiltered one.
    ///
    /// De-duplicated while keeping first-seen order, so the same picks always build the same query and two
    /// services sharing a variant id cannot send it twice.
    var providerIDs: [Int] {
        var seen = Set<Int>()
        return flatMap { [$0.service.id] + $0.service.variantIDs.sorted() }
            .filter { seen.insert($0).inserted }
    }
}
