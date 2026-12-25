import DenKit
import DenLibraryClient
import Foundation
import Observation

/// One freshly authorized title display. The lease is checked synchronously during every retained-view render and
/// action, so a policy change hides the old title before the async replacement lookup has a chance to begin.
struct MobileDetailPresentation: Equatable {
    let item: MediaItem
    let lease: LibraryModel.PresentationLease

    @MainActor
    init?(item: MediaItem, library: LibraryModel) {
        guard let lease = library.presentationLease(for: item.identifier) else { return nil }
        self.item = item
        self.lease = lease
    }

    @MainActor
    func current(in library: LibraryModel) -> Bool {
        library.permitsPresentation(lease)
    }
}

@MainActor
@Observable
final class MobileDetailModel {
    enum Phase {
        case idle
        case loading
        case loaded(TMDBDetailBundle)
        case restricted
        case failed
    }

    enum ProviderPhase: Equatable {
        case idle
        case loading
        case ready([WatchProvider])
        case failed
    }

    private(set) var phase: Phase = .idle
    private(set) var providerPhase = ProviderPhase.idle
    private(set) var optionalMetadata = MobileDetailOptionalSnapshot(ratings: nil, warnings: [], maturity: [])
    var ratings: Ratings? { optionalMetadata.ratings }
    var warnings: [ContentWarning] { optionalMetadata.warnings }
    var maturityRatings: [AtlasMaturityRating] { optionalMetadata.maturity }
    var maturityFailed: Bool { optionalMetadata.maturityFailed }
    private(set) var maturityBusy = false
    private var generation: UInt64 = 0
    private var providerGeneration: UInt64 = 0
    private var loadedIdentifier: MediaIdentifier?
    private var loadedClient: ObjectIdentifier?
    private var loadedAuthority: String?
    @ObservationIgnored private var enrichmentTask: Task<(Ratings?, [ContentWarning]), Never>?
    @ObservationIgnored private var maturityTask: Task<MaturityResult, Never>?
    @ObservationIgnored private var settledTask: Task<Void, Never>?
    @ObservationIgnored private var providerTask: Task<Void, Never>?

    private struct EnrichmentRequest {
        let bundle: TMDBDetailBundle
        let identifier: MediaIdentifier
        let expected: UInt64
        let state: MobileAppState
        let library: LibraryModel
        let authority: String
    }

    // swiftlint:disable cyclomatic_complexity function_body_length
    /// `refreshing` is a pull-to-refresh: the loaded title stays on screen while the bundle and its optional
    /// metadata are fetched again past the retained copies, and a failed refresh leaves what is shown as it was.
    func load(client: TMDBClient, identifier: MediaIdentifier, allowsDiscovery: Bool,
              state: MobileAppState? = nil, library: LibraryModel? = nil,
              region: String? = nil,
              retentionAuthority: String = "default",
              refreshing: Bool = false,
              allowsPublication: @escaping @MainActor () -> Bool = { true }) async {
        cancelTasksAndAdvance()
        let expected = generation
        guard allowsPublication(), allowsDiscovery else {
            clearOptionalMetadata()
            providerPhase = .idle
            switch phase { case .restricted: break; default: phase = .restricted }
            return
        }
        let clientIdentity = ObjectIdentifier(client)
        let isLoaded: Bool
        if case .loaded = phase { isLoaded = true } else { isLoaded = false }
        let keepsContent = refreshing && isLoaded && loadedIdentifier == identifier
            && loadedClient == clientIdentity && loadedAuthority == retentionAuthority
        if !refreshing, loadedIdentifier == identifier, loadedClient == clientIdentity,
           loadedAuthority == retentionAuthority, case .loaded(let bundle) = phase {
            if providerPhase == .idle {
                providerPhase = bundle.watchProvidersResolved ? .ready(bundle.detail.watchProviders) : .failed
            }
            if let state, let library {
                let request = EnrichmentRequest(
                    bundle: bundle, identifier: identifier, expected: expected,
                    state: state, library: library, authority: retentionAuthority)
                await restoreOrStartOptionalEnrichments(request, allowsPublication: allowsPublication)
            }
            return
        }
        if !keepsContent {
            providerPhase = .idle
            clearOptionalMetadata()
            if case .loading = phase {} else { phase = .loading }
        }
        let primary = Perf.begin("mobile detail primary")
        do {
            let bundle = try await MobileDetailRetention.shared.bundle(
                for: identifier, client: client, authority: retentionAuthority, region: region,
                lifetime: refreshing ? 0 : 60
            )
            guard generation == expected, !Task.isCancelled, allowsPublication() else {
                Perf.discard(primary)
                return
            }
            phase = .loaded(bundle)
            providerPhase = bundle.watchProvidersResolved ? .ready(bundle.detail.watchProviders) : .failed
            loadedIdentifier = identifier
            loadedClient = clientIdentity
            loadedAuthority = retentionAuthority
            finishPrimary(primary)
            guard let state, let library else { return }
            let request = EnrichmentRequest(
                bundle: bundle, identifier: identifier, expected: expected,
                state: state, library: library, authority: retentionAuthority)
            await restoreOrStartOptionalEnrichments(
                request, bypassingRetention: refreshing, allowsPublication: allowsPublication)
        } catch is CancellationError {
            Perf.discard(primary)
            // Navigation and profile changes own cancellation.
        } catch {
            Perf.discard(primary)
            guard generation == expected, !Task.isCancelled, allowsPublication(), !keepsContent else { return }
            switch phase { case .failed: break; default: phase = .failed }
        }
    }

    // swiftlint:enable cyclomatic_complexity function_body_length

    private func finishPrimary(_ span: Perf.Span) {
        _ = Perf.end(span, "primary content")
        ScreenMetrics.completeTransition(for: .title, detail: "primary content")
    }

    func invalidate() {
        cancelTasksAndAdvance()
        providerPhase = .idle
    }

    private func cancelTasksAndAdvance() {
        enrichmentTask?.cancel()
        maturityTask?.cancel()
        settledTask?.cancel()
        providerTask?.cancel()
        providerTask = nil
        maturityBusy = false
        generation &+= 1
        providerGeneration &+= 1
    }

    func loadedBundle(identifier: MediaIdentifier, authority: String) -> TMDBDetailBundle? {
        guard loadedIdentifier == identifier, loadedAuthority == authority,
              case .loaded(let bundle) = phase else { return nil }
        return bundle
    }

    func presentationPhase(identifier: MediaIdentifier, authority: String) -> Phase {
        if case .loaded = phase,
           loadedIdentifier != identifier || loadedAuthority != authority { return .idle }
        return phase
    }

    private func clearOptionalMetadata() {
        let empty = MobileDetailOptionalSnapshot(ratings: nil, warnings: [], maturity: [])
        if optionalMetadata != empty { optionalMetadata = empty }
    }

    private func restoreOrStartOptionalEnrichments(
        _ request: EnrichmentRequest,
        bypassingRetention: Bool = false,
        allowsPublication: @escaping @MainActor () -> Bool
    ) async {
        guard allowsPublication(), !Task.isCancelled else { return }
        let cacheKey = "\(request.authority):\(request.identifier.mediaType.rawValue):"
            + "\(request.identifier.id.rawValue)"
        if !bypassingRetention, let cached = await MobileDetailOptionalRetention.shared.value(for: cacheKey) {
            guard allowsPublication(), !Task.isCancelled else { return }
            if optionalMetadata != cached { optionalMetadata = cached }
            return
        }
        enrichmentTask?.cancel()
        maturityTask?.cancel()
        settledTask?.cancel()
        let settled = Perf.begin("mobile detail enrichments")
        enrichmentTask = makeEnrichmentTask(request, allowsPublication: allowsPublication)
        maturityTask = makeMaturityTask(request, allowsPublication: allowsPublication)
        let enrichmentTask = enrichmentTask
        let maturityTask = maturityTask
        settledTask = Task { [weak self] in
            let enrichment = await enrichmentTask?.value ?? (nil, [])
            let maturity = await maturityTask?.value ?? MaturityResult(ratings: [], failed: false)
            guard let self, generation == request.expected,
                  !Task.isCancelled, allowsPublication() else {
                Perf.discard(settled)
                return
            }
            let next = MobileDetailOptionalSnapshot(
                ratings: enrichment.0, warnings: enrichment.1, maturity: maturity.ratings,
                maturityFailed: maturity.failed
            )
            if optionalMetadata != next { optionalMetadata = next }
            if !next.maturityFailed {
                await MobileDetailOptionalRetention.shared.set(next, for: cacheKey)
            }
            _ = Perf.end(settled, "optional content settled")
        }
    }

    private func makeEnrichmentTask(
        _ request: EnrichmentRequest,
        allowsPublication: @escaping @MainActor () -> Bool
    ) -> Task<(Ratings?, [ContentWarning]), Never> {
        Task {
            guard allowsPublication(), !Task.isCancelled,
                  let imdb = request.bundle.externalIDs.imdb else { return (nil, []) }
            let enrichment = await request.state.detailEnrichment(for: imdb, library: request.library)
            guard allowsPublication(), !Task.isCancelled else { return (nil, []) }
            let selected = Set(
                request.state.pairedLibrarySession?.playbackPreferences?.shownWarningCategories ?? []
            )
            let warnings = enrichment.warnings?.confirmed(categories: selected.isEmpty ? nil : selected) ?? []
            return (enrichment.ratings, warnings)
        }
    }

    private func makeMaturityTask(
        _ request: EnrichmentRequest,
        allowsPublication: @escaping @MainActor () -> Bool
    ) -> Task<MaturityResult, Never> {
        Task {
            guard allowsPublication(), !Task.isCancelled else { return MaturityResult(ratings: [], failed: false) }
            let answer = await request.state.detailMaturity(for: request.identifier)
            guard allowsPublication(), !Task.isCancelled else { return MaturityResult(ratings: [], failed: false) }
            switch answer {
            case .absent: return MaturityResult(ratings: [], failed: false)
            case .failed: return MaturityResult(ratings: [], failed: true)
            case .available(let evidence):
                return MaturityResult(ratings: MaturityProvenance.presented(evidence), failed: false)
            }
        }
    }

    struct MaturityResult: Sendable {
        let ratings: [AtlasMaturityRating]
        let failed: Bool
    }

    /// Ask the classification lookup again after a failure, leaving ratings and warnings as they are. Duplicate
    /// activations coalesce; a replaced generation (title, profile or region change) publishes nothing.
    func retryMaturity(
        state: MobileAppState, identifier: MediaIdentifier, authority: String,
        allowsPublication: @escaping @MainActor () -> Bool = { true }
    ) async {
        guard optionalMetadata.maturityFailed, !maturityBusy, loadedIdentifier == identifier,
              loadedAuthority == authority, allowsPublication() else { return }
        let expected = generation
        maturityBusy = true
        defer { if generation == expected { maturityBusy = false } }
        let answer = await state.detailMaturity(for: identifier)
        guard generation == expected, !Task.isCancelled, allowsPublication() else { return }
        let ratings: [AtlasMaturityRating]
        switch answer {
        case .failed: return
        case .absent: ratings = []
        case .available(let evidence): ratings = MaturityProvenance.presented(evidence)
        }
        let current = optionalMetadata
        let next = MobileDetailOptionalSnapshot(ratings: current.ratings, warnings: current.warnings,
                                                maturity: ratings)
        optionalMetadata = next
        let cacheKey = "\(authority):\(identifier.mediaType.rawValue):\(identifier.id.rawValue)"
        await MobileDetailOptionalRetention.shared.set(next, for: cacheKey)
    }
}

extension MobileDetailModel {
    func retryProviders(
        client: TMDBClient, identifier: MediaIdentifier, region: String, authority: String,
        allowsPublication: @escaping @MainActor () -> Bool = { true }
    ) {
        guard loadedIdentifier == identifier, loadedClient == ObjectIdentifier(client),
              loadedAuthority == authority, allowsPublication() else { return }
        providerTask?.cancel()
        providerGeneration &+= 1
        let expected = providerGeneration
        providerPhase = .loading
        providerTask = Task { [weak self] in
            do {
                let providers = try await client.watchProviders(identifier, region: region)
                guard let self, self.providerGeneration == expected, self.loadedIdentifier == identifier,
                      self.loadedClient == ObjectIdentifier(client), self.loadedAuthority == authority,
                      !Task.isCancelled, allowsPublication() else { return }
                let retained = await MobileDetailRetention.shared.replaceProviders(
                    providers, for: identifier, client: client, authority: authority, region: region
                )
                guard self.providerGeneration == expected, self.loadedIdentifier == identifier,
                      self.loadedClient == ObjectIdentifier(client), self.loadedAuthority == authority,
                      !Task.isCancelled, allowsPublication() else { return }
                if let retained { self.phase = .loaded(retained) }
                self.providerPhase = .ready(providers)
                self.providerTask = nil
            } catch is CancellationError {
                // Authority retirement owns the visible state; a replacement retry owns the next generation.
                guard let self, self.providerGeneration == expected,
                      self.loadedIdentifier == identifier, self.loadedAuthority == authority,
                      allowsPublication() else { return }
                self.providerPhase = .failed
                self.providerTask = nil
            } catch {
                guard let self, self.providerGeneration == expected, self.loadedIdentifier == identifier,
                      self.loadedClient == ObjectIdentifier(client), self.loadedAuthority == authority,
                      !Task.isCancelled, allowsPublication() else { return }
                self.providerPhase = .failed
                self.providerTask = nil
            }
        }
    }

    func waitForProviderRetry() async { await providerTask?.value }
}
