import DenKit
import Foundation

/// Keeps re-sync presentation live without giving localization changes any media-operation authority.
extension PlayerModel {
    /// User-triggered A/V re-sync through the real backend. Rapid repeats supersede earlier results, while a
    /// source replacement or player exit changes `generation`; neither stale operation may publish feedback.
    func resyncAudioVideo(locale: Locale) async {
        guard !isStopped, let backend else { return }
        manualResyncSequence &+= 1
        let sequence = manualResyncSequence
        let sourceGeneration = generation
        let backendID = ObjectIdentifier(backend)
        resyncLocale = locale
        manualResyncInFlight = true
        canRetryResync = false
        errorMessage = nil
        showResyncNotice(.audioVideoProgress, locale: locale)

        let outcome = await backend.resync()
        guard !isStopped, generation == sourceGeneration, self.backend.map(ObjectIdentifier.init) == backendID,
              manualResyncSequence == sequence else { return }
        manualResyncInFlight = false
        switch outcome {
        case .succeeded:
            canRetryResync = false
            errorMessage = nil
            showResyncNotice(.audioVideoSucceeded, locale: resyncLocale)
        case .cancelled:
            clearResyncNotice()
        case .failed(let terminal):
            if terminal {
                presentResyncFailure()
            } else {
                showResyncNotice(.audioVideoTransientFailure, locale: resyncLocale)
            }
        }
    }

    /// Idempotent because the watchdog can observe Aether's terminal state before the throwing call returns.
    func presentResyncFailure() {
        clearResyncNotice()
        canRetryResync = true
        errorMessage = PlayerResyncLocalization.text(
            "Couldn’t re-sync audio & video. Retry, or pick another source.", locale: resyncLocale
        )
        FailureAudit.report(operation: .playback, kind: .other,
                            generation: UInt32(clamping: generation),
                            errorClass: .mediaError, module: .player)
    }

    func showResyncNotice(_ notice: PlayerResyncNotice, locale: Locale) {
        resyncLocale = locale
        resyncNotice = notice
        toastMessage = notice.message(locale: locale)
        toastGeneration += 1
        let gen = toastGeneration
        Task {
            try? await Task.sleep(for: .seconds(5))
            if toastGeneration == gen { clearResyncNotice() }
        }
    }

    func clearResyncNotice() {
        resyncNotice = nil
        toastMessage = nil
    }

    /// Re-render only presentation state: request, timing, cancellation and source authority are untouched.
    func refreshResyncLocalization(locale: Locale) {
        resyncLocale = locale
        if let resyncNotice { toastMessage = resyncNotice.message(locale: locale) }
        if canRetryResync {
            errorMessage = PlayerResyncLocalization.text(
                "Couldn’t re-sync audio & video. Retry, or pick another source.", locale: locale
            )
        }
    }
}
