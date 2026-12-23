import Foundation

/// den-edge's `/sync` store, where the retired settings backup and six-character links' library backups lived.
/// All that's left is erasing them.
public struct SyncClient: Sendable {
    private let http: any HTTPClient
    private let baseURL: URL

    public init(http: any HTTPClient, baseURL: URL) {
        self.http = http
        self.baseURL = baseURL
    }

    /// DELETE /sync/{syncId} — remove a blob, as on unlinking the device it was filed under. Idempotent; a
    /// failure is logged.
    @discardableResult
    public func delete(syncId: String) async -> Bool {
        var request = URLRequest(url: baseURL.appendingPathComponent("sync/\(syncId)"))
        request.httpMethod = "DELETE"
        do {
            let (_, response) = try await http.data(for: request)
            if response.statusCode != 200 { DenLog.shared.error(.denedge, "sync DELETE: HTTP \(response.statusCode)") }
            return response.statusCode == 200
        } catch {
            DenLog.shared.error(.denedge, "sync DELETE failed: \(DenLog.errorClass(error))")
            return false
        }
    }
}
