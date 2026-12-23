/// Privacy-bounded diagnostics for SkipDB lookup and segment-scan work.
///
/// Media coordinates, segment boundaries, confidence values, and upstream match text deliberately have no
/// formatting path here. Callers can retain useful operation/outcome evidence without putting viewing identity
/// or playback structure in the diagnostics bundle or remote collector.
public enum SkipSegmentDiagnostics {
    public enum LookupAlignment: String, Sendable {
        case unaligned
        case aligned
    }

    public enum SegmentAlignment: String, Sendable {
        case autoEligible = "auto_eligible"
        case manualOnly = "manual_only"
        case mixed
        case unknown
    }

    public enum ScanOperation: String, Sendable {
        case scan
        case scanAhead = "scan_ahead"
    }

    public enum SkipOutcome: String, Sendable {
        case finishAtEnd = "finish_at_end"
        case autoCancelled = "auto_cancelled"
        case seekUndone = "seek_undone"
    }

    public static func lookupRequest(alignment: LookupAlignment) -> String {
        "skip lookup: request alignment=\(alignment.rawValue)"
    }

    public static func lookupResult(_ segments: SkipSegments) -> String {
        let present = SkipSegment.Kind.allCases.filter { segments.byKind[$0] != nil }
        let kinds = present.isEmpty ? "none" : present.map(\.rawValue).joined(separator: ",")
        return "skip lookup: result count=\(present.count) kinds=\(kinds) alignment=\(alignment(of: segments).rawValue)"
    }

    public static func segmentScan(operation: ScanOperation, status: SegmentScanClient.Status?) -> String {
        "segment scan: operation=\(operation.rawValue) status=\(status?.rawValue ?? "not_needed")"
    }

    public static func skipAction(kind: SkipSegment.Kind, outcome: SkipOutcome,
                                  attempt: Int? = nil, limit: Int? = nil) -> String {
        var message = "skip action: kind=\(kind.rawValue) outcome=\(outcome.rawValue)"
        if let attempt { message += " attempt=\(attempt)" }
        if let limit { message += " limit=\(limit)" }
        return message
    }

    public static func alignment(of segments: SkipSegments) -> SegmentAlignment {
        guard !segments.byKind.isEmpty else { return .unknown }
        let eligible = segments.byKind.values.filter(\.canAutoSkip).count
        if eligible == segments.byKind.count { return .autoEligible }
        if eligible == 0 { return .manualOnly }
        return .mixed
    }
}
