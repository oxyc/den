import DenKit
import Foundation

/// The controlled Atlas boundary for the real Detail → Studio XCUITest route. The first failing route consumes one
/// request while Detail builds its small studio shelf and one on Studio's first page; Studio's Retry then recovers.
final class MockStudioAtlasHTTP: HTTPClient, @unchecked Sendable {
    private let lock = NSLock()
    private let mode: AppEnvironment.StudioMockMode
    private var firstPageFailures: Int
    private var lookupFailures: Int
    private var lookupRequests = 0

    init(mode: AppEnvironment.StudioMockMode) {
        self.mode = mode
        firstPageFailures = mode == .failOnce ? 2 : 0
        lookupFailures = mode == .lookupFailOnce || mode == .lookupSlowRecovery ? 1 : 0
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url?.path ?? ""
        if path == "/index/studios/movie/1.json" {
            let (attempt, fails) = lock.withLock { () -> (Int, Bool) in
                lookupRequests += 1
                let fails = lookupFailures > 0
                if fails { lookupFailures -= 1 }
                return (lookupRequests, fails)
            }
            if fails { return response(request, status: 503, body: "{}") }
            if mode == .lookupSlowRecovery, attempt == 2 {
                // Leave enough headroom for slower CI simulators to move focus off Retry before recovery lands.
                try await Task.sleep(nanoseconds: 3_000_000_000)
            }
            if mode == .lookupEmpty {
                return response(request, status: 200, body: #"{"studios":[]}"#)
            }
            return response(
                request, status: 200,
                body: #"{"studios":[{"id":"Q182950","name":"Studio Ghibli"}]}"#
            )
        }
        if path == "/index/filter/all/titles.json" {
            let fails = lock.withLock { () -> Bool in
                guard firstPageFailures > 0, request.url?.query?.contains("skip=") != true else { return false }
                firstPageFailures -= 1
                return true
            }
            if fails { return response(request, status: 503, body: "{}") }
            if mode == .empty { return response(request, status: 200, body: Self.page([])) }
            return response(request, status: 200, body: Self.page(Array(9_001...9_008)))
        }
        return response(request, status: 404, body: "{}")
    }

    private func response(
        _ request: URLRequest, status: Int, body: String
    ) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
        )!
        return (Data(body.utf8), response)
    }

    private static func page(_ identifiers: [Int]) -> String {
        let cards = identifiers.map {
            #"{"type":"movie","id":\#($0),"title":"Studio \#($0)","posterPath":"/\#($0).jpg"}"#
        }
        return #"{"titles":[\#(cards.joined(separator: ","))],"total":\#(cards.count),"order":"mock","ignored":[]}"#
    }
}
