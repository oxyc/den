import DenKit
import Foundation
import Testing
@testable import Den

private final class StudioFeedServer: HTTPClient, @unchecked Sendable {
    enum Reply {
        case page([Int])
        case status(Int)
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private var urls: [String] = []

    init(_ replies: [Reply]) { self.replies = replies }

    var asked: [String] { lock.withLock { urls } }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await boundedData(for: request, maxBytes: .max)
    }

    func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        let reply = lock.withLock { () -> Reply in
            urls.append(request.url!.absoluteString)
            return replies.isEmpty ? .page([]) : replies.removeFirst()
        }
        let status: Int
        let body: String
        switch reply {
        case .status(let value):
            status = value
            body = "{}"
        case .page(let identifiers):
            status = 200
            let cards = identifiers.map {
                #"{"type":"movie","id":\#($0),"title":"Studio \#($0)","posterPath":"/\#($0).jpg"}"#
            }
            body = #"{"titles":[\#(cards.joined(separator: ","))],"total":99,"order":"stable","ignored":[]}"#
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(body.utf8), response)
    }
}

@MainActor
@Suite("Studio paging recovery")
struct StudioModelTests {
    private let studio = AtlasStudio(id: "Q182950", name: "Studio Ghibli")
    private let base = URL(string: "https://atlas.example")!

    @Test("first-page failure is distinct from authoritative empty and retries the same page")
    func firstPageFailureAndEmpty() async throws {
        let recovering = StudioFeedServer([.status(503), .page([1, 2])])
        let model = StudioModel(
            studio: studio, atlas: AtlasIndex(httpClient: recovering, baseURL: base), admit: { $0 }
        )

        await model.loadMore()
        let failure = try #require(model.pageFailure)
        #expect(failure.page == 1)
        #expect(failure.message == "The add-on returned an error (503).")
        guard case .failed = model.state else {
            Issue.record("a failed first page must not render as an empty studio")
            return
        }

        await model.retryFailedPage()
        #expect(model.state.loadedValue?.map(\.identifier) == [
            MediaIdentifier(1, .movie), MediaIdentifier(2, .movie),
        ])
        #expect(model.pageFailure == nil)
        #expect(recovering.asked.allSatisfy { !$0.contains("skip=") })

        let empty = StudioModel(
            studio: studio,
            atlas: AtlasIndex(httpClient: StudioFeedServer([.page([])]), baseURL: base),
            admit: { $0 }
        )
        await empty.loadMore()
        guard case .empty = empty.state else {
            Issue.record("an authoritative empty Atlas page must retain the empty state")
            return
        }
        #expect(empty.pageFailure == nil)
    }

    @Test("later-page Retry retains rows and resumes the exact page without duplicates")
    func laterPageFailure() async throws {
        let server = StudioFeedServer([.page([1, 2]), .status(503), .page([2, 3])])
        let model = StudioModel(
            studio: studio, atlas: AtlasIndex(httpClient: server, baseURL: base), admit: { $0 }
        )

        await model.loadMore()
        await model.loadMore()
        #expect(model.pageFailure?.page == 2)
        #expect(model.state.loadedValue?.map(\.identifier) == [
            MediaIdentifier(1, .movie), MediaIdentifier(2, .movie),
        ])

        await model.retryFailedPage()
        #expect(model.pageFailure == nil)
        #expect(model.state.loadedValue?.map(\.identifier) == [
            MediaIdentifier(1, .movie), MediaIdentifier(2, .movie), MediaIdentifier(3, .movie),
        ])
        #expect(server.asked.map { $0.contains("skip=24") ? 24 : 0 } == [0, 24, 24])
    }
}
