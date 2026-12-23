import CryptoKit
import Foundation

/// The recovery code (den-spec wire/recovery-code.md): den-core makes, reads and derives it (§2, §3); the library key
/// is sealed under the derived wrap key here (§4). Nothing in this file logs, stores or sends the code, `A` or the
/// wrap key: a caller holds them in memory only until its screen closes.
public enum RecoveryCode {
    public enum ReadError: Error, Equatable { case mistyped, checksum }

    /// What a code derives: its locator at den-edge (hex) and the key its entry is sealed under.
    public struct Derived: Sendable {
        public let locator: String
        let wrapKey: SymmetricKey
    }

    static let label = "den/recovery/v1"

    /// §2: a new code — six groups of four — and its 22 data characters, from 22 bytes of the system's CSPRNG.
    public static func make(random: Data? = nil) throws -> (code: String, data: String) {
        let bytes = random ?? Data((0..<22).map { _ in UInt8.random(in: 0...255) })
        struct Made: Decodable { let code: String; let data: String }
        let made: Made = try SyncCore.call(["op": .string("recovery_code"), "random": .string(LibraryWire.hex(bytes))])
        return (made.code, made.data)
    }

    /// §2: typed text as the code's data characters, or why it can't be one. Before any derivation or request.
    public static func read(_ text: String) -> Result<String, ReadError> {
        struct Read: Decodable { let data: String }
        do {
            let read: Read = try SyncCore.call(["op": .string("recovery_read"), "text": .string(text)])
            return .success(read.data)
        } catch SyncCore.Failure.rejected("checksum") {
            return .failure(.checksum)
        } catch {
            return .failure(.mistyped)
        }
    }

    /// §3: one Argon2id at 64 MiB, then HKDF. Seconds on a slow device: never on the main actor.
    public static func derive(data: String) throws -> Derived {
        struct Out: Decodable { let locator: String; let wrapKey: String }
        let out: Out = try SyncCore.call(["op": .string("recovery_derive"), "data": .string(data)])
        guard let key = LibraryWire.fromHex(out.wrapKey), key.count == 32 else { throw SyncCore.Failure.protocolMismatch }
        return Derived(locator: out.locator, wrapKey: SymmetricKey(data: key))
    }

    /// §4: `nonce ‖ ciphertext ‖ tag`, base64url, of `{"v":1,"libraryKey",…,"createdAt"}` with the locator bound in.
    public static func seal(libraryKey: Data, createdAt: Int64, under derived: Derived,
                            nonce: AES.GCM.Nonce = AES.GCM.Nonce()) throws -> String {
        let plaintext = "{\"v\":1,\"libraryKey\":\"\(LibraryWire.base64url(libraryKey))\",\"createdAt\":\(createdAt)}"
        let box = try AES.GCM.seal(Data(plaintext.utf8), using: derived.wrapKey, nonce: nonce,
                                   authenticating: additionalData(derived.locator))
        guard let combined = box.combined else { throw LibraryWire.WireError.malformed }
        return LibraryWire.base64url(combined)
    }

    /// The 32-byte library key a sealed entry holds; nil for one that does not open, or holds no such key.
    public static func open(_ sealed: String, with derived: Derived) -> Data? {
        guard let combined = LibraryWire.fromBase64url(sealed), combined.count >= 28,
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plain = try? AES.GCM.open(box, using: derived.wrapKey, authenticating: additionalData(derived.locator)),
              let body = try? JSONDecoder().decode([String: JSONValue].self, from: plain),
              case .string(let encoded)? = body["libraryKey"],
              let key = LibraryWire.fromBase64url(encoded), key.count == 32 else { return nil }
        return key
    }

    private static func additionalData(_ locator: String) -> Data {
        Data(label.utf8) + (LibraryWire.fromHex(locator) ?? Data())
    }
}

/// One entry of the library's `set:recovery` row (§7), under its locator.
public struct RecoveryEntry: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable { case pending, live }
    public var state: State
    public var library: String
    public var sealed: String
    public var createdAt: Int64
    public var by: String

    public init(state: State, library: String, sealed: String, createdAt: Int64, by: String) {
        self.state = state
        self.library = library
        self.sealed = sealed
        self.createdAt = createdAt
        self.by = by
    }

    /// The row's entries that are still entries: a null is an ended one, and a value this build can't read no code.
    public static func entries(in row: SettingsRow?) -> [String: RecoveryEntry] {
        var entries: [String: RecoveryEntry] = [:]
        for (locator, stamped) in row?.values ?? [:] {
            guard case .string(let json)? = stamped.value, locator.count == 32,
                  locator.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
                  let entry = try? JSONDecoder().decode(RecoveryEntry.self, from: Data(json.utf8)) else { continue }
            entries[locator] = entry
        }
        return entries
    }
}

/// den-edge's `/recovery` routes (§5). The owner's calls carry the library's member proof; `open` carries nothing.
public struct RecoveryClient: Sendable {
    public struct Listed: Decodable, Sendable, Equatable {
        public let locator: String
        public let createdAt: Int64
        public let opens: Int
        public let lastOpenedAt: Int64?
    }

    public enum Posted: Equatable, Sendable { case ok, full, taken, failed }
    /// A list: the entries; den-edge refusing this device's member proof (`403`, with its error code); or no answer.
    public enum Listing: Equatable, Sendable { case entries([Listed]), refused(String), failed }
    public enum Opened: Equatable, Sendable { case sealed(String), unknown, rateLimited(TimeInterval), failed }

    private let http: any HTTPClient
    private let baseURL: URL
    private let member: String?

    public init(http: any HTTPClient, baseURL: URL, keys: LibraryWire.Keys?) {
        self.http = http
        self.baseURL = baseURL
        self.member = keys.map { "\($0.id):\($0.member)" }
    }

    private func request(_ method: String, path: String = "recovery", body: [String: String]? = nil) -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let member { request.setValue(member, forHTTPHeaderField: "x-den-library-member") }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = try? JSONEncoder().encode(body)
        }
        return request
    }

    private static func code(_ data: Data) -> String? {
        (try? JSONDecoder().decode([String: String].self, from: data))?["error"]
    }

    public func post(locator: String, sealed: String) async -> Posted {
        do {
            let (data, response) = try await http.data(for: request("POST", body: ["locator": locator, "sealed": sealed]))
            if (200..<300).contains(response.statusCode) { return .ok }
            switch Self.code(data) {
            case "recovery_full": return .full
            case "locator_taken": return .taken
            default:
                DenLog.shared.error(.library, "recovery: den-edge refused an entry (\(response.statusCode))")
                if !Task.isCancelled {
                    FailureAudit.report(operation: .recovery, kind: .http,
                                        status: response.statusCode, module: .app)
                }
                return .failed
            }
        } catch {
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                DenLog.shared.error(.library, "recovery: posting an entry failed: \(DenLog.errorClass(error))")
                FailureAudit.report(operation: .recovery, kind: .transport,
                                    errorClass: .networkError, module: .app)
            }
            return .failed
        }
    }

    /// This library's entries at den-edge. A refused proof is the caller's to log: it decides when to ask again.
    public func list() async -> Listing {
        struct Body: Decodable { let entries: [Listed] }
        do {
            let (data, response) = try await http.data(for: request("GET"))
            if response.statusCode == 403 {
                if !Task.isCancelled {
                    FailureAudit.report(operation: .recovery, kind: .authority,
                                        status: response.statusCode, module: .app)
                }
                return .refused(Self.code(data) ?? "forbidden")
            }
            guard response.statusCode == 200 else {
                DenLog.shared.error(.library, "recovery: den-edge refused the list (\(response.statusCode))")
                if !Task.isCancelled {
                    FailureAudit.report(operation: .recovery, kind: .http,
                                        status: response.statusCode, module: .app)
                }
                return .failed
            }
            return .entries(try JSONDecoder().decode(Body.self, from: data).entries)
        } catch {
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                DenLog.shared.error(.library, "recovery: listing entries failed: \(DenLog.errorClass(error))")
                FailureAudit.report(operation: .recovery, kind: .transport,
                                    errorClass: .networkError, module: .app)
            }
            return .failed
        }
    }

    /// Best effort: an entry not deleted is left to the next reconcile, which deletes what the row doesn't name.
    public func delete(locator: String) async {
        do {
            _ = try await http.data(for: request("DELETE", body: ["locator": locator]))
        } catch {
            DenLog.shared.error(.library, "recovery: deleting an entry failed, the next check retries: \(DenLog.errorClass(error))")
        }
    }

    public func open(locator: String) async -> Opened {
        do {
            let (data, response) = try await http.data(for: request("POST", path: "recovery/open",
                                                                    body: ["locator": locator]))
            switch response.statusCode {
            case 200:
                guard let sealed = (try? JSONDecoder().decode([String: String].self, from: data))?["sealed"] else {
                    FailureAudit.report(operation: .recovery, kind: .protocol,
                                        errorClass: .decodeError, module: .app)
                    return .failed
                }
                return .sealed(sealed)
            case 404: return .unknown
            case 429:
                return .rateLimited(response.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init) ?? 60)
            default:
                if !Task.isCancelled {
                    FailureAudit.report(operation: .recovery, kind: .http,
                                        status: response.statusCode, module: .app)
                }
                return .failed
            }
        } catch {
            if !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                DenLog.shared.error(.library, "recovery: opening a code failed: \(DenLog.errorClass(error))")
                FailureAudit.report(operation: .recovery, kind: .transport,
                                    errorClass: .networkError, module: .app)
            }
            return .failed
        }
    }
}
