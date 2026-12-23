import SwiftUI

/// Shared status/feedback row (UI-01) — one definition for the working / success / failure
/// pattern that every connect/validate flow used to repeat inline (with drifting icons,
/// colours, and missing accessibility ids). Use `StatusRow.success/.failure/.working`.
///
/// These rows are non-focusable Form content, so the semantic green/orange stay legible; the
/// focus-vanish concern (UI-06) is about *focusable* elements, not these.
struct StatusRow: View {
    enum Kind: Equatable { case working, success, failure }

    let kind: Kind
    let text: String
    let id: String

    /// The leading symbol (empty for `.working`, which shows a spinner instead).
    var systemImage: String {
        switch kind {
        case .working: return ""
        case .success: return "checkmark.circle.fill"
        case .failure: return "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        Group {
            switch kind {
            case .working:
                HStack { ProgressView(); Text(text) }
            case .success:
                Label(text, systemImage: systemImage).foregroundStyle(.green)
            case .failure:
                Label(text, systemImage: systemImage).foregroundStyle(.orange)
            }
        }
        .accessibilityIdentifier(id)
    }

    static func working(_ text: String, id: String) -> StatusRow { .init(kind: .working, text: text, id: id) }
    static func success(_ text: String, id: String) -> StatusRow { .init(kind: .success, text: text, id: id) }
    static func failure(_ text: String, id: String) -> StatusRow { .init(kind: .failure, text: text, id: id) }
}

/// A 6-ish digit code the user types on their phone (SIMKL / Quick Connect / pairing).
/// One uniform treatment (UI-04) — these used to render at `.headline` in one place and
/// `.largeTitle` in another. The per-character a11y label reads it out clearly.
struct UserCodeDisplay: View {
    let code: String
    let id: String

    init(_ code: String, id: String) {
        self.code = code
        self.id = id
    }

    var body: some View {
        Text(code)
            .font(.largeTitle.monospaced().bold())
            .accessibilityIdentifier(id)
            .accessibilityLabel(code.map(String.init).joined(separator: " "))
    }
}
