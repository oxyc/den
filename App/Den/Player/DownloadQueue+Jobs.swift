import DenKit
import Foundation

extension DownloadQueue {
    enum DurableRefresh: Equatable { case active, updateRequired, unavailable }

    func startJobObservation() {
        guard jobs != nil, jobObserver == nil else { return }
        jobObserver = Task { [weak self] in
            while let self, !Task.isCancelled {
                let result = await self.refreshDurableJobs()
                if result == .updateRequired { return }
                do {
                    try await Task.sleep(for: result == .active ? .seconds(5) : .seconds(30))
                } catch { return }
            }
        }
    }

    func receiveJobsUpdateRequired(_ minimum: Int?) {
        jobsUpdateRequired = minimum ?? HearthJobsClient.nativeGeneration + 1
    }

    @discardableResult
    func refreshDurableJobs() async -> DurableRefresh {
        guard let jobs else { return .unavailable }
        do {
            let snapshot = try await jobs.read(manifests: jobManifests(), locale: jobLocale())
            reconcile(snapshot.downloads)
            return .active
        } catch HearthJobsClient.Failure.updateRequired(let minimum) {
            receiveJobsUpdateRequired(minimum)
            return .updateRequired
        } catch {
            return .unavailable
        }
    }

    func startDurable(_ identifier: MediaIdentifier, season: Int? = nil, episode: Int? = nil,
                      canApply: @MainActor () -> Bool = { true }) async -> State {
        guard let request = Self.durableTarget(identifier, season: season, episode: episode) else {
            return .notStarted
        }
        return await startDurableTarget(request, canApply: canApply)
    }

    private static func durableTarget(_ identifier: MediaIdentifier, season: Int?, episode: Int?)
        -> HearthJobsClient.TargetRequest? {
        if identifier.mediaType == .movie, season == nil, episode == nil { return .film(identifier) }
        guard identifier.mediaType == .tv, let season, let episode else { return nil }
        return .episode(identifier, season: season, episode: episode)
    }

    func startDurableSeason(_ identifier: MediaIdentifier, season: Int,
                            canApply: @MainActor () -> Bool = { true }) async -> State {
        await startDurableTarget(.season(identifier, season: season), canApply: canApply)
    }

    private func startDurableTarget(_ request: HearthJobsClient.TargetRequest,
                                    canApply: @MainActor () -> Bool) async -> State {
        guard canApply() else { return .notStarted }
        let refresh = await refreshDurableJobs()
        guard canApply() else { return .notStarted }
        if refresh == .updateRequired { return .notStarted }
        guard refresh == .active, let jobs else { return .unreachable }
        do {
            let manifests = jobManifests(), locale = jobLocale()
            let resolution = try await jobs.resolve(request, manifests: manifests, locale: locale)
            guard canApply() else { return .notStarted }
            _ = try await jobs.start(resolution, manifests: manifests, locale: locale)
            let snapshot = try await jobs.read(manifests: manifests, locale: locale)
            guard canApply() else { return .notStarted }
            reconcile(snapshot.downloads)
            return .starting
        } catch HearthJobsClient.Failure.updateRequired(let minimum) {
            receiveJobsUpdateRequired(minimum)
            return .notStarted
        } catch {
            return .unreachable
        }
    }

    func retryDurable(_ id: String) async {
        guard jobsUpdateRequired == nil, let jobs,
              let download = durableDownloads.first(where: { $0.referenceId == id }), download.canRetry else { return }
        do {
            let manifests = jobManifests(), locale = jobLocale()
            _ = try await jobs.retry(download, manifests: manifests, locale: locale)
            reconcile(try await jobs.read(manifests: manifests, locale: locale).downloads)
        } catch HearthJobsClient.Failure.updateRequired(let minimum) {
            receiveJobsUpdateRequired(minimum)
        } catch {}
    }

    func cancelDurable(_ id: String, wholeRequest: Bool = false) async {
        guard jobsUpdateRequired == nil, let jobs,
              let download = durableDownloads.first(where: { $0.referenceId == id }), download.canCancel else { return }
        do {
            let manifests = jobManifests(), locale = jobLocale()
            _ = try await jobs.cancel(
                download, wholeRequest: wholeRequest, manifests: manifests, locale: locale
            )
            reconcile(try await jobs.read(manifests: manifests, locale: locale).downloads)
        } catch HearthJobsClient.Failure.updateRequired(let minimum) {
            receiveJobsUpdateRequired(minimum)
        } catch {}
    }

    private func reconcile(_ downloads: [HearthJobsClient.Download]) {
        let hadBaseline = hasReconciledDurableSnapshot
        let previous = Dictionary(
            durableDownloads.map { ($0.referenceId, $0.state) },
            uniquingKeysWith: { first, _ in first }
        )
        hasReconciledDurableSnapshot = true
        durableDownloads = downloads
        entries = downloads.map(Self.entry)
        statuses = Dictionary(
            downloads.map { ($0.referenceId, Self.status($0)) },
            uniquingKeysWith: { first, _ in first }
        )
        if hadBaseline {
            let landed = entries.filter { entry in
                guard let state = downloads.first(where: { $0.referenceId == entry.id })?.state else { return false }
                return state == .completed && previous[entry.id] != .completed
            }
            if !landed.isEmpty { announcement = Self.landedNotice(landed) }
        }
    }

    private static func entry(_ download: HearthJobsClient.Download) -> Entry {
        let media = download.mediaIdentifier
        return Entry(
            id: download.referenceId,
            mediaType: media?.mediaType.rawValue ?? (download.content.type == "movie" ? "movie" : "tv"),
            mediaID: media?.id.rawValue ?? 0,
            season: download.season,
            episode: download.episode,
            title: download.name,
            sizeBytes: download.totalBytes.flatMap(Int.init(exactly:)),
            queuedAt: download.requestedAt,
            wanted: download.state == .wanted,
            jobRequestID: download.requestId,
            jobReferenceID: download.referenceId,
            jobID: download.jobId,
            jobActions: download.actions,
            jobRequestKind: download.requestKind,
            jobArtworkURL: ["poster", "background", "banner"]
                .compactMap { download.artwork[$0] }.compactMap(URL.init(string:)).first
        )
    }

    private static func status(_ download: HearthJobsClient.Download) -> Status {
        let state: State = switch download.state {
        case .queued: .starting
        case .wanted: .noWorkingRelease
        case .active: .fetching
        case .failed: .failed
        case .completed: .ready
        case .cancelled: .cancelled
        }
        return Status(
            state: state,
            progress: download.progress,
            completedBytes: download.completedBytes,
            totalBytes: download.totalBytes,
            checkedAt: Date()
        )
    }
}
