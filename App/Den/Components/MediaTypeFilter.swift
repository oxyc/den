import DenKit
import SwiftUI

/// Shared state for screens that show one catalogue through All / Movies / Series facets.
/// Consumers that build remote rows use `mediaType` to avoid fetching the excluded facet; local
/// collections use `includes(_:)` while preserving their source order.
enum MediaTypeFilter: String, CaseIterable, Hashable, Sendable {
    case all = "All"
    case movies = "Movies"
    case series = "Series"

    var mediaType: MediaType? {
        switch self {
        case .all: nil
        case .movies: .movie
        case .series: .tv
        }
    }

    func includes(_ candidate: MediaType) -> Bool {
        mediaType == nil || mediaType == candidate
    }

    static func hasChoices(_ mediaTypes: [MediaType]) -> Bool {
        Set(mediaTypes).count > 1
    }
}

/// The one tvOS treatment for a media-type facet. Collection navigation uses `.tabs`; this value
/// choice uses `.segmented`, a fixed readable width, and a shared VoiceOver label.
struct MediaTypeFilterPicker: View {
    @Binding var selection: MediaTypeFilter
    var accessibilityID = "media_type_filter"
    /// Tabs instead of a segmented pill, for a filter that sits directly on the page rather than in a panel: the
    /// segmented control draws its own gray backing, which reads as a box around a bare screen.
    var asTabs = false
    @Environment(\.locale) private var locale

    var body: some View {
        picker
            .frame(maxWidth: asTabs ? 800 : 640)
            .accessibilityIdentifier(accessibilityID)
    }

    @ViewBuilder private var picker: some View {
        let picker = Picker(AppLocalization.string("Type", locale: locale), selection: $selection) {
            ForEach(MediaTypeFilter.allCases, id: \.self) { filter in
                Text(AppLocalization.string(filter.rawValue, locale: locale)).tag(filter)
            }
        }
        if asTabs {
            picker.pickerStyle(.tabs)
        } else {
            picker.pickerStyle(.segmented)
        }
    }
}
