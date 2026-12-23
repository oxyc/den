import Foundation
import Testing
@testable import DenKit

/// CC-16 — `boundedData` against a REAL `URLSession`, since the cap lives in the URLSession override (the
/// protocol's default implementation is a different, simpler code path that mocks would exercise instead).
@Suite("boundedData size cap")
struct BoundedDataTests {
    private func session(responding body: Data, contentLength: Int?) -> URLSession {
        MutexURLProtocol.session { request in
            var headers: [String: String] = [:]
            if let contentLength { headers["Content-Length"] = String(contentLength) }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
            return (response, body)
        }
    }

    private var request: URLRequest { URLRequest(url: URL(string: "https://addon.example/catalog.json")!) }

    @Test("a body within the cap is returned intact")
    func test_boundedData_withinCap() async throws {
        let body = Data(repeating: 0x41, count: 64 * 1024)
        let session = session(responding: body, contentLength: body.count)
        let (data, response) = try await session.boundedData(for: request, maxBytes: 128 * 1024)
        #expect(data == body, "the chunked read must reassemble the body byte-for-byte")
        #expect(response.statusCode == 200)
    }

    @Test("a DECLARED over-cap body is rejected")
    func test_boundedData_declaredOverCap() async {
        let body = Data(repeating: 0x41, count: 32 * 1024)
        let session = session(responding: body, contentLength: 10 * 1024 * 1024)   // lies large; refused up front
        await #expect(throws: HTTPClientError.responseTooLarge) {
            _ = try await session.boundedData(for: request, maxBytes: 64 * 1024)
        }
    }

    /// The case the delegate exists for: no `Content-Length`, so the cap can only be enforced as chunks land.
    @Test("an undeclared over-cap body is still rejected")
    func test_boundedData_undeclaredOverCap() async {
        let session = session(responding: Data(repeating: 0x41, count: 256 * 1024), contentLength: nil)
        await #expect(throws: HTTPClientError.responseTooLarge) {
            _ = try await session.boundedData(for: request, maxBytes: 64 * 1024)
        }
    }

    @Test("an empty body is not an error")
    func test_boundedData_empty() async throws {
        let (data, _) = try await session(responding: Data(), contentLength: 0)
            .boundedData(for: request, maxBytes: 1024)
        #expect(data.isEmpty)
    }

    @Test("a body exactly at the cap is accepted, one byte over is not")
    func test_boundedData_boundary() async throws {
        let (data, _) = try await session(responding: Data(repeating: 0x41, count: 1024), contentLength: 1024)
            .boundedData(for: request, maxBytes: 1024)
        #expect(data.count == 1024)

        let over = session(responding: Data(repeating: 0x41, count: 1025), contentLength: 1025)
        await #expect(throws: HTTPClientError.responseTooLarge) {
            _ = try await over.boundedData(for: request, maxBytes: 1024)
        }
    }

    @Test("a transport failure propagates rather than hanging")
    func test_boundedData_transportError() async {
        let session = MutexURLProtocol.session { _ in throw URLError(.notConnectedToInternet) }
        await #expect(throws: (any Error).self) {
            _ = try await session.boundedData(for: request, maxBytes: 1024)
        }
    }
}
