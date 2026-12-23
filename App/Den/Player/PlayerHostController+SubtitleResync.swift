import Foundation

/// Owns the one expensive server alignment allowed to publish into this controller session.
extension PlayerHostController {
    /// Kept separate from `setStreams`: menu rows intentionally omit credentials and release identity,
    /// while ownership must compare the exact live source even when the visible stream list is unchanged.
    func setSubtitleResyncSource(_ source: PlayerHost.SubtitleResyncSource?) {
        guard source != subtitleResyncSource else { return }
        let offeredResyncBefore = subtitleResyncSource != nil
        cancelSubtitleResync()
        subtitleResyncSourceGeneration &+= 1
        subtitleResyncSource = source
        if (source != nil) != offeredResyncBefore {
            refreshTrackMenu()
        }
    }

    func startSubtitleResync(for sub: PlayerHost.ExternalSub) {
        guard subtitleResyncSessionIsActive, let source = subtitleResyncSource,
              let operation = onResync else { return }
        cancelSubtitleResync()
        subtitleResyncSequence &+= 1
        let request = PlayerHost.SubtitleResyncRequest(
            sessionID: subtitleResyncSessionID,
            sourceGeneration: subtitleResyncSourceGeneration,
            source: source,
            audioStreamIndex: audibleAudioStreamIndex,
            subtitle: sub,
            sequence: subtitleResyncSequence,
            contentKey: meta.contentKey
        )
        subtitleResyncRequest = request
        onResyncStarted?(request)
        subtitleResyncTask = Task { @MainActor [weak self] in
            let outcome = await operation(request)
            self?.finishSubtitleResync(outcome, request: request)
        }
    }

    var audibleAudioStreamIndex: Int? {
        selectedAudioID ?? engine.activeAudioTrackIndex
    }

    func cancelSubtitleResync() {
        subtitleResyncTask?.cancel()
        subtitleResyncTask = nil
        subtitleResyncRequest = nil
    }

    func invalidateSubtitleResyncSession() {
        subtitleResyncSessionIsActive = false
        cancelSubtitleResync()
    }

    private func finishSubtitleResync(_ outcome: PlayerHost.SubtitleResyncOutcome,
                                      request: PlayerHost.SubtitleResyncRequest) {
        guard subtitleResyncSessionIsActive,
              subtitleResyncRequest == request,
              request.sessionID == subtitleResyncSessionID,
              request.sourceGeneration == subtitleResyncSourceGeneration,
              request.source == subtitleResyncSource,
              request.audioStreamIndex == audibleAudioStreamIndex,
              subtitleChoice == .external(request.subtitle.id),
              externalSubtitles.contains(request.subtitle) else { return }
        subtitleResyncTask = nil
        subtitleResyncRequest = nil
        if case .synced(let url, _, let offset) = outcome {
            applyResyncedSidecar(.init(url: url, offset: offset), for: request.subtitle)
        }
        onResyncPublished?(request, outcome)
    }
}
