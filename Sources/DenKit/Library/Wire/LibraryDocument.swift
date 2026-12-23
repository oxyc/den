import Foundation
import Synchronization

/// A library v4 document (den-spec wire/library-v4.md §3): a title, a series season, or an account's delivery
/// receipts. Its body is JSON because den-core alone interprets, merges and writes it; this type only carries it, names
/// it, and reads a title document's `rec` fields for the local library.
///
/// A document den-core holds (`HeldDocuments`) is carried as den-core's own JSON text, and parsed only when this build
/// reads a field of it: a sync stages and writes the whole library without one. One this build composes carries its
/// body.
public struct LibraryDocument: Codable, Sendable, Equatable {
    public static let format = 4

    /// The name its row key is the HMAC of, spelled from its identity fields.
    public let name: String
    /// Written by a newer build: read for what this build knows, never written (§4 *Newer rows*).
    public let isNewer: Bool
    /// Its JSON as den-core holds it; nil for a document this build composed.
    let text: String?
    /// Its plaintext as den-core encoded it for a write (`HeldDocuments.applyBatch`, `merge`): sealed as it is.
    let plaintext: Data?
    private let parsed: Parsed

    public enum DocumentError: Error, Equatable { case identity }

    public init(body: [String: JSONValue]) throws {
        name = try Self.name(of: body)
        isNewer = (body["format"]?.number.map(Int.init) ?? 0) > Self.format
        text = nil
        plaintext = nil
        parsed = Parsed(body: body)
    }

    /// A document den-core holds, by its name and JSON text.
    init(name: String, text: String, isNewer: Bool = false, plaintext: Data? = nil) {
        self.name = name
        self.isNewer = isNewer
        self.text = text
        self.plaintext = plaintext
        parsed = Parsed(text: text, name: name)
    }

    public init(from decoder: any Decoder) throws {
        try self.init(body: [String: JSONValue](from: decoder))
    }

    public func encode(to encoder: any Encoder) throws {
        try body.encode(to: encoder)
    }

    /// Its members, with every stamp more than a day ahead of the clock read as the zero stamp (den-spec §4).
    public var body: [String: JSONValue] { parsed.body }

    /// Its JSON: den-core's text, or the composed body written out.
    func jsonText() throws -> String {
        if let text { return text }
        return String(decoding: try JSONEncoder().encode(JSONValue.object(body)), as: UTF8.self)
    }

    public static func == (lhs: LibraryDocument, rhs: LibraryDocument) -> Bool {
        if lhs.parsed === rhs.parsed { return true }
        guard lhs.name == rhs.name, lhs.isNewer == rhs.isNewer else { return false }
        if let left = lhs.text, let right = rhs.text, left == right { return true }
        return lhs.body == rhs.body
    }

    public var kind: String? {
        switch name.prefix(while: { $0 != ":" }) {
        case "title": "title"
        case "season": "season"
        case "dlv": "delivery"
        default: nil
        }
    }

    public var format: Int { isNewer ? (body["format"]?.number.map(Int.init) ?? 0) : Self.format }
    public var json: JSONValue { .object(body) }

    /// The title it belongs to, read from its name: `title:<type>:<id>`, `season:<type>:<id>:<season>`,
    /// `dlv:<provider>:<account>:<type>:<id>[:<season>]`.
    public var title: WireTitle? {
        let parts = name.split(separator: ":", omittingEmptySubsequences: false)
        let at = kind == "delivery" ? 3 : 1
        guard parts.count > at + 1, let type = MediaType(rawValue: String(parts[at])),
              let id = Int(parts[at + 1]) else { return nil }
        return WireTitle(type: type, id: id)
    }

    public var season: Int? {
        let parts = name.split(separator: ":", omittingEmptySubsequences: false)
        switch kind {
        case "season": return parts.count == 4 ? Int(parts[3]) : nil
        case "delivery": return parts.count == 6 ? Int(parts[5]) : nil
        default: return nil
        }
    }

    /// §3's names: `title:<type>:<id>`, `season:tv:<id>:<season>`, `dlv:<provider>:<account>:<type>:<id>[:<season>]`.
    /// den-core's `doc_name` spells the same; `LibraryV4Tests` holds the two together.
    static func name(of body: [String: JSONValue]) throws -> String {
        guard case .object(let title)? = body["title"], let type = title["type"]?.string,
              let id = title["id"]?.number, id >= 0, id == id.rounded() else { throw DocumentError.identity }
        let coordinate = "\(type):\(Int64(id))"
        let season = body["season"]?.number.map { Int64($0) }
        switch body["kind"]?.string {
        case "title": return "title:\(coordinate)"
        case "season":
            guard let season else { throw DocumentError.identity }
            return "season:\(coordinate):\(season)"
        case "delivery":
            guard let provider = body["provider"]?.string, let account = body["account"]?.string else {
                throw DocumentError.identity
            }
            return "dlv:\(provider):\(account):\(coordinate)" + (season.map { ":\($0)" } ?? "")
        default: throw DocumentError.identity
        }
    }

    /// The members that name a document of `kind` for `title` (and `season`), as its first write starts it.
    static func identity(kind: String, title: WireTitle, season: Int? = nil) -> [String: JSONValue] {
        var body: [String: JSONValue] = [
            "format": .number(Double(format)), "kind": .string(kind),
            "title": .object(["type": .string(title.type.rawValue), "id": .number(Double(title.id))]),
        ]
        if let season { body["season"] = .number(Double(season)) }
        return body
    }

    /// A composed body, or den-core's text parsed on first read.
    private final class Parsed: Sendable {
        private let text: String?
        private let name: String
        private let cache: Mutex<[String: JSONValue]?>

        init(body: [String: JSONValue]) {
            text = nil
            name = ""
            cache = Mutex(body)
        }

        init(text: String, name: String) {
            self.text = text
            self.name = name
            cache = Mutex(nil)
        }

        var body: [String: JSONValue] {
            if let body = cache.withLock({ $0 }) { return body }
            guard let text, case .object(let read)? = try? JSONValue.parse(Data(text.utf8)) else { return [:] }
            let believed = LibraryDocument.believed(read)
            if believed != read {
                DenLog.shared.error(.library, "library log: \(name) is stamped in the future — not believed")
            }
            cache.withLock { $0 = believed }
            return believed
        }
    }
}

// MARK: - Future stamps

extension LibraryDocument {
    /// `body` with every stamp more than a day ahead of `now` read as the zero stamp (den-spec §4). A wrong clock, or a
    /// key holder writing year 2100, would otherwise win every merge for good.
    static func believed(_ body: [String: JSONValue], now: Date = Date()) -> [String: JSONValue] {
        let limit = Double(TitleRow.milliseconds(now) + WireRow.futureTolerance)
        func demote(_ value: JSONValue) -> JSONValue {
            switch value {
            case .array(let values):
                if values.count == 3, let milliseconds = values.first?.number,
                   values.dropFirst().first?.number != nil, values.last?.string != nil, milliseconds > limit {
                    return .array([.number(0), .number(0), .string("")])
                }
                return .array(values.map(demote))
            case .object(let values): return .object(values.mapValues(demote))
            default: return value
            }
        }
        return body.mapValues(demote)
    }
}

// MARK: - Title documents and the local library

extension LibraryDocument {
    /// The `rec` fields a title document holds (§3), the same set a v3 `rec` row has.
    static let titleFields = ["status", "resume", "reaction", "deleted", "dismissed", "episodesReset",
                              "addedAt", "watchedAt"]

    /// A title document read as the `rec` row the local library already knows how to apply. An absent stamped field
    /// counts as its value at the zero stamp (v3 §7), so it loses to any edit this device makes.
    var titleRow: TitleRow? {
        guard kind == "title", let title else { return nil }
        if let text, !isNewer {
            // den-core's text decoded straight into the fields, rather than parsed, rebuilt and decoded again.
            do {
                let read = try JSONDecoder().decode(TitleFields.self, from: Data(text.utf8))
                let row = TitleRow(schema: 2, title: title,
                                   status: read.status ?? WireStamped(WatchStatus.none, at: .zero),
                                   resume: read.resume ?? WireProgress(value: 0, at: .zero, viewing: 0),
                                   reaction: read.reaction ?? WireStamped(nil, at: .zero),
                                   deleted: read.deleted ?? WireStamped(false, at: .zero),
                                   dismissed: read.dismissed ?? WireStamped(false, at: .zero),
                                   episodesReset: read.episodesReset, addedAt: read.addedAt ?? 0,
                                   watchedAt: read.watchedAt)
                return WireRow.title(row).demotingFutureStamps().title
            } catch {
                DenLog.shared.error(.library, "library v4: \(name) has unreadable title fields (\(DenLog.errorClass(error))) — \(title)")
                return nil
            }
        }
        var fields: [String: JSONValue] = [
            "kind": .string("rec"), "schema": .number(2), "title": body["title"] ?? .null,
            "status": .object(["value": .string("none"), "at": Self.zeroStamp]),
            "resume": .object(["value": .number(0), "viewing": .number(0), "at": Self.zeroStamp]),
            "reaction": .object(["value": .null, "at": Self.zeroStamp]),
            "deleted": .object(["value": .bool(false), "at": Self.zeroStamp]),
            "dismissed": .object(["value": .bool(false), "at": Self.zeroStamp]),
            "addedAt": .number(0),
        ]
        for field in Self.titleFields { if let value = body[field], value != .null { fields[field] = value } }
        do {
            return try JSONDecoder().decode(TitleRow.self, from: JSONValue.object(fields).serialized())
        } catch {
            DenLog.shared.error(.library, "library v4: \(name) has unreadable title fields (\(DenLog.errorClass(error))) — \(title)")
            return nil
        }
    }

    /// This device's view of a title over the document as last read: every `rec` field it holds, without adding one
    /// the document lacks and this device never set (a field at the zero stamp, §3 "a writer never adds a field it did
    /// not write"). Members it does not know — a film's `watch`, a newer build's fields — are the document's own.
    /// `excluding` names fields left as the document has them: a film's `status` and `resume`, which `apply_write` keeps
    /// in step with its `watch`.
    static func title(_ row: TitleRow, over known: LibraryDocument?,
                      excluding: Set<String> = []) throws -> LibraryDocument {
        var body = known?.body ?? identity(kind: "title", title: row.title)
        guard let encoded = try JSONValue.parse(JSONEncoder().encode(row)).object else {
            throw DecodingError.typeMismatch([String: JSONValue].self,
                                             .init(codingPath: [], debugDescription: "a title row is not an object"))
        }
        let zero = Self.zeroStamp
        for field in titleFields where !excluding.contains(field) {
            guard let value = encoded[field] else { continue }
            if body[field] == nil {
                let unset: Bool
                switch value {
                case .null: unset = true
                case .object(let stamped): unset = stamped["at"] == zero
                case .array: unset = value == zero
                case .number(let ms): unset = ms == 0
                default: unset = false
                }
                if unset { continue }
            }
            body[field] = value
        }
        return try LibraryDocument(body: body)
    }

    private static let zeroStamp: JSONValue = .array([.number(0), .number(0), .string("")])

    /// The `rec` fields of a title document, each absent or `null` when it has none.
    private struct TitleFields: Decodable {
        let status: WireStamped<WatchStatus>?
        let resume: WireProgress?
        let reaction: WireStamped<Reaction?>?
        let deleted: WireStamped<Bool>?
        let dismissed: WireStamped<Bool>?
        let episodesReset: WireStamp?
        let addedAt: Int64?
        let watchedAt: Int64?
    }
}

extension JSONValue {
    var string: String? { if case .string(let value) = self { value } else { nil } }
    var number: Double? { if case .number(let value) = self { value } else { nil } }
    var object: [String: JSONValue]? { if case .object(let value) = self { value } else { nil } }
}
