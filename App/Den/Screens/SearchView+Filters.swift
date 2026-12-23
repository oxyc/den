import DenKit
import SwiftUI

struct SearchSelectedFacets: View {
    let model: SearchModel
    @Environment(\.locale) private var locale

    var body: some View {
        HStack(spacing: 12) {
            ForEach(model.selectedFacets) { facet in
                Button { Task { await model.toggle(facet) } } label: {
                    Label(label(facet), systemImage: "xmark")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel(String.localizedStringWithFormat(
                    AppLocalization.string("Remove %@ filter", locale: locale), label(facet)
                ))
                .accessibilityIdentifier("search_remove_filter_\(facet.id)")
            }
            Button("Clear") { Task { await model.clearFacets() } }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("search_clear_filters")
        }
        .padding(.horizontal, 40)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("search_selected_filters")
    }

    private func label(_ facet: SearchFacet) -> String {
        facet.displayLabel(locale: locale) { AppLocalization.string($0, locale: locale) }
    }
}

struct SearchFilterPanel: View {
    let model: SearchModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    ForEach(SearchFacet.Group.allCases) { group in
                        let facets = model.facetCatalog.filter { $0.group == group }
                        if !facets.isEmpty {
                            VStack(alignment: .leading, spacing: 14) {
                                Text(LocalizedStringKey(group.rawValue))
                                    .font(.title3.bold()).accessibilityAddTraits(.isHeader)
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 210), spacing: 16)], spacing: 16) {
                                    ForEach(facets) { facet in
                                        let selected = model.selectedFacets.contains(facet)
                                        Button { Task { await model.toggle(facet) } } label: {
                                            Text(facet.displayLabel(locale: locale) {
                                                AppLocalization.string($0, locale: locale)
                                            })
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .tint(selected ? .accentColor : .gray.opacity(0.45))
                                        .accessibilityAddTraits(selected ? .isSelected : [])
                                        .accessibilityIdentifier("search_filter_\(facet.id)")
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(50)
            }
            .navigationTitle("Filters")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                if !model.selectedFacets.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Clear") { Task { await model.clearFacets() } }
                    }
                }
            }
        }
        .accessibilityIdentifier("search_filter_panel")
    }
}
