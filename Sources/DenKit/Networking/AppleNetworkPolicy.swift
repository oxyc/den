import Foundation

/// Shared transport/concurrency policy for Den's Apple clients. Den services are commonly reached over low-latency
/// LAN HTTP/1.1, where Foundation's default six connections leave screen fan-outs queued behind one another.
public enum AppleNetworkPolicy {
    public static let denServiceConnectionsPerHost = 16
    public static let denServiceConcurrentRequests = 16

    public static func configure(_ configuration: URLSessionConfiguration) {
        configuration.httpMaximumConnectionsPerHost = denServiceConnectionsPerHost
    }
}
