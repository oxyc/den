import Foundation

/// The closed-set vocabulary `AddonClient.send` logs with: no host, no path, no error or header text.
extension AddonClient {
    /// An `X-Den-Degraded` value from the reasons the den addons are known to send; anything else (it is a
    /// header a remote server writes) logs as `other`.
    static func degradedClass(_ reason: String) -> String {
        let known: Set<String> = ["timed-out", "stale_list", "stale_catalog", "late", "service", "source", "session"]
        return known.contains(reason) ? reason : "other"
    }

    /// The addon's `Server-Timing` as `name=NNms` pairs: names from a short lowercase alphabet, durations as
    /// whole numbers, at most eight entries. Descriptions and every other parameter (the header's free text) are
    /// dropped; an entry that doesn't parse is skipped.
    static func timingSummary(_ header: String?) -> String? {
        guard let header else { return nil }
        var parts: [String] = []
        for entry in header.split(separator: ",").prefix(8) {
            let fields = entry.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let name = fields.first, (1...24).contains(name.count),
                  name.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || $0 == "-" || $0 == "_") }),
                  let dur = fields.dropFirst().first(where: { $0.hasPrefix("dur=") }),
                  let ms = Double(dur.dropFirst(4)), ms.isFinite, ms >= 0, ms < 3_600_000
            else { continue }
            parts.append("\(name)=\(Int(ms))ms")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Eight hex characters: unique enough to pick one request out of an evening's log, short enough to
    /// read aloud.
    static func newRequestID() -> String { String(format: "%08x", UInt32.random(in: .min ... .max)) }
}
