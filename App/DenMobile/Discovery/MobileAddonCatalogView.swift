import DenKit
import DenLibraryClient
import NukeUI
import SwiftUI

/// Renders configured provider-neutral addon catalogs on mobile Home alongside TMDB discovery.
struct MobileHomeAddonCatalogShelves: View {
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext
    let horizontalInset: CGFloat

    var body: some View {
        let shelves = state.addonRead.shelves
        if !shelves.isEmpty {
            ForEach(shelves) { shelf in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: shelf.catalog.name)
                                .font(.headline)
                            Text(verbatim: shelf.addon.name)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        NavigationLink(value: MobileAddonCatalogRoute(
                            baseURL: shelf.baseURL,
                            addon: shelf.addon,
                            catalog: shelf.catalog,
                            initialArguments: shelf.arguments
                        )) {
                            Text("Browse")
                                .font(.subheadline.weight(.semibold))
                        }
                    }
                    .padding(.horizontal, horizontalInset)

                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 12) {
                            ForEach(shelf.items) { item in
                                NavigationLink(value: MobileAddonItemRoute(
                                    baseURL: shelf.baseURL, identity: item.identity
                                )) {
                                    MobileAddonPosterCard(item: item)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, horizontalInset)
                    }
                }
            }
        }
    }
}

/// Mobile browser for one configured addon catalog with extras (search, choices, required extras) and `skip` paging.
struct MobileAddonCatalogView: View {
    let route: MobileAddonCatalogRoute
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext

    @State private var arguments: [String: HearthReadArgumentValue] = [:]
    @State private var searchQuery = ""
    @State private var items: [HearthReadCatalogItem] = []
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                extrasSection
                unsupportedResourcesSection
                if let errorMessage {
                    Text(verbatim: errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if isLoading && items.isEmpty {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("Loading")
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 12)], spacing: 16) {
                        ForEach(items) { item in
                            NavigationLink(value: MobileAddonItemRoute(
                                baseURL: route.baseURL, identity: item.identity
                            )) {
                                MobileAddonPosterCard(item: item)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if route.catalog.supportsPagination, !items.isEmpty {
                        Button(isLoadingMore ? "Loading…" : "Load More") {
                            Task { await loadMore() }
                        }
                        .buttonStyle(.bordered)
                        .disabled(isLoadingMore)
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(16)
        }
        .navigationTitle(route.catalog.name)
        .task {
            arguments = route.initialArguments.isEmpty ? route.catalog.initialArguments : route.initialArguments
            if case .single(let query) = arguments["search"] { searchQuery = query }
            if !route.catalog.hasMissingRequiredExtras(in: arguments) {
                await reload()
            }
        }
    }

    @ViewBuilder private var extrasSection: some View {
        let extras = route.catalog.filterExtras
        if !extras.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(extras, id: \.name) { extra in
                    if extra.name == "search" {
                        HStack(spacing: 8) {
                            TextField("Search", text: $searchQuery)
                                .textFieldStyle(.roundedBorder)
                            Button("Search") {
                                let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty {
                                    arguments.removeValue(forKey: "search")
                                } else {
                                    arguments["search"] = .single(trimmed)
                                }
                                Task { await reload() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    } else if let choices = extra.choices, !choices.isEmpty {
                        choiceRow(extra: extra, choices: choices)
                    }
                }
            }
        }
    }

    private func choiceRow(extra: HearthReadExtra, choices: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: extra.name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if !extra.required {
                        Button("All") {
                            arguments.removeValue(forKey: extra.name)
                            Task { await reload() }
                        }
                        .buttonStyle(.bordered)
                    }
                    ForEach(choices, id: \.self) { choice in
                        let selected = selectedValues(for: extra.name).contains(choice)
                        Button(choice) {
                            toggleChoice(choice, for: extra)
                            Task { await reload() }
                        }
                        .buttonStyle(.borderedProminent)
                        .opacity(selected ? 1.0 : 0.65)
                    }
                }
            }
        }
    }

    @ViewBuilder private var unsupportedResourcesSection: some View {
        let unsupported = route.addon.unsupportedResources
        if !unsupported.isEmpty {
            HStack(spacing: 6) {
                Text(verbatim: unsupported.map(\.name).joined(separator: ", "))
                    .font(.caption.weight(.semibold))
                Text("Unavailable")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func selectedValues(for name: String) -> [String] {
        switch arguments[name] {
        case .single(let value): [value]
        case .multiple(let values): values
        case nil: []
        }
    }

    private func toggleChoice(_ choice: String, for extra: HearthReadExtra) {
        let maxSelections = max(1, extra.maximumSelections ?? 1)
        if maxSelections == 1 {
            arguments[extra.name] = .single(choice)
            return
        }
        var values = selectedValues(for: extra.name)
        if let existing = values.firstIndex(of: choice) {
            if !extra.required || values.count > 1 { values.remove(at: existing) }
        } else if values.count < maxSelections {
            values.append(choice)
        }
        if values.isEmpty {
            arguments.removeValue(forKey: extra.name)
        } else if values.count == 1 {
            arguments[extra.name] = .single(values[0])
        } else {
            arguments[extra.name] = .multiple(values)
        }
    }

    private func reload() async {
        isLoading = true
        errorMessage = nil
        do {
            items = try await state.addonRead.fetchCatalog(
                route: route,
                arguments: arguments,
                context: state.addonRead.projectionContext(for: state, library: library),
                http: state.addonReadHTTP
            )
        } catch HearthReadClientError.updateRequired {
            errorMessage = "Update Required"
        } catch {
            errorMessage = "This catalog is unavailable."
        }
        isLoading = false
    }

    private func loadMore() async {
        guard route.catalog.supportsPagination, !isLoadingMore else { return }
        isLoadingMore = true
        var paged = arguments
        paged["skip"] = .single(String(items.count))
        do {
            let next = try await state.addonRead.fetchCatalog(
                route: route,
                arguments: paged,
                context: state.addonRead.projectionContext(for: state, library: library),
                http: state.addonReadHTTP
            )
            items.append(contentsOf: next)
        } catch {
            errorMessage = "The next page is unavailable."
        }
        isLoadingMore = false
    }
}

private struct MobileAddonPosterCard: View {
    let item: HearthReadCatalogItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            poster
                .frame(width: 112, height: 168)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            Text(verbatim: item.name)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
                .frame(width: 112, alignment: .leading)
            if let release = item.facts.releaseInfo, !release.isEmpty {
                Text(verbatim: release)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    @ViewBuilder private var poster: some View {
        if let url = item.artwork.poster ?? item.artwork.thumbnail {
            LazyImage(url: url) { state in
                if let image = state.image {
                    image.resizable().scaledToFill()
                } else {
                    Color.secondary.opacity(0.2)
                }
            }
        } else {
            ZStack {
                Color.secondary.opacity(0.2)
                Image(systemName: "film")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
