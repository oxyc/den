import Foundation

extension DenLog {
    /// A failure as one short word from a closed vocabulary, for a log line: never the error's description,
    /// which can carry a request URL, a host, an add-on install segment, a token or a title.
    ///
    /// What it may say: an HTTP status, a URLError / CocoaError / POSIX code, a DecodingError kind with its
    /// coding-key path (keys are schema), and otherwise the error's TYPE name plus, for a Swift enum, the case
    /// name. It never reads an associated value, so `AddonError.transport(<anything>)` logs as
    /// `addon-transport` however the payload was built. Every log line that mentions an error goes through
    /// here; `LogPrivacySourceTests` fails a raw error interpolated into a string anywhere under `Sources`.
    public static func errorClass(_ error: any Error) -> String {
        if error is CancellationError { return "cancelled" }
        return denErrorClass(error) ?? foundationErrorClass(error) ?? swiftErrorClass(error)
    }

    /// The errors DenKit's own clients throw, by status or case.
    private static func denErrorClass(_ error: any Error) -> String? {
        if let error = error as? AtlasFilterFeedError { return atlasClass(error) }
        if let error = error as? AddonError { return addonClass(error) }
        if let error = error as? HTTPClientError { return httpClientClass(error) }
        if let error = error as? TMDBError { return tmdbClass(error) }
        return nil
    }

    private static func atlasClass(_ error: AtlasFilterFeedError) -> String {
        switch error {
        case .atlasUnavailable: return "atlas-unavailable"
        case .selectionUnsupported: return "unsupported"
        case .atlas(let inner): return errorClass(inner)
        }
    }

    private static func httpClientClass(_ error: HTTPClientError) -> String {
        switch error {
        case .httpStatus(let status): return "http-\(status)"
        case .circuitOpen: return "circuit-open"
        case .responseTooLarge: return "too-large"
        case .nonHTTPResponse: return "non-http"
        }
    }

    private static func tmdbClass(_ error: TMDBError) -> String? {
        switch error {
        case .notFound: return "http-404"
        case .unauthorized: return "http-401"
        case .rateLimited: return "http-429"
        case .server(let status), .unexpectedStatus(let status): return "http-\(status)"
        default: return nil
        }
    }

    private static func addonClass(_ error: AddonError) -> String {
        switch error {
        case .http(let status): return "http-\(status)"
        case .timedOut: return "timeout"
        case .insecureScheme: return "insecure-scheme"
        case .invalidManifest: return "invalid-manifest"
        case .responseTooLarge: return "too-large"
        case .decoding: return "addon-decoding"
        case .transport: return "addon-transport"
        case .retiredDenAddon: return "retired-addon"
        }
    }

    private static func foundationErrorClass(_ error: any Error) -> String? {
        switch error {
        case let error as URLError: return urlErrorClass(error)
        case let error as DecodingError: return decodingClass(error)
        case let error as CocoaError: return "cocoa-\(error.code.rawValue)"
        case let error as POSIXError: return "posix-\(error.code.rawValue)"
        default:
            guard type(of: error) is AnyClass else { return nil }
            // An NSError from a framework: its domain and code are fixed by the framework, its userInfo and
            // message are not read.
            let ns = error as NSError
            return "ns-\(sanitized(ns.domain, limit: 40))-\(ns.code)"
        }
    }

    private static func urlErrorClass(_ error: URLError) -> String {
        switch error.code {
        case .cancelled: return "cancelled"
        case .timedOut: return "timeout"
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff:
            return "offline"
        case .cannotFindHost, .dnsLookupFailed: return "dns"
        case .cannotConnectToHost: return "refused"
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected,
             .clientCertificateRequired:
            return "tls"
        case .badServerResponse, .cannotParseResponse, .cannotDecodeContentData, .cannotDecodeRawData:
            return "protocol"
        default: return "url\(error.code.rawValue)"
        }
    }

    /// The kind and the coding-key path, which name the schema, never the value that failed to decode.
    private static func decodingClass(_ error: DecodingError) -> String {
        func path(_ keys: [any CodingKey]) -> String {
            keys.suffix(8).map { key in
                if key.intValue != nil { return "#" }
                return isIdentifier(key.stringValue) ? key.stringValue : "?"
            }.joined(separator: ".")
        }
        switch error {
        case .keyNotFound(let key, let context): return "decoding-missing-key:\(path(context.codingPath + [key]))"
        case .typeMismatch(_, let context): return "decoding-type:\(path(context.codingPath))"
        case .valueNotFound(_, let context): return "decoding-null:\(path(context.codingPath))"
        case .dataCorrupted(let context): return "decoding-corrupt:\(path(context.codingPath))"
        @unknown default: return "decoding"
        }
    }

    /// `TypeName` or `TypeName.case`. The case name comes from reflection for a case with a payload (its label)
    /// and from the value's own text only for a payload-free enum case that has no custom description, where
    /// that text is the case name and nothing else.
    private static func swiftErrorClass(_ error: any Error) -> String {
        let name = sanitized(String(describing: type(of: error)), limit: 48)
        let mirror = Mirror(reflecting: error)
        guard mirror.displayStyle == .enum else { return name }
        if let label = mirror.children.first?.label, isIdentifier(label) { return "\(name).\(label)" }
        if mirror.children.isEmpty, !(error is CustomStringConvertible), !(error is LocalizedError) {
            let label = String(describing: error)
            if isIdentifier(label) { return "\(name).\(label)" }
        }
        return name
    }

    private static func isIdentifier(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first, text.unicodeScalars.count <= 40,
              first.isASCII, first.properties.isAlphabetic || first == "_" else { return false }
        return text.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "_") }
    }

    private static func sanitized(_ text: String, limit: Int) -> String {
        String(text.unicodeScalars.lazy.filter {
            $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "_" || $0 == "." || $0 == "-")
        }.prefix(limit).map(Character.init))
    }
}
