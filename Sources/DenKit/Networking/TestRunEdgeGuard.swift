import Foundation

/// Keeps a test run off the household's production den-edge.
///
/// The unit tests run hosted in the app, so every test run launches the whole app; the UI tests launch it too.
/// Left alone, that app bootstraps routes, mints a library key and syncs it against the live den-edge, where a
/// test can be refused (`new_libraries_closed`) or, on a store that admits new libraries, write a real one.
public enum TestRunEdgeGuard {
    /// Where den-edge requests go in a test run. `.invalid` never resolves (RFC 6761), so a request that
    /// slips through fails at once instead of reaching a server.
    public static let unreachableEdge = URL(string: "http://den-edge.invalid")!

    /// A process XCTest hosts (the unit tests' host app), or an app a UI test launched with `--uitesting`.
    public static func isTestRun(arguments: [String], environment: [String: String]) -> Bool {
        arguments.contains("--uitesting") || environment["XCTestConfigurationFilePath"] != nil
    }

    /// The defaults a presentation retention (billboard, taxonomy, discovery policy) uses when its caller injects
    /// none. Hosted unit tests and `--uitesting` launches share the app's `UserDefaults.standard` on a simulator,
    /// so a test run keeps them in a suite private to its process: one test's retained rows can never paint at
    /// another launch's start.
    public nonisolated(unsafe) static let retentionDefaults: UserDefaults = {
        guard isTestRun(arguments: ProcessInfo.processInfo.arguments,
                        environment: ProcessInfo.processInfo.environment),
              let suite = UserDefaults(suiteName: "den-test-run-\(ProcessInfo.processInfo.globallyUniqueString)")
        else { return .standard }
        return suite
    }()

    /// `url`, unless this is a test run and `url` names one of `productionHosts`: then `unreachableEdge`.
    /// A local fake edge a test points the app at is left alone.
    public static func edge(_ url: URL, productionHosts: Set<String>, testRun: Bool) -> URL {
        guard testRun, let host = url.host(), productionHosts.contains(host.lowercased()) else { return url }
        return unreachableEdge
    }
}

/// The default transport for a hosted app test. Explicitly injected fakes remain the authority for their own
/// URLs; an app graph which forgot to inject one may reach only a fixture server on this device.
public struct TestRunHTTPClient: HTTPClient {
    public enum Rejection: Error, Equatable, Sendable, CustomStringConvertible {
        case unapprovedURL(String)

        public var description: String {
            switch self {
            case .unapprovedURL(let url): "test transport refused non-loopback URL: \(url)"
            }
        }
    }

    private let wrapped: any HTTPClient
    private let rejected: @Sendable (URL) -> Void

    public init(wrapping wrapped: any HTTPClient = URLSession.uncached,
                rejected: @escaping @Sendable (URL) -> Void = { _ in }) {
        self.wrapped = wrapped
        self.rejected = rejected
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try approve(request)
        return try await wrapped.data(for: request)
    }

    public func boundedData(for request: URLRequest, maxBytes: Int) async throws -> (Data, HTTPURLResponse) {
        try approve(request)
        return try await wrapped.boundedData(for: request, maxBytes: maxBytes)
    }

    public func download(_ request: URLRequest, to fileURL: URL, maxBytes: Int) async throws -> Int {
        try approve(request)
        return try await wrapped.download(request, to: fileURL, maxBytes: maxBytes)
    }

    private func approve(_ request: URLRequest) throws {
        guard let url = request.url, let host = url.host()?.lowercased(),
              host == "localhost" || host == "127.0.0.1" || host == "::1" else {
            let url = request.url ?? URL(string: "about:blank")!
            rejected(url)
            throw Rejection.unapprovedURL(url.absoluteString)
        }
    }
}
