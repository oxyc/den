import Foundation

extension SyncCore {
    /// den-core's reply — `{"version": 1, "ok": …}` or `{"version": 1, "error": …}` — decoded straight into `T`.
    ///
    /// Not through a `JSONValue` tree and a re-encode: that cost ten times what the Rust side does, because
    /// `JSONValue`'s `init(from:)` finds each value's kind by failed decode attempts, four thrown errors for every
    /// object. The envelope, and an answer that is itself a `JSONValue`, are read with `JSONValue.parse`, which
    /// throws nothing; a thrown error is also what a test runner captures a backtrace for, under one global lock.
    static func decodeReply<T: Decodable>(_ result: String) throws -> T {
        let data = Data(result.utf8)
        guard case .object(let envelope) = try JSONValue.parse(data) else {
            throw DecodingError.typeMismatch([String: JSONValue].self, .init(codingPath: [],
                debugDescription: "den-core's reply is not an object"))
        }
        let error = envelope["error"].flatMap { $0 == .null ? nil : $0 }
        guard envelope["version"] == .number(1) else { throw Failure.protocolMismatch }
        if case .string(let code)? = error { throw Failure.rejected(code) }
        guard error == nil else { throw Failure.protocolMismatch }
        if T.self == JSONValue.self {
            guard let ok = envelope["ok"] as? T else { throw Failure.protocolMismatch }
            return ok
        }
        do {
            return try JSONDecoder().decode(Answer<T>.self, from: data).ok
        } catch DecodingError.keyNotFound(let key, let context) where key.stringValue == "ok" && context.codingPath.isEmpty {
            throw Failure.protocolMismatch
        }
    }

    private struct Answer<T: Decodable>: Decodable {
        let ok: T
    }
}
