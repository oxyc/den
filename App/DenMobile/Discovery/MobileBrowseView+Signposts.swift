import DenKit

extension MobileBrowseView {
    /// Ends Browse's first-content signpost and closes any matching tap-to-first-content route transition.
    func finishFirstContent(_ span: Perf.Span, source: MobileBrowseFirstContent.Source) {
        Perf.end(span, "first \(source.rawValue)")
        ScreenMetrics.completeTransition(for: kind == .movies ? .movies : .series, detail: source.rawValue)
    }
}
