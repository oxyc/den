import AVFoundation
import DenKit
import DenLibraryClient
import Nuke
import Observation
import SwiftUI

struct MobileServiceChannelView: View {
    let service: WatchService
    let country: String
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext
    let cardWidth: CGFloat
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.mobilePresentationActivity) private var presentationActivity
    @Environment(\.locale) private var locale
    /// The result and its authorization identity are one publication. Policy/filter changes update the
    /// computed authority before replacement I/O can settle, so the old title cannot seed a new billboard.
    @State private var heroResult: MobileServiceHeroResult?
    @State private var heroRetryGeneration = 0
    @State private var mediaFilter = MobileServiceMediaFilter.all
    @State private var addonRows: [MobileServiceAddonRow] = []
    @State private var baseCategories: [DiscoveryCategory] = []
    @State private var requestGate = MobilePresentationRequestGate()
    private let images = TMDBImage()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 30) {
                header
                ForEach(filteredAddonRows) { row in
                    MobileServiceAddonRail(
                        row: row,
                        title: MobileServiceChannelPresentation.addonTitle(
                            row, type: row.mediaType, namesType: mediaFilter == .all
                        ),
                        state: state, library: library, allowsDiscovery: true,
                        context: context, cardWidth: cardWidth, country: country,
                        initialItems: visibleDiscovery(row.items)
                    )
                }
                ForEach(categories) { category in
                    MobileDiscoveryCategoryRail(
                        category: category, state: state, library: library,
                        context: context, cardWidth: cardWidth
                    )
                }
            }
            .padding(.bottom, 36)
        }
        .mobileScrollRestoration("vertical")
        .ignoresSafeArea(edges: .top)
        .background(MobileTheme.background)
        .mobileScrollNamespace("service:\(context.authority):\(service.id):\(country)")
        .task(id: MobilePresentationTaskKey(value: heroRequestKey, active: presentationActivity.allowsWork)) {
            let key = heroRequestKey
            guard requestGate.admit(lane: "hero", key: key, activity: presentationActivity) else { return }
            var completed = false
            defer { if !completed { requestGate.abandon(lane: "hero", key: key) } }
            guard await loadHero(), key == heroRequestKey else { return }
            requestGate.complete(lane: "hero", key: key)
            completed = true
        }
        .task(id: MobilePresentationTaskKey(value: addonRequestKey, active: presentationActivity.allowsWork)) {
            let key = addonRequestKey
            guard requestGate.admit(lane: "addons", key: key, activity: presentationActivity) else { return }
            var completed = false
            defer { if !completed { requestGate.abandon(lane: "addons", key: key) } }
            guard await loadAddonRows(), key == addonRequestKey else { return }
            requestGate.complete(lane: "addons", key: key)
            completed = true
        }
        .task(id: MobilePresentationTaskKey(value: categoryRequestKey, active: presentationActivity.allowsWork)) {
            let key = categoryRequestKey
            guard requestGate.admit(lane: "categories", key: key, activity: presentationActivity) else { return }
            var completed = false
            defer { if !completed { requestGate.abandon(lane: "categories", key: key) } }
            guard await loadCategories(), key == categoryRequestKey else { return }
            requestGate.complete(lane: "categories", key: key)
            completed = true
        }
        .onChange(of: presentationActivity.allowsWork) { _, active in
            if !active { suspendRequests() }
        }
        .onDisappear {
            suspendRequests()
        }
        .accessibilityIdentifier("mobile_service_channel")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            hero
            Text(verbatim: AppLocalization.justWatchCredit(
                withMovieOfTheNight: !addonRows.isEmpty, locale: locale
            ))
                .font(.caption2)
                .foregroundStyle(MobileTheme.muted)
                .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
            if service.mediaTypes.count > 1 {
                MobileValueTabs(
                    selection: $mediaFilter, values: MobileServiceMediaFilter.allCases,
                    accessibilityLabel: "Show on this service", accessibilityID: "mobile_service_filter",
                    title: \.rawValue, valueID: { $0.rawValue.lowercased() }
                )
                    .frame(maxWidth: 460)
                    .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
            }
        }
    }

    @ViewBuilder private var hero: some View {
        MobileServiceHeroAuthorityGate(authority: heroPresentationAuthority, result: heroResult) { ownedResult in
            if let items = ownedResult?.items, !items.isEmpty {
                MobileBillboard(
                    state: state, library: library, items: items,
                    allowsDiscovery: true, context: context,
                    retentionAuthority: heroPresentationAuthority
                )
                // Policy/filter replacement is an authorization boundary, not a taste refresh. Recreate the
                // billboard so its visible NavigationLink, accessibility value, trailer task and staged slides
                // retire in the same identity transaction instead of surviving until the next rotation.
                .id(heroPresentationAuthority)
                .overlay(alignment: .topLeading) { brandLockup.padding(.top, 24) }
            } else if ownedResult?.completed != true {
                MobileServiceHeroLoadingView(serviceName: service.name)
                    .overlay(alignment: .topLeading) { brandLockup.padding(.top, 24) }
            } else if let heroFailure = ownedResult?.failure {
                Button {
                    heroRetryGeneration &+= 1
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Couldn’t load featured titles", systemImage: "wifi.exclamationmark")
                            .font(.headline)
                        Text(verbatim: heroFailure.localized(locale: locale))
                            .font(.callout).foregroundStyle(.secondary)
                        Text(verbatim: MobileLocalization.string("Retry", locale: locale))
                            .font(.callout.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
                .buttonStyle(.bordered)
                .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(MobileLocalization.string("Couldn’t load featured titles", locale: locale)). "
                        + "\(heroFailure.localized(locale: locale)) "
                        + "\(MobileLocalization.string("Retry", locale: locale))."
                )
                .accessibilityIdentifier("mobile_service_hero_retry")
            } else {
                brandLockup.padding(.top, 28)
            }
        }
    }

    private var brandLockup: some View {
        HStack(spacing: 12) {
            MobileArtwork(url: images.logo(service.logoPath, .w185), title: service.name)
                .frame(width: 48, height: 48)
                .padding(8)
                .background(MobileTheme.card.opacity(0.94), in: RoundedRectangle(cornerRadius: 16))
            if horizontalSizeClass == .regular || service.logoPath == nil {
                Text(service.name)
                    .font(horizontalSizeClass == .regular ? .title.bold() : .title2.bold())
                    .lineLimit(2)
                    .shadow(color: .black.opacity(0.65), radius: 3, y: 1)
            }
        }
        .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(service.name)
        .accessibilityAddTraits(.isHeader)
    }

    private var heroRequestKey: String {
        "\(heroPresentationAuthority):retry=\(heroRetryGeneration)"
    }

    private var heroPresentationAuthority: String {
        let category = MobileServiceChannelPresentation.heroCategory(
            allCategories, filter: mediaFilter
        )
        return "\(context.authority):\(service.id):\(country):\(category?.id ?? "none"):"
            + "policy=\(discoveryPolicyKey):media=\(mediaFilter.rawValue)"
    }

    private var addonRequestKey: String {
        "\(context.authority):\(service.id):\(country):addons:policy=\(discoveryPolicyKey)"
    }

    private var discoveryPolicyKey: String {
        state.pairedLibrarySession?.playbackPreferences?.discoveryPolicyFragment ?? "default-policy"
    }

    private var categoryRequestKey: String {
        "\(context.authority):\(service.id):\(country):\(library.tasteFingerprint):"
            + "\(state.pairedLibrarySession?.playbackPreferences?.minimumReleaseYear ?? -1):"
            + service.variantIDs.sorted().map(String.init).joined(separator: ",")
    }

    private func loadHero() async -> Bool {
        let authority = heroPresentationAuthority
        guard presentationActivity.allowsWork, !Task.isCancelled,
              context.isCurrent(in: state, library: library) else { return false }
        heroResult = MobileServiceHeroResult(
            authority: authority, items: [], completed: false, failure: nil
        )
        let addonHero = currentAddonHeroItems
        if !addonHero.isEmpty {
            guard authority == heroPresentationAuthority else { return false }
            heroResult = MobileServiceHeroResult(
                authority: authority, items: Array(addonHero.prefix(12)), completed: true, failure: nil
            )
            return true
        }
        guard let category = MobileServiceChannelPresentation.heroCategory(
            allCategories, filter: mediaFilter
        ) else {
            guard authority == heroPresentationAuthority else { return false }
            heroResult = MobileServiceHeroResult(
                authority: authority, items: [], completed: true, failure: nil
            )
            return true
        }
        guard presentationActivity.allowsWork, !Task.isCancelled else { return false }
        let outcome = await state.discoveryCategory(category, page: 1)
        guard presentationActivity.allowsWork,
              context.isCurrent(in: state, library: library), !Task.isCancelled,
              authority == heroPresentationAuthority else { return false }
        return publishHero(outcome, authority: authority)
    }

    private func publishHero(_ outcome: MobileMediaPageOutcome, authority: String) -> Bool {
        guard authority == heroPresentationAuthority else { return false }
        let addonHero = currentAddonHeroItems
        var items = Array(addonHero.prefix(12))
        var failure: MobileDiscoveryFailure?
        switch outcome {
        case .cancelled:
            return false
        case .failed(let loadFailure):
            if addonHero.isEmpty {
                failure = loadFailure
            }
        case .empty:
            break
        case .data(let loaded):
            if addonHero.isEmpty {
                items = Array(visibleDiscovery(loaded).prefix(12))
            }
        }
        guard authority == heroPresentationAuthority else { return false }
        heroResult = MobileServiceHeroResult(
            authority: authority, items: items, completed: true, failure: failure
        )
        return true
    }

    private func loadAddonRows() async -> Bool {
        let key = addonRequestKey
        guard presentationActivity.allowsWork, !Task.isCancelled,
              context.isCurrent(in: state, library: library) else { return false }
        addonRows = []
        let loaded = await state.serviceAddonRows(
            serviceID: service.id, mediaTypes: service.mediaTypes, country: country
        )
        guard presentationActivity.allowsWork,
              context.isCurrent(in: state, library: library), !Task.isCancelled,
              key == addonRequestKey else { return false }
        addonRows = loaded.filter { !visibleDiscovery($0.items).isEmpty }
        let addonHero = currentAddonHeroItems
        if !addonHero.isEmpty {
            let authority = heroPresentationAuthority
            heroResult = MobileServiceHeroResult(
                authority: authority, items: Array(addonHero.prefix(12)), completed: true, failure: nil
            )
        }
        return true
    }

    private func loadCategories() async -> Bool {
        let expected = context
        let key = categoryRequestKey
        guard presentationActivity.allowsWork, !Task.isCancelled,
              expected.isCurrent(in: state, library: library) else { return false }
        let records = library.allActiveRecords
        let mediaTypes = service.mediaTypes
        let serviceID = service.id
        let variants = service.variantIDs
        let minimumYear = state.pairedLibrarySession?.playbackPreferences?.minimumReleaseYear
        let task = Task.detached(priority: .userInitiated) {
            DiscoveryCatalog.serviceCategories(
                serviceID: serviceID, mediaTypes: mediaTypes,
                currentYear: Calendar.current.component(.year, from: Date()),
                preferredGenreIDs: [
                    .movie: LibraryInsights.topGenres(records, mediaType: .movie, limit: 3),
                    .tv: LibraryInsights.topGenres(records, mediaType: .tv, limit: 3),
                ],
                minYear: minimumYear, country: country, providerIDs: variants
            )
        }
        let loaded = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled, presentationActivity.allowsWork,
              expected.isCurrent(in: state, library: library), key == categoryRequestKey else { return false }
        if loaded != baseCategories { baseCategories = loaded }
        return true
    }

    private func suspendRequests() {
        requestGate.suspend(lane: "hero", key: heroRequestKey)
        requestGate.suspend(lane: "addons", key: addonRequestKey)
        requestGate.suspend(lane: "categories", key: categoryRequestKey)
    }

    private func visibleDiscovery(_ raw: [MediaItem]) -> [MediaItem] {
        PairedPlaybackPreferences.visibleDiscovery(
            raw, preferences: state.pairedLibrarySession?.playbackPreferences, isWatched: library.isWatched
        )
    }

    private var categories: [DiscoveryCategory] {
        MobileServiceChannelPresentation.categories(
            serviceCategories(mediaTypes: Set(service.mediaTypes.filter(mediaFilter.includes))),
            replacingWith: filteredAddonRows, serviceID: service.id
        )
    }

    private var allCategories: [DiscoveryCategory] {
        baseCategories
    }

    private func serviceCategories(mediaTypes: Set<MediaType>) -> [DiscoveryCategory] {
        baseCategories.filter { mediaTypes.contains($0.mediaType) }
    }

    private var filteredAddonRows: [MobileServiceAddonRow] {
        addonRows.filter { mediaFilter.includes($0.mediaType) }
    }

    private var currentAddonHeroItems: [MediaItem] {
        MobileServiceChannelPresentation.heroAddonItems(
            addonRows, filter: mediaFilter, admit: visibleDiscovery
        )
    }
}
