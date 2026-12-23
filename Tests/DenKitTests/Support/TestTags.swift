import Foundation
import Testing

/// Shared Swift Testing tags. `liveSmoke` marks nightly drift tests that hit real
/// upstreams; they are *also* env-gated (`swift test --filter` is a name regex, not
/// a tag filter — TESTING §5), so the suite carries both the tag and an `.enabled(if:)`.
extension Tag {
    @Tag static var liveSmoke: Self
}

/// True when live-smoke is explicitly enabled (nightly CI sets `RUN_LIVE_SMOKE=1`).
enum LiveSmoke {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["RUN_LIVE_SMOKE"] == "1"
    }
}
