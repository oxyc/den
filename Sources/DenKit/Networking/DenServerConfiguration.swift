import Foundation

/// The Den server (den-edge) as this build was configured with it: the `DEN_EDGE_*` settings (the project's server
/// in `App/Config/Den.xcconfig`, overridable in the gitignored `Secrets.xcconfig`), surfaced through Info.plist. A
/// build whose settings are empty has no server: no den-edge request leaves the device, and the features that need
/// one explain how to add one instead.
public struct DenServerConfiguration: Sendable, Equatable {
    /// den-edge's device API: the origin every den-edge request is addressed at.
    public let api: URL?
    /// Den on the web: where a phone is sent to link and where the settings handoff links open.
    public let web: URL?
    /// Where the routes table is first fetched at home: den-edge on the LAN, over plain http.
    public let lanBootstrap: URL?

    public static let apiKey = "DenEdgeAPIHost"
    public static let webKey = "DenEdgeWebHost"
    public static let lanBootstrapKey = "DenEdgeLANHost"

    /// This build's server. A test run gets `testRun` whatever the developer's Secrets.xcconfig says, so tests see
    /// the same configured app on every machine; `noServerArgument` launches it as a build with no server.
    public static let current: DenServerConfiguration = {
        let process = ProcessInfo.processInfo
        guard TestRunEdgeGuard.isTestRun(arguments: process.arguments, environment: process.environment) else {
            return DenServerConfiguration(info: Bundle.main.infoDictionary ?? [:])
        }
        return process.arguments.contains(noServerArgument) ? .none : .testRun
    }()
    /// No server at all.
    public static let none = DenServerConfiguration(api: nil, web: nil, lanBootstrap: nil)
    /// A test run's server. `.example` names never resolve (RFC 2606), and `TestRunEdgeGuard` swaps them for its
    /// unreachable edge besides.
    public static let testRun = DenServerConfiguration(
        api: URL(string: "https://d-api.den.example"), web: URL(string: "https://d.den.example"), lanBootstrap: nil
    )
    /// Launch argument: run a test as a build with no server.
    public static let noServerArgument = "--no-server"

    /// Where den-edge requests are addressed when there is no server. URLSession has no handler for the scheme, so
    /// a request that is still built against it fails on the device before any connection or DNS lookup.
    public static let unconfiguredEdge = URL(string: "den-unconfigured://edge")!

    public init(api: URL?, web: URL?, lanBootstrap: URL?) {
        self.api = api
        self.web = web
        self.lanBootstrap = lanBootstrap
    }

    /// Reads the three Info.plist keys. The API and web names are reached over https and the LAN bootstrap over
    /// http unless the value names its own scheme.
    public init(info: [String: Any]) {
        self.init(api: Self.url(info[Self.apiKey], defaultScheme: "https"),
                  web: Self.url(info[Self.webKey], defaultScheme: "https"),
                  lanBootstrap: Self.url(info[Self.lanBootstrapKey], defaultScheme: "http"))
    }

    /// Whether the build names a den-edge to talk to.
    public var isConfigured: Bool { api != nil }

    /// Every host this configuration names. A test run never reaches any of them (`TestRunEdgeGuard`).
    public var hosts: Set<String> {
        Set([api, web, lanBootstrap].compactMap { $0?.host()?.lowercased() })
    }

    /// `HOST[:PORT][/PATH]`, or a full http(s) URL. `//` opens a comment in an xcconfig, so a full URL written
    /// there needs the `https:/$()/host` spelling; the bare form avoids that. Empty or unparsable means unset.
    static func url(_ value: Any?, defaultScheme: String) -> URL? {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty
        else { return nil }
        let absolute = raw.contains("://") ? raw : "\(defaultScheme)://\(raw)"
        guard let url = URL(string: absolute), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host()?.isEmpty == false else { return nil }
        return url
    }
}
