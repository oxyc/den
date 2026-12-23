import Foundation

/// Engine-neutral subtitle choice shared by Apple TV and mobile.
///
/// Candidate indices deliberately point back into the adapter's own inventory. den-core's `subtitle_pick` decides
/// language, role and embedded-vs-sidecar precedence without knowing anything about Aether or AVFoundation handles.
public enum SubtitleSelectionPolicy {
    public struct Context: Sendable, Equatable {
        public var preferredLanguage: String?
        public var isExplicit: Bool
        public var viewerLanguages: [String]
        public var audioLanguage: String?
        public var originalLanguage: String?
        /// The playing release's file name: den-core reads an untagged own track as English unless it names
        /// another language.
        public var filename: String?

        public init(preferredLanguage: String?, isExplicit: Bool, viewerLanguages: [String],
                    audioLanguage: String?, originalLanguage: String?, filename: String? = nil) {
            self.preferredLanguage = preferredLanguage
            self.isExplicit = isExplicit
            self.viewerLanguages = viewerLanguages
            self.audioLanguage = audioLanguage
            self.originalLanguage = originalLanguage
            self.filename = filename
        }
    }

    public struct Embedded: Sendable, Equatable {
        public var language: String?
        public var isForced: Bool
        public var isHearingImpaired: Bool
        public var isCommentary: Bool
        public var isBitmap: Bool
        public var isDefault: Bool

        public init(language: String?, isForced: Bool = false, isHearingImpaired: Bool = false,
                    isCommentary: Bool = false, isBitmap: Bool = false, isDefault: Bool = false) {
            self.language = language
            self.isForced = isForced
            self.isHearingImpaired = isHearingImpaired
            self.isCommentary = isCommentary
            self.isBitmap = isBitmap
            self.isDefault = isDefault
        }
    }

    public struct External: Sendable, Equatable {
        public var language: String
        public var isPartial: Bool
        public var hashMatch: Bool

        public init(language: String, isPartial: Bool = false, hashMatch: Bool = false) {
            self.language = language
            self.isPartial = isPartial
            self.hashMatch = hashMatch
        }
    }

    public enum Choice: Sendable, Equatable {
        case embedded(Int)
        case external(Int)
    }

    /// What a client that picks incrementally (the inventory grows as tracks enumerate and the addon lookup
    /// lands) should do with the inventory it has right now.
    public enum Outcome: Sendable, Equatable {
        /// Select this track.
        case pick(Choice)
        /// Nothing matches yet, but a later inventory may: keep trying, and do not latch.
        case pending
        /// Nothing matches and nothing will: latch, and stop evaluating until the source changes.
        case settled
    }

    /// den-core's `subtitle_pick` — the rule Den Web picks with too — for the inventory there is now, plus the one
    /// fact an incremental client lacks: whether the network inventory is final. Only an explicit Off is terminal
    /// before that. An explicit language with no match yet stays `pending` until `externalInventorySettled` (the
    /// addon lookup for this exact source finished, empty or failed included), because the match may be in the lookup
    /// that has not arrived. Automatic mode derives its language from the audio track and the inventory, both of
    /// which can still move, so it never settles. A refusal is logged and settles: the player shows nothing rather
    /// than ask again on every inventory change.
    public static func outcome(context: Context, embedded: [Embedded], external: [External],
                               externalInventorySettled: Bool) -> Outcome {
        do {
            let answer: Answer = try SyncCore.call(request(
                context: context, embedded: embedded, external: external,
                externalInventorySettled: externalInventorySettled))
            switch (answer.outcome, answer.source, answer.index) {
            case ("pick", "embedded", let index?) where embedded.indices.contains(index):
                return .pick(.embedded(index))
            case ("pick", "external", let index?) where external.indices.contains(index):
                return .pick(.external(index))
            case ("pending", _, _): return .pending
            case ("settled", _, _): return .settled
            default: throw SyncCore.Failure.protocolMismatch
            }
        } catch {
            DenLog.shared.error(.player, "subtitle pick refused: \(DenLog.errorClass(error))")
            return .settled
        }
    }

    private struct Answer: Decodable {
        let outcome: String
        let source: String?
        let index: Int?
    }

    private static func request(context: Context, embedded: [Embedded], external: [External],
                                externalInventorySettled: Bool) -> [String: JSONValue] {
        let text = { (value: String?) in value.map(JSONValue.string) ?? .null }
        return [
            "op": .string("subtitle_pick"),
            "language": text(context.preferredLanguage),
            "explicit": .bool(context.isExplicit),
            "viewer": .array(context.viewerLanguages.map(JSONValue.string)),
            "audio": text(context.audioLanguage),
            "original": text(context.originalLanguage),
            "embedded": .array(embedded.map {
                .object(["language": text($0.language), "forced": .bool($0.isForced),
                         "hearing_impaired": .bool($0.isHearingImpaired), "commentary": .bool($0.isCommentary),
                         "bitmap": .bool($0.isBitmap), "default": .bool($0.isDefault)])
            }),
            "external": .array(external.map {
                .object(["language": .string($0.language), "partial": .bool($0.isPartial),
                         "hash_match": .bool($0.hashMatch)])
            }),
            "settled": .bool(externalInventorySettled),
            "filename": text(context.filename),
        ]
    }

    public static func isDub(audioLanguage: String?, originalLanguage: String?, subtitleLanguage: String) -> Bool {
        guard let audioLanguage, let originalLanguage else { return false }
        let target = LanguageCatalog.canonical(subtitleLanguage)
        return LanguageCatalog.canonical(audioLanguage) == target
            && LanguageCatalog.canonical(originalLanguage) != target
    }
}
