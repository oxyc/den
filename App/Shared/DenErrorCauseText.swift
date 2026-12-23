import SwiftUI

/// A failure's cause worded for the viewer, in the profile's language, with an optional line after it.
/// Both Apple clients show a cause this way, so the locale is read here rather than at every failure view.
struct DenErrorCauseText: View {
    let cause: DenErrorCause
    let note: LocalizedStringKey?
    @Environment(\.locale) private var locale

    init(_ cause: DenErrorCause, note: LocalizedStringKey? = nil) {
        self.cause = cause
        self.note = note
    }

    var body: some View {
        Group {
            Text(verbatim: cause.message(locale: locale))
            if let note { Text(note) }
        }
    }
}
