import Foundation

/// The OpenSubtitles hash (OSHash) of a remote file, computed from two 64 KiB range reads plus the
/// file size — the pair OpenSubtitles uses to match a subtitle to an *exact* encode, which is
/// guaranteed in sync. Best-effort: returns nil if the server won't honour range requests (some
/// proxies) or anything else fails, in which case ranking falls back to release/filename fit.
///
/// hash = filesize + Σ(first 64 KiB as little-endian u64 words) + Σ(last 64 KiB …), wrapping u64,
/// rendered as 16 hex digits (MPC-HC's algorithm; 128 KiB read regardless of file size).
public enum OpenSubtitlesHash {
    private static let chunk = 65_536 // 64 KiB, per the spec (divisible by 8 → whole u64 words)

    /// (16-hex-digit hash, file size in bytes), or nil on any failure.
    public static func compute(url: URL, http: any HTTPClient) async -> (hash: String, size: Int)? {
        // First 64 KiB — its Content-Range total gives the file size.
        guard let (head, size) = await rangeRead(url: url, from: 0, count: chunk, http: http),
              let total = size, total >= chunk * 2 else { return nil } // min 128 KiB (spec floor)
        // Last 64 KiB.
        guard let (tail, _) = await rangeRead(url: url, from: total - chunk, count: chunk, http: http) else { return nil }

        var hash = UInt64(total)
        hash = hash &+ sumU64LE(head)
        hash = hash &+ sumU64LE(tail)
        return (String(format: "%016llx", hash), total)   // `ll`: a plain %x prints only the low 32 bits
    }

    /// A range GET. Returns the body and, when the server reports it, the total file size.
    private static func rangeRead(url: URL, from: Int, count: Int, http: any HTTPClient) async -> (Data, Int?)? {
        var req = URLRequest(url: url)
        req.setValue("bytes=\(from)-\(from + count - 1)", forHTTPHeaderField: "Range")
        // Cap the read: a server that ignores Range and streams the whole file is aborted early
        // (→ nil) rather than pulling a multi-GB body on-device.
        guard let (data, resp) = try? await http.boundedData(for: req, maxBytes: count * 2),
              resp.statusCode == 206, data.count >= count else { return nil }
        return (data.prefix(count), contentRangeTotal(resp))
    }

    /// Parse the total from a `Content-Range: bytes 0-65535/12345678` header.
    private static func contentRangeTotal(_ resp: HTTPURLResponse) -> Int? {
        guard let value = resp.value(forHTTPHeaderField: "Content-Range"),
              let slash = value.lastIndex(of: "/") else { return nil }
        return Int(value[value.index(after: slash)...].trimmingCharacters(in: .whitespaces))
    }

    /// Sum a buffer as little-endian UInt64 words (wrapping). `loadUnaligned` handles Data's arbitrary
    /// alignment; `UInt64(littleEndian:)` keeps it correct on any host endianness.
    private static func sumU64LE(_ data: Data) -> UInt64 {
        var sum: UInt64 = 0
        data.withUnsafeBytes { raw in
            let words = raw.count / 8
            for i in 0..<words {
                sum = sum &+ UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self))
            }
        }
        return sum
    }
}
