import CryptoKit
import Foundation
import Testing
@testable import DenKit

@Suite("Wake controller enrollment client")
struct WakeControllerClientTests {
    private let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 0x41, count: 32)))
    private let controller = "0123456789abcdef0123456789abcdef"

    private var credential: String {
        "\(controller).\(LibraryWire.base64url(Data(repeating: 0x5a, count: 32)))"
    }

    private func client(_ http: MockHTTPClient) -> WakeControllerClient {
        WakeControllerClient(http: http, baseURL: URL(string: "https://edge.example")!, keys: keys)
    }

    @Test("enrollment posts the name with the library member proof and reads the one-time credential")
    func enrollment() async throws {
        let body = #"{"controller":"\#(controller)","credential":"\#(credential)"}"#
        let http = MockHTTPClient().on("/wake/controllers", .json(body, status: 201))

        let enrolled = try await client(http).enroll(name: "Living-room Hearth")

        #expect(enrolled == WakeControllerEnrollment(controller: controller, credential: credential))
        let request = try #require(http.lastRequest)
        #expect(request.url?.absoluteString == "https://edge.example/wake/controllers")
        #expect(request.httpMethod == "POST")
        #expect(request.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request.value(forHTTPHeaderField: "content-type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "x-den-library-member") == "\(keys.id):\(keys.member)")
        let sent = try #require(request.httpBody)
        #expect(try JSONDecoder().decode([String: String].self, from: sent) == ["name": "Living-room Hearth"])
    }

    @Test("only 201 is enrollment success")
    func statuses() async {
        for status in [200, 204, 400, 403, 409, 429, 500] {
            let http = MockHTTPClient().setFallback(.json("{}", status: status))
            do {
                _ = try await client(http).enroll(name: "Hearth")
                Issue.record("status \(status) was accepted")
            } catch {
                #expect(error as? WakeControllerClientError == .server(status))
            }
        }
    }

    @Test("a 201 response must be the exact canonical controller credential")
    func strictResponse() async {
        let valid = #"{"controller":"\#(controller)","credential":"\#(credential)"}"#
        let cases = [
            "{}",
            "not json",
            #"{"controller":"\#(controller)"}"#,
            #"{"controller":"\#(controller)","credential":"\#(credential)","extra":true}"#,
            valid.replacingOccurrences(of: controller, with: controller.uppercased()),
            valid.replacingOccurrences(of: controller, with: String(controller.dropLast())),
            #"{"controller":"\#(controller)","credential":"ffffffffffffffffffffffffffffffff.\#(credential.split(separator: ".")[1])"}"#,
            #"{"controller":"\#(controller)","credential":"\#(credential)="}"#,
            #"{"controller":"\#(controller)","credential":"\#(controller).not_base64url"}"#,
            #"{"controller":"\#(controller)","credential":"\#(credential).extra"}"#,
            #"{"controller":7,"credential":"\#(credential)"}"#,
        ]
        for body in cases {
            do {
                _ = try await client(MockHTTPClient().setFallback(.json(body, status: 201))).enroll(name: "Hearth")
                Issue.record("accepted malformed answer: \(body)")
            } catch {
                #expect(error as? WakeControllerClientError == .badResponse)
            }
        }
    }

    @Test("transport failures are not disguised as protocol errors")
    func transportFailure() async {
        let disconnected = URLError(.notConnectedToInternet)
        do {
            _ = try await client(MockHTTPClient().setFallback(.failure(disconnected))).enroll(name: "Hearth")
            Issue.record("transport failure was accepted")
        } catch let error as URLError {
            #expect(error.code == disconnected.code)
        } catch {
            Issue.record("wrong error: \(error)")
        }
    }

    @Test("the one-time answer is bounded before it is decoded")
    func boundedAnswer() async {
        let oversized = Data(repeating: UInt8(ascii: "x"), count: 4 * 1024 + 1)
        do {
            _ = try await client(MockHTTPClient().setFallback(.status(201, body: oversized))).enroll(name: "Hearth")
            Issue.record("oversized answer was accepted")
        } catch {
            #expect(error as? HTTPClientError == .responseTooLarge)
        }
    }
}
