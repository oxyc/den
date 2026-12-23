import Foundation

/// A closed, content-free subtitle diagnostic. Callers can describe rendering facts, but there is no case that
/// accepts cue text, rich-text runs, markup, a nearest/shown string, or a source-provided track name.
/// `DenLog.subtitle` is the only rendering boundary, so its OSLog, ring and remote events are identical.
public enum SubtitleDiagnosticEvent: Sendable, Equatable {
    public enum SanitisationResult: String, Sendable, Equatable { case changed, empty }

    public enum SidecarRecovery: String, Sendable, Equatable {
        case reloadSameFile = "reload-same-file"
        case strictFallback = "strict-fallback"
        case sparseFallback = "sparse-fallback"
        case embeddedFallback = "embedded-fallback"
        case turnedOff = "off"
    }

    public enum ResyncFailure: String, Sendable, Equatable {
        case invalidURL = "invalid-url"
        case network
        case alignment
        case referenceUnavailable = "reference-unavailable"
        case serviceUnavailable = "service-unavailable"
        case http
        case serviceRefused = "service-refused"
    }

    public enum LookupFailure: String, Sendable, Equatable {
        case missingEpisodeCoordinates = "missing-episode-coordinates"
        case identifierUnavailable = "identifier-unavailable"
        case addonFailed = "addon-failed"
        case noProvider = "no-provider"
    }

    public enum CueKind: Sendable, Equatable {
        case text
        case bitmap(width: Int, height: Int)
        case unknown

        fileprivate var label: String {
            switch self {
            case .text: "text"
            case .bitmap(let width, let height):
                "bitmap \(Self.dimension(width))x\(Self.dimension(height))"
            case .unknown: "unknown"
            }
        }

        private static func dimension(_ value: Int) -> Int { min(16_384, max(0, value)) }
    }

    public struct Cue: Sendable, Equatable {
        public let start: Double
        public let end: Double
        public let kind: CueKind

        public init(start: Double, end: Double, kind: CueKind) {
            self.start = start
            self.end = end
            self.kind = kind
        }

        public static func text(start: Double, end: Double) -> Cue {
            Cue(start: start, end: end, kind: .text)
        }
    }

    public struct CueRange: Sendable, Equatable {
        public let start: Double
        public let end: Double
        public init(start: Double, end: Double) { self.start = start; self.end = end }
    }

    /// Container fields are source-provided, so normalize them to short tokens here and deliberately omit the
    /// arbitrary track name. This is useful for selection diagnosis without turning media metadata into log text.
    public struct Track: Sendable, Equatable {
        public let id: Int
        public let language: String
        public let codec: String
        public let isForced: Bool
        public let isHearingImpaired: Bool
        public let isCommentary: Bool
        public let isDefault: Bool

        public init(id: Int, language: String?, codec: String, isForced: Bool = false,
                    isHearingImpaired: Bool = false, isCommentary: Bool = false, isDefault: Bool = false) {
            self.id = min(1_000_000, max(-1, id))
            self.language = Self.token(language, maxLength: 8, fallback: "und", allowsHyphen: true)
            self.codec = Self.token(codec, maxLength: 16, fallback: "unknown", allowsHyphen: false)
            self.isForced = isForced
            self.isHearingImpaired = isHearingImpaired
            self.isCommentary = isCommentary
            self.isDefault = isDefault
        }

        private static func token(_ value: String?, maxLength: Int, fallback: String,
                                  allowsHyphen: Bool) -> String {
            guard let value else { return fallback }
            let allowed = value.lowercased().unicodeScalars.filter {
                ($0.value >= 97 && $0.value <= 122) || ($0.value >= 48 && $0.value <= 57)
                    || (allowsHyphen && $0 == "-")
            }
            let bounded = String(String.UnicodeScalarView(allowed.prefix(maxLength)))
            return bounded.isEmpty ? fallback : bounded
        }

        fileprivate var label: String {
            "id=\(id) \(language) \(codec)"
                + (isForced ? " FORCED" : "")
                + (isHearingImpaired ? " sdh" : "")
                + (isCommentary ? " commentary" : "")
                + (isDefault ? " default" : "")
        }
    }

    case sanitised(start: Double, result: SanitisationResult)
    case arrived(sequence: Int, cue: Cue)
    /// `partial`: some expected cue is on screen and another is not (only meaningful when `drawing` is false).
    case heartbeat(drawing: Bool, partial: Bool = false, clock: Double, delay: Double, textCount: Int, imageCount: Int,
                   windowStart: Double, windowEnd: Double, nearest: Cue?, showing: [CueKind])
    case miss(silentFor: Double, clock: Double, cueCount: Int, windowStart: Double, windowEnd: Double,
              previous: CueRange?, next: CueRange?, zeroLengthCount: Int)
    case placement(width: Int, height: Int, position: [Double], display: [Double]?, picture: [Double], frame: [Double])
    case inventory(trackCount: Int, bitmapCount: Int, codecs: [String])
    case cueInventory(textCount: Int, imageCount: Int)
    case trackEnumerationRetry(after: Double)
    case sidecarRecovery(SidecarRecovery)
    case sessionReplaced
    case resyncSucceeded(viaSparse: Bool, audioStreamIndex: Int?)
    case resyncFailed(ResyncFailure, audioStreamIndex: Int?)
    case lookupFailed(LookupFailure)
    case lookupCompleted(subtitleCount: Int, addonCount: Int, hashMatchCount: Int, hadVideoHash: Bool)
    case trackListed(Track)
    case trackSelected(Track)
    case trackAutoPicked(Track)

    /// Rendered only inside `DenLog`, after all fields have been reduced to bounded metadata.
    var message: String {
        switch self {
        case .sanitised(let start, let result):
            return String(format: "cue %.3f sanitised: kind=text result=%@", Self.time(start), result.rawValue)
        case .arrived(let sequence, let cue):
            return String(format: "cue #%d %.3f–%.3f kind=%@", Self.count(sequence), Self.time(cue.start),
                          Self.time(cue.end), cue.kind.label)
        case let .heartbeat(drawing, partial, clock, delay, textCount, imageCount, windowStart, windowEnd,
                            nearest, showing):
            let nearestText = nearest.map {
                String(format: "%.1f–%.1f %@", Self.time($0.start), Self.time($0.end), $0.kind.label)
            } ?? "none"
            let showingText = showing.isEmpty ? "none" : showing.prefix(2).map(\.label).joined(separator: "+")
            return String(format: "%@ clock=%.1f delay=%.1f cues=%d(%d img) window=%.1f–%.1f",
                          drawing ? "drawing" : (partial ? "PARTIAL" : "BLANK"), Self.time(clock), Self.delay(delay),
                          Self.count(textCount), Self.count(imageCount), Self.time(windowStart), Self.time(windowEnd))
                + " nearest=\(nearestText) showing=\(showingText)"
        case let .miss(silentFor, clock, cueCount, windowStart, windowEnd, previous, next, zeroLengthCount):
            return String(format: "subtitle cue expected but not presented for %.0fs — clock %.1fs, %d cue(s) covering %.1f–%.1fs",
                          Self.duration(silentFor), Self.time(clock), Self.count(cueCount), Self.time(windowStart),
                          Self.time(windowEnd))
                + " · previous \(Self.range(previous)) · next \(Self.range(next))"
                + " · zero-length \(Self.count(zeroLengthCount))"
        case let .placement(width, height, position, display, picture, frame):
            return "cue placement: bitmap \(Self.dimension(width))×\(Self.dimension(height)) "
                + "pos \(Self.rect(position)) · display \(display.map(Self.size) ?? "nil") "
                + "· picture \(Self.rect(picture)) · frame \(Self.rect(frame))"
        case let .inventory(trackCount, bitmapCount, codecs):
            let safeCodecs = codecs.prefix(16).map { Track(id: 0, language: nil, codec: $0).codec }
            let shape = trackCount > 0 && bitmapCount == trackCount ? " — all bitmap"
                : bitmapCount == 0 ? "" : " — mixed"
            return "subtitles: \(Self.count(trackCount)) embedded, \(Self.count(bitmapCount)) bitmap"
                + "\(shape) [\(safeCodecs.joined(separator: ","))]"
        case .cueInventory(let textCount, let imageCount):
            return "subtitle cues: \(Self.count(textCount)) text, \(Self.count(imageCount)) image"
        case .trackEnumerationRetry(let after):
            return String(format: "subtitles: no tracks enumerated after %.0fs — re-demuxing",
                          Self.duration(after))
        case .sidecarRecovery(let action): return "subtitle sidecar recovery: \(action.rawValue)"
        case .sessionReplaced: return "subtitle session replaced"
        case .resyncSucceeded(let viaSparse, let audioStreamIndex):
            return "subtitle resync: outcome=synced mode=\(viaSparse ? "sparse" : "strict")"
                + " audio=\(Self.optionalIndex(audioStreamIndex))"
        case .resyncFailed(let failure, let audioStreamIndex):
            return "subtitle resync: outcome=failed reason=\(failure.rawValue)"
                + " audio=\(Self.optionalIndex(audioStreamIndex))"
        case .lookupFailed(let failure): return "subtitle lookup: outcome=failed reason=\(failure.rawValue)"
        case let .lookupCompleted(subtitleCount, addonCount, hashMatchCount, hadVideoHash):
            return "subtitle lookup: outcome=completed subtitles=\(Self.count(subtitleCount))"
                + " addons=\(Self.count(addonCount)) hash=\(hadVideoHash ? Self.count(hashMatchCount) : -1)"
        case .trackListed(let track): return "  sub \(track.label)"
        case .trackSelected(let track): return "sub track selected: \(track.label)"
        case .trackAutoPicked(let track): return "sub auto-picked: \(track.label) (shared policy)"
        }
    }

    private static func finite(_ value: Double, limit: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(limit, max(-limit, value))
    }
    private static func time(_ value: Double) -> Double { finite(value, limit: 604_800) }
    private static func delay(_ value: Double) -> Double { finite(value, limit: 3_600) }
    private static func duration(_ value: Double) -> Double { min(86_400, max(0, finite(value, limit: 86_400))) }
    private static func count(_ value: Int) -> Int { min(1_000_000, max(0, value)) }
    private static func optionalIndex(_ value: Int?) -> String {
        value.map { String(min(1_000_000, max(-1, $0))) } ?? "none"
    }
    private static func dimension(_ value: Int) -> Int { min(16_384, max(0, value)) }
    private static func range(_ value: CueRange?) -> String {
        value.map { String(format: "%.1f–%.1fs", time($0.start), time($0.end)) } ?? "none"
    }
    private static func numbers(_ values: [Double], count: Int) -> [Double] {
        Array(values.prefix(count)).map { finite($0, limit: 100_000) }
            + Array(repeating: 0, count: max(0, count - values.count))
    }
    private static func rect(_ values: [Double]) -> String {
        let v = numbers(values, count: 4)
        return String(format: "(%.3f,%.3f %.3f×%.3f)", v[0], v[1], v[2], v[3])
    }
    private static func size(_ values: [Double]) -> String {
        let v = numbers(values, count: 2)
        return String(format: "%.0f×%.0f", v[0], v[1])
    }
}
