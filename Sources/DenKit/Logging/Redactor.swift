import Foundation

/// Swift Regex is immutable in use but has not adopted Sendable. This box shares the one compiled program and
/// exposes no mutation, avoiding a fresh compile for every log line without weakening DenLog's concurrency.
private final class SharedRegex<Output>: @unchecked Sendable {
    let value: Regex<Output>
    init(_ value: Regex<Output>) { self.value = value }
}

/// Scrubs secrets from log messages **before** they reach any sink (CC-01 / SPEC
/// "Observability"): never log addon/stream URLs, LLM/tracker keys, bearer tokens,
/// or `key=value` secrets in the clear. Redaction is the high-ROI tested core.
public struct Redactor: Sendable {
    private static let urlPattern = SharedRegex(/https?:\/\/[^\s"'<>]+/)
    private static let bearerPattern = SharedRegex(/[Bb]earer\s+[A-Za-z0-9._\-]+/)
    private static let keyValuePattern = SharedRegex(
        /(?i)\b(api_key|apikey|access_token|refresh_token|token|password|secret|key)\s*[=:]\s*[^&\s"']+/
    )

    public init() {}

    /// Returns `message` with secrets replaced by `<redacted>`. URLs are reduced to
    /// `scheme://host/…` so a debrid/stream URL never leaks its path or query.
    public func redact(_ message: String) -> String {
        // Each pattern runs only when its literal trigger is in the line; most lines carry none and skip the regex
        // engine entirely. A non-ASCII line runs every pattern, since `(?i)` folds Unicode (a Kelvin sign matches
        // "k") and a byte scan cannot rule that out.
        let triggers = Triggers(message)
        var out = message

        // URLs → scheme://host/… (covers query api_keys + RD keys embedded in paths).
        if triggers.url {
            out = out.replacing(Self.urlPattern.value) { match in
                let url = URL(string: String(match.output))
                return "\(url?.scheme ?? "https")://\(url?.host ?? "host")/…"
            }
        }

        // Bearer tokens.
        if triggers.bearer {
            out = out.replacing(Self.bearerPattern.value, with: "Bearer <redacted>")
        }

        // Standalone key=value / key: value secrets.
        if triggers.keyValue {
            out = out.replacing(Self.keyValuePattern.value) { match in "\(match.output.1)=<redacted>" }
        }

        return out
    }

    /// Which patterns could match `message`: a superset of where they do, from one pass over its bytes.
    struct Triggers {
        var url = false, bearer = false, keyValue = false

        init(_ message: String) {
            let bytes = Array(message.utf8)
            guard bytes.allSatisfy({ $0 < 0x80 }) else {
                url = true; bearer = true; keyValue = true
                return
            }
            // The URL and bearer patterns are case-sensitive on these letters; the key=value one is not, and every
            // key it names contains "key", "token", "password" or "secret", followed by `=` or `:`.
            url = Self.contains(bytes, Array("http".utf8), foldCase: false)
            bearer = Self.contains(bytes, Array("earer".utf8), foldCase: false)
            keyValue = bytes.contains { $0 == UInt8(ascii: "=") || $0 == UInt8(ascii: ":") }
                && ["key", "token", "password", "secret"].contains { Self.contains(bytes, Array($0.utf8), foldCase: true) }
        }

        private static func contains(_ bytes: [UInt8], _ needle: [UInt8], foldCase: Bool) -> Bool {
            guard bytes.count >= needle.count else { return false }
            for start in 0...(bytes.count - needle.count) {
                var matched = true
                for offset in 0..<needle.count {
                    var byte = bytes[start + offset]
                    if foldCase, byte >= UInt8(ascii: "A"), byte <= UInt8(ascii: "Z") { byte += 32 }
                    if byte != needle[offset] { matched = false; break }
                }
                if matched { return true }
            }
            return false
        }
    }
}
