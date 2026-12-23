import Foundation

public struct TextSubtitleCue: Sendable, Equatable {
    public let start: TimeInterval
    public let end: TimeInterval
    public let text: String

    public init(start: TimeInterval, end: TimeInterval, text: String) {
        self.start = start
        self.end = end
        self.text = text
    }

    public func contains(_ time: TimeInterval) -> Bool { time >= start && time < end }
}

/// Small, strict parser for the text sidecars subtitle add-ons return. SRT and WebVTT share the same cue timing
/// shape; unsupported/malformed cues are dropped instead of ever interpreting their content as markup.
public enum TextSubtitleParser {
    public static func parse(_ data: Data) -> [TextSubtitleCue] {
        guard var text = String(data: data, encoding: .utf8) else { return [] }
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return text.components(separatedBy: "\n\n").compactMap(parseBlock)
            .sorted { $0.start != $1.start ? $0.start < $1.start : $0.end < $1.end }
    }

    private static func parseBlock(_ block: String) -> TextSubtitleCue? {
        var lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !lines.isEmpty else { return nil }
        if lines[0].hasPrefix("WEBVTT") || lines[0].hasPrefix("NOTE") { return nil }
        if !lines[0].contains(" --> ") { lines.removeFirst() }
        guard let timing = lines.first, let arrow = timing.range(of: " --> ") else { return nil }
        let left = String(timing[..<arrow.lowerBound])
        let right = timing[arrow.upperBound...].split(separator: " ").first.map(String.init) ?? ""
        guard let start = timestamp(left), let end = timestamp(right), end > start else { return nil }
        lines.removeFirst()
        let body = sanitize(lines.joined(separator: "\n"))
        guard !body.isEmpty else { return nil }
        return TextSubtitleCue(start: start, end: end, text: body)
    }

    private static func timestamp(_ raw: String) -> TimeInterval? {
        let fields = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            .split(separator: ":")
        guard fields.count == 2 || fields.count == 3,
              let seconds = Double(fields.last ?? "") else { return nil }
        let minutesIndex = fields.count - 2
        guard let minutes = Double(fields[minutesIndex]) else { return nil }
        let hours = fields.count == 3 ? Double(fields[0]) ?? -1 : 0
        guard hours >= 0, minutes >= 0, minutes < 60, seconds >= 0, seconds < 60 else { return nil }
        return hours * 3_600 + minutes * 60 + seconds
    }

    private static func sanitize(_ raw: String) -> String {
        var result = ""
        var insideTag = false
        for character in raw {
            if character == "<" { insideTag = true; continue }
            if character == ">" { insideTag = false; continue }
            if !insideTag { result.append(character) }
        }
        return result.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
