import DenKit
import Foundation

extension PairedLibrarySession {
    public enum DurableDownloadResult: Equatable, Sendable {
        case queued
        case changed
        case updateRequired(minimum: Int?)
        case unavailable
    }

    private enum JobsOperation<Value: Sendable>: Sendable {
        case value(Value)
        case failure(HearthJobsClient.Failure)
    }

    /// Reads Hearth directly rather than asking the library-v4 queue to poll providers. A legacy 404 leaves the old
    /// queue authoritative. Once an active marker has been observed, an outage retains the last durable projection
    /// and never falls back to a second scheduler.
    @discardableResult
    public func refreshDurableDownloads(from expectedLibrary: LibraryModel,
                                        locale: Locale = .current) async -> DurableDownloadResult {
        guard status == .ready, library === expectedLibrary else { return .unavailable }
        guard activeProfile?.role != .visitor else {
            jobDownloads = []
            return .unavailable
        }
        let authority = settingsAuthorityIdentity
        let fenced = { [self] in
            self.status == .ready && self.settingsAuthorityIdentity == authority && self.library === expectedLibrary
                && self.activeProfile?.role != .visitor
        }
        let answer = await performAcrossInFlightSync(while: fenced) { [hearthJobs] manifests in
            do {
                return JobsOperation.value(try await hearthJobs.read(
                    manifests: manifests, locale: locale.identifier
                ))
            } catch let failure as HearthJobsClient.Failure {
                return JobsOperation<HearthJobsClient.Snapshot>.failure(failure)
            } catch {
                return JobsOperation<HearthJobsClient.Snapshot>.failure(.unavailable)
            }
        }
        guard fenced(), let answer else { return .unavailable }
        return publishRefresh(answer, in: expectedLibrary)
    }

    private func publishRefresh(_ answer: JobsOperation<HearthJobsClient.Snapshot>,
                                in expectedLibrary: LibraryModel) -> DurableDownloadResult {
        switch answer {
        case .value(let snapshot):
            jobDownloads = filterDurableDownloads(snapshot.downloads, in: expectedLibrary)
            return .changed
        case .failure(.updateRequired(let minimum)):
            receiveJobsUpdateRequired(minimum)
            return .updateRequired(minimum: minimum)
        case .failure(.legacy), .failure(.cutoverInProgress),
             .failure(.unavailable), .failure(.refused), .failure(.invalidResponse):
            return .unavailable
        }
    }

    func scheduleDurableDownloadsRefresh(for expectedLibrary: LibraryModel) {
        durableDownloadsRefreshTask?.cancel()
        guard activeProfile?.role != .visitor else {
            durableDownloadsRefreshTask = nil
            return
        }
        durableDownloadsRefreshTask = Task { @MainActor [weak self, weak expectedLibrary] in
            guard let self, let expectedLibrary, self.status == .ready, self.library === expectedLibrary else { return }
            _ = await self.refreshDurableDownloads(from: expectedLibrary)
        }
    }

    public func startDurableDownload(_ item: MediaItem, episode: EpisodeCoord?,
                                     from expectedLibrary: LibraryModel,
                                     locale: Locale = .current) async -> DurableDownloadResult {
        let request: HearthJobsClient.TargetRequest
        switch (item.mediaType, episode) {
        case (.movie, nil): request = .film(item.identifier)
        case (.tv, .some(let coordinate)):
            request = .episode(item.identifier, season: coordinate.season, episode: coordinate.episode)
        default: return .unavailable
        }
        return await startDurable(request, authorizing: item.identifier,
                                  from: expectedLibrary, locale: locale)
    }

    public func startDurableSeason(_ item: MediaItem, season: Int,
                                   from expectedLibrary: LibraryModel,
                                   locale: Locale = .current) async -> DurableDownloadResult {
        guard item.mediaType == .tv, season >= 0 else { return .unavailable }
        return await startDurable(.season(item.identifier, season: season), authorizing: item.identifier,
                                  from: expectedLibrary, locale: locale)
    }

    private func startDurable(_ request: HearthJobsClient.TargetRequest, authorizing identifier: MediaIdentifier,
                              from expectedLibrary: LibraryModel, locale: Locale) async -> DurableDownloadResult {
        guard activeProfile?.role != .visitor else { return .unavailable }
        if case .updateRequired(let minimum) = await refreshDurableDownloads(from: expectedLibrary, locale: locale) {
            return .updateRequired(minimum: minimum)
        }
        let result: JobsOperation<HearthJobsClient.Snapshot>? = await withApprovedPlaybackAddons(
            for: identifier, from: expectedLibrary
        ) { [hearthJobs] manifests, _ in
            do {
                let resolution = try await hearthJobs.resolve(
                    request, manifests: manifests, locale: locale.identifier
                )
                _ = try await hearthJobs.start(resolution, manifests: manifests, locale: locale.identifier)
                return .value(try await hearthJobs.read(manifests: manifests, locale: locale.identifier))
            } catch let failure as HearthJobsClient.Failure {
                return .failure(failure)
            } catch {
                return .failure(.unavailable)
            }
        }
        return publish(result, in: expectedLibrary)
    }

    public func retryDurableDownload(_ download: HearthJobsClient.Download,
                                     from expectedLibrary: LibraryModel,
                                     locale: Locale = .current) async -> DurableDownloadResult {
        await mutateDurable(download, from: expectedLibrary, locale: locale) { client, manifests, locale in
            _ = try await client.retry(download, manifests: manifests, locale: locale)
        }
    }

    public func cancelDurableDownload(_ download: HearthJobsClient.Download, wholeRequest: Bool = false,
                                      from expectedLibrary: LibraryModel,
                                      locale: Locale = .current) async -> DurableDownloadResult {
        await mutateDurable(download, from: expectedLibrary, locale: locale) { client, manifests, locale in
            _ = try await client.cancel(
                download, wholeRequest: wholeRequest, manifests: manifests, locale: locale
            )
        }
    }

    private func mutateDurable(
        _ download: HearthJobsClient.Download, from expectedLibrary: LibraryModel, locale: Locale,
        mutation: @escaping @Sendable (HearthJobsClient, [URL], String) async throws -> Void
    ) async -> DurableDownloadResult {
        guard status == .ready, library === expectedLibrary,
              activeProfile?.role != .visitor else { return .unavailable }
        if activeProfile?.role == .kid {
            guard let id = download.mediaIdentifier, expectedLibrary.permitsPresentation(id) else {
                return .unavailable
            }
        }
        let authority = settingsAuthorityIdentity
        let fenced = { [self] in
            self.status == .ready && self.settingsAuthorityIdentity == authority && self.library === expectedLibrary
                && self.activeProfile?.role != .visitor
        }
        let answer = await performAcrossInFlightSync(while: fenced) { [hearthJobs] manifests in
            do {
                try await mutation(hearthJobs, manifests, locale.identifier)
                return JobsOperation.value(try await hearthJobs.read(
                    manifests: manifests, locale: locale.identifier
                ))
            } catch let failure as HearthJobsClient.Failure {
                return JobsOperation<HearthJobsClient.Snapshot>.failure(failure)
            } catch {
                return JobsOperation<HearthJobsClient.Snapshot>.failure(.unavailable)
            }
        }
        guard fenced() else { return .unavailable }
        return publish(answer, in: expectedLibrary)
    }

    private func publish(_ operation: JobsOperation<HearthJobsClient.Snapshot>?,
                         in expectedLibrary: LibraryModel) -> DurableDownloadResult {
        guard let operation else { return .unavailable }
        switch operation {
        case .value(let snapshot):
            jobDownloads = filterDurableDownloads(snapshot.downloads, in: expectedLibrary)
            return .changed
        case .failure(.updateRequired(let minimum)):
            receiveJobsUpdateRequired(minimum)
            return .updateRequired(minimum: minimum)
        case .failure:
            return .unavailable
        }
    }

    private func filterDurableDownloads(
        _ downloads: [HearthJobsClient.Download], in library: LibraryModel
    ) -> [HearthJobsClient.Download] {
        guard activeProfile?.role != .visitor else { return [] }
        let allowUnmapped = activeProfile?.role != .kid
        return downloads.filter { download in
            guard let identifier = download.mediaIdentifier else { return allowUnmapped }
            return library.permitsPresentation(identifier)
        }
    }
}
