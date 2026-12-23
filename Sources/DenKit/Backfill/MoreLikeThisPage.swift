import Foundation

/// One page of a title's "More Like This", by the rule Den Web (`moreLikeThisRow`) and the Apple TV
/// (`DetailModel`) follow: den-atlas's neighbours (`/index/similar`), nearest first, for as many pages as atlas
/// lists; after them TMDB's recommendations from their first page. A title atlas has no neighbours for — one
/// outside its corpus, or no atlas at all — is TMDB's recommendations alone.
///
/// Never TMDB's `/similar`: that is a different list, and falling back to it gave one title a different row here
/// than on every other client.
///
/// Page `n` is atlas's `n`th page while atlas lists that far (its `total`), then TMDB's page `n − atlasPages`, so
/// a caller paging 1, 2, 3… reads one row with nothing reordered.
public enum MoreLikeThisPage {
    public typealias Neighbours = @Sendable (_ skip: Int, _ limit: Int) async throws
        -> (titles: [MediaItem], total: Int)
    public typealias Recommendations = @Sendable (_ page: Int) async throws -> [MediaItem]

    /// The next physical upstream page, rather than a UI's logical append count. Atlas can return a policy-empty
    /// physical page while still reporting later neighbours; carrying this cursor is what prevents the next append
    /// from asking for a page the previous append already consumed.
    public enum Cursor: Hashable, Sendable {
        case atlas(skip: Int)
        case recommendations(page: Int)

        public static let initial = Cursor.atlas(skip: 0)
    }

    /// A stateful page and its continuation. `next == nil` is the only successful end-of-row signal; thrown
    /// transport failures leave the caller's input cursor untouched so Retry asks for exactly the same page.
    public struct Page: Equatable, Sendable {
        public let items: [MediaItem]
        public let next: Cursor?
        /// Actual Atlas/TMDB pages read to produce this result. The mobile pager uses this to enforce one
        /// physical-request budget across pages that Atlas or local admission filtered away.
        public let physicalRequests: Int

        public init(items: [MediaItem], next: Cursor?, physicalRequests: Int = 1) {
            self.items = items
            self.next = next
            self.physicalRequests = max(physicalRequests, 1)
        }
    }

    public enum Outcome: Equatable, Sendable {
        case page(Page)
        /// The request failed after consuming zero or more policy-empty pages. Retry resumes at this cursor.
        case retry(Cursor)
        /// The caller's physical-request allowance ended after consuming every page before this cursor.
        /// This is not upstream exhaustion: a later load-more trigger must resume exactly here.
        case budgetExhausted(Cursor)

        public var page: Page? {
            guard case .page(let page) = self else { return nil }
            return page
        }
    }

    // swiftlint:disable cyclomatic_complexity function_body_length
    /// Read the next publishable physical page within `requestBudget`. Policy-empty Atlas pages are consumed here,
    /// one time each, and the returned continuation begins strictly after every page examined by this call.
    public static func advance(
        from cursor: Cursor = .initial, limit: Int = AtlasFilter.pageSize, requestBudget: Int = 3,
        neighbours: Neighbours?, recommendations: Recommendations
    ) async -> Outcome {
        let limit = max(limit, 1)
        let requestBudget = max(requestBudget, 0)
        guard requestBudget > 0 else { return .budgetExhausted(cursor) }
        switch cursor {
        case .atlas(let requestedSkip):
            guard let neighbours else {
                let page = max(1, requestedSkip / limit + 1)
                do {
                    let items = try await recommendations(page)
                    return .page(Page(
                        items: items, next: items.isEmpty ? nil : .recommendations(page: page + 1),
                        physicalRequests: 1
                    ))
                } catch {
                    return .retry(.recommendations(page: page))
                }
            }
            var skip = max(0, requestedSkip)
            var physicalRequests = 0
            while true {
                guard physicalRequests < requestBudget else { return .budgetExhausted(.atlas(skip: skip)) }
                let answer: (titles: [MediaItem], total: Int)
                do {
                    answer = try await neighbours(skip, limit)
                    physicalRequests += 1
                } catch {
                    return .retry(.atlas(skip: skip))
                }
                let consumedThrough = skip + limit
                let continuation: Cursor = consumedThrough < answer.total
                    ? .atlas(skip: consumedThrough) : .recommendations(page: 1)
                if !answer.titles.isEmpty {
                    return .page(Page(
                        items: answer.titles, next: continuation, physicalRequests: physicalRequests
                    ))
                }
                guard consumedThrough < answer.total else {
                    guard physicalRequests < requestBudget else {
                        return .budgetExhausted(.recommendations(page: 1))
                    }
                    do {
                        let items = try await recommendations(1)
                        return .page(Page(
                            items: items, next: items.isEmpty ? nil : .recommendations(page: 2),
                            physicalRequests: physicalRequests + 1
                        ))
                    } catch {
                        return .retry(.recommendations(page: 1))
                    }
                }
                skip = consumedThrough
            }
        case .recommendations(let requestedPage):
            let page = max(1, requestedPage)
            do {
                let items = try await recommendations(page)
                return .page(Page(
                    items: items, next: items.isEmpty ? nil : .recommendations(page: page + 1),
                    physicalRequests: 1
                ))
            } catch {
                return .retry(.recommendations(page: page))
            }
        }
    }
    // swiftlint:enable cyclomatic_complexity function_body_length

    public static func load(_ page: Int, limit: Int = AtlasFilter.pageSize, neighbours: Neighbours?,
                            recommendations: Recommendations) async -> [MediaItem] {
        let page = max(page, 1)
        var atlasPages = 0
        if let neighbours {
            var skip = (page - 1) * limit
            do {
                while true {
                    let answer = try await neighbours(skip, limit)
                    atlasPages = (answer.total + limit - 1) / limit
                    if !answer.titles.isEmpty { return answer.titles }
                    // A page the policy emptied is not atlas's end: read on while atlas lists more.
                    skip += limit
                    if skip >= answer.total { break }
                }
            } catch {
                DenLog.shared.warning(.addon, "more like this: atlas page \(page) failed (\(DenLog.errorClass(error))) — "
                                      + "TMDB's recommendations take over")
                atlasPages = page - 1
            }
        }
        do {
            return try await recommendations(max(page - atlasPages, 1))
        } catch {
            DenLog.shared.notice(.tmdb, "more like this: recommendations page \(page - atlasPages) failed (\(DenLog.errorClass(error)))")
            return []
        }
    }
}
