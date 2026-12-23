import Foundation
import Synchronization
import Testing
@testable import DenKit

@Suite("LibraryBackup: erasing a six-character link's backup")
struct LibraryBackupTests {
    /// den-edge's `/sync`: records what was deleted, and answers `status`.
    private final class Server: HTTPClient, @unchecked Sendable {
        let status: Int
        let deleted = Mutex<[String]>([])
        init(status: Int = 200) { self.status = status }

        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            let url = try #require(request.url)
            if request.httpMethod == "DELETE" { deleted.withLock { $0.append(url.path) } }
            let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            return (Data("{}".utf8), response)
        }
    }

    private let base = URL(string: "https://edge.example")!

    @Test("forgetting deletes the backup filed under the link's key, and says whether den-edge confirmed")
    func test_forget() async {
        let server = Server()
        #expect(await LibraryBackup(client: SyncClient(http: server, baseURL: base), inboxKey: "deadbeefcafe1234").forget())
        let id = ConfigCrypto.libraryId(for: ConfigCrypto.libraryKey(fromInboxKey: "deadbeefcafe1234"))
        #expect(server.deleted.withLock { $0 } == ["/sync/\(id)"])
        let down = Server(status: 500)
        #expect(await LibraryBackup(client: SyncClient(http: down, baseURL: base), inboxKey: "deadbeefcafe1234").forget() == false)
    }
}
