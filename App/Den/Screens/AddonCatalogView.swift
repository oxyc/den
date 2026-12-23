import DenKit
import NukeUI
import SwiftUI

/// Home shelves for configured provider-neutral addon catalogs alongside TMDB discovery.
struct HomeAddonCatalogShelves: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router

    var body: some View {
        let shelves = app.addonReadCatalogs.shelves
        if !shelves.isEmpty {
            ForEach(shelves) { shelf in
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .firstTextBaseline, spacing: 16) {
                        Text(verbatim: shelf.catalog.name)
                            .font(.title3.weight(.semibold))
                        Text(verbatim: shelf.addon.name)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Browse") {
                            router.push(AddonCatalogRoute(
                                baseURL: shelf.baseURL,
                                addon: shelf.addon,
                                catalog: shelf.catalog,
                                initialArguments: shelf.arguments
                            ))
                        }
                        .accessibilityIdentifier("addon_shelf_browse_\(shelf.catalog.id)")
                    }
                    .padding(.horizontal, 60)

                    ScrollView(.horizontal) {
                        LazyHStack(spacing: 32) {
                            ForEach(shelf.items) { item in
                                AddonPosterCard(item: item) {
                                    router.push(AddonItemRoute(baseURL: shelf.baseURL, identity: item.identity))
                                }
                            }
                        }
                        .padding(.horizontal, 60)
                        .padding(.vertical, 12)
                    }
                }
                .accessibilityIdentifier("addon_shelf_\(shelf.catalog.id)")
            }
        }
    }
}

/// Browses one configured addon catalog with declared extras (search, choices, required extras) and `skip` paging.
struct AddonCatalogView: View {
    let route: AddonCatalogRoute

    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @State private var arguments: [String: HearthReadArgumentValue] = [:]
    @State private var searchQuery = ""
    @State private var items: [HearthReadCatalogItem] = []
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                header
                extrasControls
                unsupportedResourcesBanner
                if let errorMessage {
                    Text(verbatim: errorMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if isLoading && items.isEmpty {
                    ProgressView()
                        .accessibilityLabel("Loading")
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 36)], spacing: 44) {
                        ForEach(items) { item in
                            AddonPosterCard(item: item) {
                                router.push(AddonItemRoute(baseURL: route.baseURL, identity: item.identity))
                            }
                        }
                    }
                    if route.catalog.supportsPagination, !items.isEmpty {
                        Button(isLoadingMore ? "Loading…" : "Load More") {
                            Task { await loadMore() }
                        }
                        .disabled(isLoadingMore)
                        .accessibilityIdentifier("addon_catalog_load_more")
                    }
                }
            }
            .padding(60)
        }
        .task {
            arguments = route.initialArguments.isEmpty ? route.catalog.initialArguments : route.initialArguments
            if case .single(let query) = arguments["search"] { searchQuery = query }
            if !route.catalog.hasMissingRequiredExtras(in: arguments) {
                await reload()
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: route.catalog.name)
                .font(.largeTitle.weight(.bold))
            Text(verbatim: route.addon.name)
                .font(.headline)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var extrasControls: some View {
        let extras = route.catalog.filterExtras
        if !extras.isEmpty {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(extras, id: \.name) { extra in
                    if extra.name == "search" {
                        HStack(spacing: 16) {
                            TextInputRow(prompt: "Search", text: $searchQuery)
                            Button("Search") {
                                var next = arguments
                                let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                                if trimmed.isEmpty {
                                    next.removeValue(forKey: "search")
                                } else {
                                    next["search"] = .single(trimmed)
                                }
                                arguments = next
                                Task { await reload() }
                            }
                        }
                    } else if let choices = extra.choices, !choices.isEmpty {
                        extraChoiceRow(extra: extra, choices: choices)
                    }
                }
            }
        }
    }

    private func extraChoiceRow(extra: HearthReadExtra, choices: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: extra.name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                HStack(spacing: 16) {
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

    @ViewBuilder private var unsupportedResourcesBanner: some View {
        let unsupported = route.addon.unsupportedResources
        if !unsupported.isEmpty {
            let names = unsupported.map(\.name).joined(separator: ", ")
            HStack(spacing: 8) {
                Text(verbatim: names)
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
            items = try await app.addonReadCatalogs.fetchCatalog(
                route: route,
                arguments: arguments,
                context: app.addonProjectionContext(),
                http: app.http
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
            let next = try await app.addonReadCatalogs.fetchCatalog(
                route: route,
                arguments: paged,
                context: app.addonProjectionContext(),
                http: app.http
            )
            items.append(contentsOf: next)
        } catch {
            errorMessage = "The next page is unavailable."
        }
        isLoadingMore = false
    }
}

private struct AddonPosterCard: View {
    let item: HearthReadCatalogItem
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                posterArtwork
                    .frame(width: 220, height: 330)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                Text(verbatim: item.name)
                    .font(.headline)
                    .lineLimit(2)
                    .frame(width: 220, alignment: .leading)
                if let release = item.facts.releaseInfo, !release.isEmpty {
                    Text(verbatim: release)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .buttonStyle(.card)
        .accessibilityIdentifier("addon_item_\(item.identity.id)")
    }

    @ViewBuilder private var posterArtwork: some View {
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
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
