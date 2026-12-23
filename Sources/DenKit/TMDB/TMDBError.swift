import Foundation

/// Typed errors from `TMDBClient` (TESTING §3: every failure mode is a distinct,
/// asserted case). The error taxonomy maps to distinct user copy.
public enum TMDBError: Error, Equatable, Sendable {
    case missingAPIKey
    case notFound                       // 404
    case unauthorized                   // 401 (bad/expired key)
    case rateLimited(retryAfter: Int?)  // 429
    case temporarilyUnavailable         // the resilient breaker is open (repeated 429/5xx/timeouts) — transient
    case server(status: Int)            // 5xx
    case unexpectedStatus(Int)          // any other non-2xx
    case decoding(String)               // payload didn't match the model (drift)
    case transport(String)              // URLError etc.

    /// Maps an HTTP status to the typed error (2xx → nil = success).
    static func from(status: Int, retryAfter: Int? = nil) -> TMDBError? {
        switch status {
        case 200...299: return nil
        case 401: return .unauthorized
        case 404: return .notFound
        case 429: return .rateLimited(retryAfter: retryAfter)
        case 500...599: return .server(status: status)
        default: return .unexpectedStatus(status)
        }
    }

    /// Transient failures worth retrying — a network blip, a 5xx, or a rate-limit. Auth / not-found /
    /// decoding / unexpected-status won't get better on retry, so they surface immediately.
    public var isRetryable: Bool {
        switch self {
        case .transport, .server, .rateLimited, .temporarilyUnavailable: return true
        case .missingAPIKey, .notFound, .unauthorized, .unexpectedStatus, .decoding: return false
        }
    }
}
