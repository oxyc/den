import Foundation
import Testing
@testable import DenKit

@Suite("DenLog.errorClass")
struct ErrorClassTests {
    private static let secrets = ["private-provider", "8443", "INSTALL_SECRET", "PRIVATE_ERROR", "tok_live_123", "Secret Title"]

    private struct Hostile: Error, CustomStringConvertible, LocalizedError {
        let description = "https://private-provider.example:8443/INSTALL_SECRET/index PRIVATE_ERROR tok_live_123"
        var errorDescription: String? { description }
    }

    private enum Payload: Error { case failed(String), bare }

    private enum Described: Error, CustomStringConvertible {
        case leaky
        var description: String { "PRIVATE_ERROR https://private-provider.example:8443/INSTALL_SECRET" }
    }

    private struct DecodeProbe: Decodable { let items: [Item]; struct Item: Decodable { let title: String } }

    /// Lowercase words, `http-NNN`, `cocoa-N`, `ns-<domain>-N`, a decoding kind with a key path, or a (nested)
    /// type name with an optional case.
    private static var closedShape: Regex<AnyRegexOutput> {
        get throws {
            try Regex(#"^([a-z0-9-]+|decoding-[a-z-]+:[A-Za-z0-9_.#?]*|ns-[A-Za-z0-9_.-]+-\-?[0-9]+|[A-Za-z_][A-Za-z0-9_.-]*)$"#)
        }
    }

    private func assertClean(_ error: any Error, sourceLocation: SourceLocation = #_sourceLocation) -> String {
        let text = DenLog.errorClass(error)
        for secret in Self.secrets {
            #expect(!text.contains(secret), "leaked \(secret) in \(text)", sourceLocation: sourceLocation)
        }
        let shape = try? Self.closedShape
        #expect(shape.flatMap { text.wholeMatch(of: $0) } != nil, "\(text) is outside the closed vocabulary",
                sourceLocation: sourceLocation)
        #expect(text.count <= 120, sourceLocation: sourceLocation)
        return text
    }

    @Test("a URLError carrying a URL and host in userInfo logs only its class")
    func urlError() {
        let url = URL(string: "https://private-provider.example:8443/INSTALL_SECRET/index")!
        let info: [String: Any] = [NSURLErrorFailingURLErrorKey: url, NSLocalizedDescriptionKey: "PRIVATE_ERROR \(url)"]
        #expect(assertClean(URLError(.cannotFindHost, userInfo: info)) == "dns")
        #expect(assertClean(URLError(.timedOut, userInfo: info)) == "timeout")
        #expect(assertClean(URLError(.cancelled, userInfo: info)) == "cancelled")
        #expect(assertClean(URLError(.notConnectedToInternet, userInfo: info)) == "offline")
        #expect(assertClean(URLError(.serverCertificateUntrusted, userInfo: info)) == "tls")
        #expect(assertClean(URLError(.cannotConnectToHost, userInfo: info)) == "refused")
        #expect(assertClean(URLError(.badURL, userInfo: info)) == "url-1000")
    }

    @Test("an error whose description is a URL and a token logs its type name")
    func hostileDescription() {
        #expect(assertClean(Hostile()) == "Hostile")
        #expect(assertClean(Described.leaky) == "Described")
    }

    @Test("an enum keeps its case name and never its payload")
    func enumPayload() {
        #expect(assertClean(Payload.failed("PRIVATE_ERROR https://private-provider.example:8443/INSTALL_SECRET"))
                == "Payload.failed")
        #expect(assertClean(Payload.bare) == "Payload.bare")
    }

    @Test("a wrapped add-on error classifies by case and status, not by its text")
    func addonErrors() {
        let text = "PRIVATE_ERROR https://private-provider.example:8443/INSTALL_SECRET tok_live_123"
        #expect(assertClean(AddonError.transport(text)) == "addon-transport")
        #expect(assertClean(AddonError.decoding(text)) == "addon-decoding")
        #expect(assertClean(AddonError.http(503)) == "http-503")
        #expect(assertClean(AddonError.timedOut) == "timeout")
        #expect(assertClean(AtlasFilterFeedError.atlas(.http(404))) == "http-404")
        #expect(assertClean(AtlasFilterFeedError.atlas(.transport(text))) == "addon-transport")
        #expect(assertClean(AtlasFilterFeedError.atlasUnavailable) == "atlas-unavailable")
        #expect(assertClean(AtlasFilterFeedError.selectionUnsupported(["INSTALL_SECRET"])) == "unsupported")
        #expect(assertClean(HTTPClientError.httpStatus(502)) == "http-502")
        #expect(assertClean(TMDBError.server(status: 500)) == "http-500")
        #expect(assertClean(TMDBError.transport(text)) == "TMDBError.transport")
        #expect(assertClean(CancellationError()) == "cancelled")
    }

    @Test("a DecodingError keeps its kind and coding-key path, never the value")
    func decodingError() throws {
        let json = Data(#"{"items":[{"title":"Secret Title","extra":1},{"nope":"Secret Title"}]}"#.utf8)
        do {
            _ = try JSONDecoder().decode(DecodeProbe.self, from: json)
            Issue.record("expected a decoding failure")
        } catch {
            #expect(assertClean(error) == "decoding-missing-key:items.#.title")
        }
        let wrong = Data(#"{"items":[{"title":7}]}"#.utf8)
        do {
            _ = try JSONDecoder().decode(DecodeProbe.self, from: wrong)
            Issue.record("expected a decoding failure")
        } catch {
            #expect(assertClean(error) == "decoding-type:items.#.title")
        }
        struct Key: CodingKey {
            let stringValue: String
            let intValue: Int? = nil
            init(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { nil }
        }
        let odd = DecodingError.dataCorrupted(.init(codingPath: [Key(stringValue: "Secret Title tok_live_123")],
                                                    debugDescription: "PRIVATE_ERROR"))
        #expect(assertClean(odd) == "decoding-corrupt:?")
    }

    @Test("Cocoa, POSIX and framework NSErrors keep their codes, not their userInfo")
    func foundationErrors() {
        let info: [String: Any] = [NSLocalizedDescriptionKey: "PRIVATE_ERROR", NSFilePathErrorKey: "/INSTALL_SECRET"]
        #expect(assertClean(CocoaError(.fileWriteOutOfSpace, userInfo: info)) == "cocoa-640")
        #expect(assertClean(POSIXError(.ENOSPC)) == "posix-28")
        #expect(assertClean(NSError(domain: "NSSQLiteErrorDomain", code: 13, userInfo: info)) == "ns-NSSQLiteErrorDomain-13")
    }

    @Test("the SQLite stores' errors log their case, not the engine's message")
    func sqliteStoreErrors() {
        #expect(assertClean(KeyValueTable.TableError.statement("no such table: INSTALL_SECRET")) == "TableError.statement")
        #expect(assertClean(SQLiteLibraryStore.StoreError.open("unable to open /INSTALL_SECRET")) == "StoreError.open")
    }
}

@Suite("Log privacy source scan")
struct LogPrivacySourceTests {
    /// A `\(error)` (or its text) interpolated anywhere under DenKit or DenLibraryClient reaches the device log
    /// or a reason string that does. Use `\(DenLog.errorClass(error))`.
    @Test("no error is interpolated into a string under Sources")
    func noRawErrorInterpolation() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let pattern = try Regex(#"\\\((error|error\.localizedDescription|error\.description)\)"#)
        var scanned = 0
        var offenders: [String] = []
        for module in ["DenKit", "DenLibraryClient"] {
            let directory = root.appending(path: "Sources/\(module)")
            let files = try #require(FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" {
                scanned += 1
                let text = try String(contentsOf: file, encoding: .utf8)
                for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
                where line.firstMatch(of: pattern) != nil {
                    offenders.append("\(file.lastPathComponent):\(index + 1)")
                }
            }
        }
        #expect(scanned > 100, "the scan found \(scanned) files: the path moved")
        #expect(offenders.isEmpty, "raw error text in a string: \(offenders.joined(separator: ", "))")
    }
}
