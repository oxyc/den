import DenKit
import DenLibraryClient
import SwiftUI

enum MobileDetailProviderRoute {
    static func service(_ provider: WatchProvider, mediaType: MediaType) -> WatchService {
        WatchService(
            id: provider.id, name: provider.name, logoPath: provider.logoPath,
            displayPriority: 0, mediaTypes: [mediaType], variantIDs: provider.variantIDs
        )
    }
}

enum MobileDetailMetadataLocale {
    static func country(code: String, fallback: String, locale: Locale) -> String {
        locale.localizedString(forRegionCode: code) ?? fallback
    }

    static func language(code: String, fallback: String, locale: Locale) -> String {
        guard !code.isEmpty else { return fallback }
        return locale.localizedString(forLanguageCode: code) ?? fallback
    }
}

struct MobileDetailMetadataSections: View {
    let bundle: TMDBDetailBundle
    let providerPhase: MobileDetailModel.ProviderPhase
    let region: String
    let state: MobileAppState
    let library: LibraryModel
    let context: MobileContentContext
    let cardWidth: CGFloat
    let retryProviders: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if hasRichMetadata {
                VStack(alignment: .leading, spacing: 18) {
                    if !providersValue.isEmpty {
                        providers
                        Text(verbatim: MobileLocalization.string(
                            "Streaming availability supplied by JustWatch through TMDB.", locale: locale
                        ))
                            .font(.caption2).foregroundStyle(.tertiary)
                    } else if providerPhase == .failed || providerPhase == .loading {
                        providerRecovery
                    }
                    let studios = bundle.detail.productionCompanies + bundle.detail.networks
                    if !studios.isEmpty {
                        metadataRow(
                            title: "Studios & networks", values: studios,
                            icon: "building.2", identifier: "studios-networks"
                        )
                    }
                    if !bundle.detail.productionCountries.isEmpty {
                        metadataRow(
                            title: "Countries", values: localizedCountries,
                            icon: "globe", identifier: "countries"
                        )
                    }
                    if !bundle.detail.spokenLanguages.isEmpty {
                        metadataRow(
                            title: "Languages", values: localizedLanguages,
                            icon: "character.bubble", identifier: "languages"
                        )
                    }
                    if let budget = bundle.detail.budget {
                        metadataRow(
                            title: "Budget", values: [money(budget)],
                            icon: "banknote", identifier: "budget"
                        )
                    }
                    if let revenue = bundle.detail.revenue {
                        metadataRow(
                            title: "Revenue", values: [money(revenue)],
                            icon: "chart.line.uptrend.xyaxis", identifier: "revenue"
                        )
                    }
                    if !featuredCrew.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(MobileLocalization.string("Creators", locale: locale), systemImage: "person.2")
                                .font(.headline)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(featuredCrew) { person in
                                NavigationLink {
                                    MobilePersonView(
                                        personID: person.id, state: state, library: library, context: context
                                    )
                                    .mobilePresentationRoute()
                                } label: {
                                    LabeledContent(person.name, value: person.job)
                                }
                                .accessibilityHint(MobileLocalization.string(
                                    "Opens this person’s filmography", locale: locale
                                ))
                                .accessibilityIdentifier("mobile_detail_creator_\(person.id)")
                            }
                        }
                    }
                }
            }
        }
        .padding(.horizontal, horizontalSizeClass == .regular ? 28 : 16)
    }

    private func metadataRow(
        title: String, values: [String], icon: String, identifier: String
    ) -> some View {
        let uniqueValues = values.uniqued()
        return VStack(alignment: .leading, spacing: 5) {
            Label(MobileLocalization.string(title, locale: locale), systemImage: icon)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(uniqueValues.joined(separator: " • ")).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("mobile_detail_metadata_\(identifier)")
    }

    private var providers: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                MobileLocalization.format("Available in %@", locale: locale, regionName),
                systemImage: "play.tv"
            )
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("mobile_detail_metadata_providers")
            MobileInlineLinks(
                values: uniqueProviders.map {
                    MobileInlineLink(id: String($0.id), label: $0.name)
                },
                accessibilityPrefix: "mobile_detail_provider"
            ) { provider in
                selectedProvider = uniqueProviders.first { $0.id == Int(provider.id) }
            }
            .foregroundStyle(.secondary)
        }
        .navigationDestination(item: $selectedProvider) { provider in
            MobileServiceChannelView(
                service: MobileDetailProviderRoute.service(provider, mediaType: bundle.detail.mediaType),
                country: region, state: state, library: library, context: context, cardWidth: cardWidth
            )
            .mobilePresentationRoute()
        }
    }

    private var providerRecovery: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                MobileLocalization.string("Streaming availability couldn’t be verified", locale: locale),
                systemImage: "exclamationmark.triangle"
            )
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
            if providerPhase == .loading {
                ProgressView().accessibilityLabel(MobileLocalization.string("Trying again…", locale: locale))
            } else {
                Button(MobileLocalization.string("Retry", locale: locale), action: retryProviders)
                    .buttonStyle(.bordered)
            }
        }
        .accessibilityIdentifier("mobile_detail_provider_recovery")
    }

    @State private var selectedProvider: WatchProvider?

    private var providersValue: [WatchProvider] {
        guard case .ready(let providers) = providerPhase else { return [] }
        return providers
    }

    private var uniqueProviders: [WatchProvider] { providersValue.uniqued(by: \.id) }

    private var regionName: String { locale.localizedString(forRegionCode: region) ?? region }

    private var localizedCountries: [String] {
        bundle.detail.productionCountries.enumerated().map { index, fallback in
            guard bundle.detail.productionCountryCodes.indices.contains(index) else { return fallback }
            return MobileDetailMetadataLocale.country(
                code: bundle.detail.productionCountryCodes[index], fallback: fallback, locale: locale
            )
        }
    }

    private var localizedLanguages: [String] {
        bundle.detail.spokenLanguages.enumerated().map { index, fallback in
            guard bundle.detail.spokenLanguageCodes.indices.contains(index),
                  !bundle.detail.spokenLanguageCodes[index].isEmpty else { return fallback }
            return MobileDetailMetadataLocale.language(
                code: bundle.detail.spokenLanguageCodes[index], fallback: fallback, locale: locale
            )
        }
    }

    private func money(_ value: Int) -> String {
        value.formatted(.currency(code: "USD").precision(.fractionLength(0)).locale(locale))
    }

    private var hasRichMetadata: Bool {
        !providersValue.isEmpty || providerPhase == .failed || providerPhase == .loading
            || !bundle.detail.productionCompanies.isEmpty || !bundle.detail.networks.isEmpty
            || !bundle.detail.productionCountries.isEmpty || !bundle.detail.spokenLanguages.isEmpty
            || !featuredCrew.isEmpty
            || bundle.detail.budget != nil || bundle.detail.revenue != nil
    }

    private var featuredCrew: [CrewMember] {
        ([bundle.credits.director].compactMap { $0 } + bundle.detail.creators).uniqued(by: \.id)
    }
}

struct MobileReactionControl: View {
    let state: MobileAppState
    let library: LibraryModel
    let item: MediaItem
    let context: MobileContentContext
    let presentation: LibraryModel.PresentationLease
    var showsLabel = false
    @State private var current: Reaction?
    @State private var mutationOutcome: MobileTitleMutationOutcome?
    @Environment(\.locale) private var locale

    private struct Option: Identifiable {
        let reaction: Reaction
        let label: String
        let icon: String
        var id: Reaction { reaction }
    }

    private let options = [
        Option(reaction: .dislike, label: "Not for Me", icon: "hand.thumbsdown"),
        Option(reaction: .like, label: "Like", icon: "hand.thumbsup"),
        Option(reaction: .love, label: "Love", icon: "heart"),
    ]

    var body: some View {
        Menu {
            Button("No rating", systemImage: current == nil ? "checkmark" : "minus") { set(nil) }
            ForEach(options) { option in
                Button {
                    set(option.reaction)
                } label: {
                    Label(option.label, systemImage: current == option.reaction ? "checkmark" : option.icon)
                }
            }
        } label: {
            Label(current == nil ? "Rate" : currentLabel, systemImage: currentIcon)
                .labelStyle(MobileActionLabelStyle(showsTitle: showsLabel))
                .frame(minWidth: showsLabel ? 46 : 44, minHeight: showsLabel ? 46 : 44)
        }
        .buttonStyle(MobileQuietActionButtonStyle(selected: current != nil, showsLabel: showsLabel))
        .disabled(mutationOutcome?.isSaving == true || !library.permitsPresentation(presentation))
        .accessibilityLabel(current == nil ? "Rate" : "Rating: \(currentLabel)")
        .task(id: presentation) {
            guard context.isCurrent(in: state, library: library),
                  library.permitsPresentation(presentation) else { return }
            current = library.reaction(for: item.identifier)
        }
        .onChange(of: library.contentRevision) { _, _ in
            guard context.isCurrent(in: state, library: library) else { return }
            current = library.reaction(for: item.identifier)
        }
        .mobileTitleMutationAlert(mutationOutcome, locale: locale)
        .onChange(of: mutationAuthorityKey) { _, _ in retireMutation() }
        .onDisappear { retireMutation() }
    }

    private var currentLabel: String {
        options.first { $0.reaction == current }?.label ?? "Rate"
    }

    private var currentIcon: String {
        guard let icon = options.first(where: { $0.reaction == current })?.icon else { return "hand.thumbsup" }
        return "\(icon).fill"
    }

    private func set(_ reaction: Reaction?) {
        guard mutationOutcome?.isSaving != true, context.isCurrent(in: state, library: library),
              library.permitsPresentation(presentation) else { return }
        let receipt = MobileTitleMutationOutcome.acquire(&mutationOutcome)
        receipt.perform(action: .reaction, whileCurrent: {
            context.isCurrent(in: state, library: library)
                && library.permitsPresentation(presentation)
        }, operation: {
            let changed = await library.react(item, reaction, whilePresenting: presentation)
            guard context.isCurrent(in: state, library: library),
                  library.permitsPresentation(presentation) else { return false }
            current = library.reaction(for: item.identifier)
            return changed
        })
    }

    private var mutationAuthorityKey: String {
        _ = library.presentationRevision
        return "\(ObjectIdentifier(library)):\(context.authority):"
            + library.presentationAuthorityRevision(for: item.identifier)
    }

    private func retireMutation() {
        mutationOutcome?.retire()
        mutationOutcome = nil
    }
}
