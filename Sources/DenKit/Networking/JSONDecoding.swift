import Foundation

/// Decode JSON, mapping any decode failure to a client-specific error via `onError` — the
/// `do/catch → .decoding(String(describing:))` wrapper every API client hand-rolled identically.
/// `onError` receives the underlying error's description and returns the client's own error case.
func decodeJSON<T: Decodable>(_ type: T.Type, from data: Data,
                              decoder: JSONDecoder = JSONDecoder(),
                              onError: (String) -> any Error) throws -> T {
    do {
        return try decoder.decode(T.self, from: data)
    } catch {
        throw onError(String(describing: error))
    }
}
