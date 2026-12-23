import Foundation

/// Assembles the bounded inline tvOS diagnostics report — app/engine versions, the installed addons' versions
/// and health, and recent **already-redacted** log events (CC-01 runs before the ring buffer). Pure → testable;
/// the app shows the result locally. There is no export/upload or correlated support id.
///
/// `addons` and event text can originate outside Den. This boundary redacts, flattens and caps them even when a
/// caller forgets, so a manifest or health response cannot inject credentials, extra lines or an unbounded report.
public enum DiagnosticsBundle {
    static let maxReportBytes = 16 * 1024
    private static let maxAddons = 20
    private static let maxFieldScalars = 256
    private static let maxFieldScanScalars = 1_024

    public static func build(appVersion: String, denKitVersion: String, engine: String,
                             addons: [String] = [], events: [LogEvent]) -> String {
        var lines = [
            "Den diagnostics", displayField("App: \(appVersion)"), displayField("DenKit: \(denKitVersion)"),
            displayField("Engine: \(engine)"),
        ]
        if !addons.isEmpty {
            lines += ["", "Plugins:"] + addons.prefix(maxAddons).map(displayField)
        }
        lines += ["", "Recent events (redacted):"]
        lines += events.suffix(50).map { displayField("[\($0.category.rawValue)] \($0.message)") }
        return bounded(lines)
    }

    /// Sanitizes one untrusted value for both the visible diagnostics rows and the inline report.
    /// The wider pre-redaction cap lets the redactor see a complete credential that begins inside the displayed
    /// prefix without allowing a malicious manifest or log record to make regex work grow without bound.
    public static func displayField(_ raw: String) -> String {
        let admitted = String(raw.unicodeScalars.prefix(maxFieldScanScalars))
        let redacted = Redactor().redact(admitted)
        let flattened = redacted.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar)
                ? UnicodeScalar(" ") : scalar
        }
        return String(String.UnicodeScalarView(flattened).prefix(maxFieldScalars))
    }

    private static func bounded(_ lines: [String]) -> String {
        var report = ""
        for line in lines {
            let candidate = report.isEmpty ? line : "\(report)\n\(line)"
            guard candidate.utf8.count <= maxReportBytes else {
                let marker = "\n[report truncated]"
                if report.utf8.count + marker.utf8.count <= maxReportBytes { report += marker }
                break
            }
            report = candidate
        }
        return report
    }
}
