import AetherEngine
import AVFoundation
import Combine
import UIKit

/// AVPlayerViewController does not identify the player in its delegate callbacks. Keep their documented order here
/// so a callback already in flight cannot mutate or recover a replacement player.
struct DenNativePictureInPictureAuthority {
    struct Receipt: Hashable {
        let generation: UInt64
        let attempt: UInt64
        let playerID: ObjectIdentifier
    }

    private(set) var generation: UInt64 = 0
    private(set) var playerID: ObjectIdentifier?
    private(set) var failure: Receipt?
    private var attemptGeneration: UInt64 = 0
    private var attempts: [Receipt] = []
    private var active: Receipt?
    private var retiredStops: [Receipt] = []

    var isEngaged: Bool {
        active.map(isCurrent) == true || attempts.contains(where: isCurrent)
    }

    mutating func replacePlayer(_ player: AnyObject?) -> Receipt? {
        let nextID = player.map { ObjectIdentifier($0) }
        guard nextID != playerID else { return nil }
        let retired = failure
        if let active {
            retiredStops.append(active)
        }
        generation &+= 1
        playerID = nextID
        failure = nil
        active = nil
        return retired
    }

    @discardableResult
    mutating func willStart(player: AnyObject?) -> Receipt? {
        guard let player, ObjectIdentifier(player) == playerID else { return nil }
        attemptGeneration &+= 1
        let receipt = Receipt(
            generation: generation, attempt: attemptGeneration, playerID: ObjectIdentifier(player)
        )
        attempts.append(receipt)
        failure = nil
        return receipt
    }

    @discardableResult
    mutating func didStart() -> Bool {
        guard !attempts.isEmpty else { return false }
        let receipt = attempts.removeFirst()
        guard isCurrent(receipt) else {
            retiredStops.append(receipt)
            return false
        }
        active = receipt
        return true
    }

    mutating func didStop() -> Bool {
        if !retiredStops.isEmpty {
            retiredStops.removeFirst()
            return false
        }
        guard let active, isCurrent(active) else { return false }
        self.active = nil
        failure = nil
        return true
    }

    mutating func failedToStart() -> Receipt? {
        guard !attempts.isEmpty else { return nil }
        let receipt = attempts.removeFirst()
        guard isCurrent(receipt) else { return nil }
        failure = receipt
        return receipt
    }

    mutating func consumeFailure(_ receipt: Receipt) -> Bool {
        guard failure == receipt, isCurrent(receipt) else { return false }
        failure = nil
        return true
    }

    private func isCurrent(_ receipt: Receipt) -> Bool {
        receipt.generation == generation && receipt.playerID == playerID
    }
}

enum DenPiPFailureNoticeAuthority: Equatable {
    case software(ownerID: ObjectIdentifier, generation: UInt64)
    case native(DenNativePictureInPictureAuthority.Receipt)
}

/// Presentation can arrive while SwiftUI has removed the host from a window. The receipt stays pending until the
/// same controller is attached again, and an alert action can consume only the receipt it rendered.
struct DenPiPFailureNoticeState {
    private(set) var pending: DenPiPFailureNoticeAuthority?
    private(set) var presented: DenPiPFailureNoticeAuthority?

    mutating func publish(_ authority: DenPiPFailureNoticeAuthority) {
        pending = authority
        presented = nil
    }

    mutating func nextPresentation(isAttached: Bool) -> DenPiPFailureNoticeAuthority? {
        guard isAttached, presented == nil, let pending else { return nil }
        presented = pending
        return pending
    }

    @discardableResult
    mutating func consume(_ authority: DenPiPFailureNoticeAuthority) -> Bool {
        guard pending == authority else { return false }
        pending = nil
        presented = nil
        return true
    }
}

struct DenPiPFailureNotice {
    let authority: DenPiPFailureNoticeAuthority
    let retry: () -> Void
    let dismiss: () -> Void
}

extension PlayerHostController {
    /// AVKit owns native-route PiP on tvOS; the shared owner publishes only the software route here.
    func observeSystemPlayback() {
        systemPlaybackOwner.$isPictureInPictureAvailable
            .removeDuplicates()
            .sink { [weak self] _ in self?.refreshTrackMenu() }
            .store(in: &subscriptions)
        systemPlaybackOwner.$isPictureInPictureActive
            .removeDuplicates()
            .sink { [weak self] active in self?.onPictureInPictureChange?(active) }
            .store(in: &subscriptions)
        systemPlaybackOwner.$pictureInPictureFailure
            .removeDuplicates()
            .sink { [weak self, weak owner = systemPlaybackOwner] failure in
                guard let self, let owner, self.systemPlaybackOwner === owner else { return }
                guard let failure else {
                    self.retireSoftwarePictureInPictureFailureNotice(ownerID: ObjectIdentifier(owner))
                    return
                }
                let authority = DenPiPFailureNoticeAuthority.software(
                    ownerID: ObjectIdentifier(owner), generation: failure.generation
                )
                self.publishPictureInPictureFailureNotice(
                    authority: authority,
                    retry: { [weak owner] in owner?.retryPictureInPicture() },
                    dismiss: { [weak owner] in owner?.dismissPictureInPictureFailure() }
                )
            }
            .store(in: &subscriptions)
    }

    func publishPictureInPictureFailureNotice(
        authority: DenPiPFailureNoticeAuthority,
        retry: @escaping () -> Void,
        dismiss: @escaping () -> Void = {}
    ) {
        if pictureInPictureFailureNoticeState.pending != authority {
            dismissPictureInPictureFailureAlert()
        }
        pictureInPictureFailureNotice = .init(authority: authority, retry: retry, dismiss: dismiss)
        pictureInPictureFailureNoticeState.publish(authority)
        presentPendingPictureInPictureFailureNotice()
    }

    func presentPendingPictureInPictureFailureNotice() {
        guard pictureInPictureFailureAlert == nil,
              let authority = pictureInPictureFailureNoticeState.nextPresentation(
                isAttached: viewIfLoaded?.window != nil
              ),
              let notice = pictureInPictureFailureNotice,
              notice.authority == authority else { return }
        let alert = UIAlertController(
            title: String(localized: "Picture in Picture couldn’t start"),
            message: String(localized: "Try again, or keep watching in Den."),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: String(localized: "Retry"), style: .default) { [weak self] _ in
            self?.performPictureInPictureFailureAction(authority: authority, retry: true)
        })
        alert.addAction(UIAlertAction(title: String(localized: "Dismiss"), style: .cancel) { [weak self] _ in
            self?.performPictureInPictureFailureAction(authority: authority, retry: false)
        })
        pictureInPictureFailureAlert = alert
        present(alert, animated: true)
    }

    func retirePictureInPictureFailureNotice(_ authority: DenPiPFailureNoticeAuthority) {
        guard pictureInPictureFailureNoticeState.consume(authority) else { return }
        pictureInPictureFailureNotice = nil
        dismissPictureInPictureFailureAlert()
    }

    private func performPictureInPictureFailureAction(
        authority: DenPiPFailureNoticeAuthority,
        retry: Bool
    ) {
        guard pictureInPictureFailureNoticeState.consume(authority),
              let notice = pictureInPictureFailureNotice,
              notice.authority == authority else { return }
        pictureInPictureFailureNotice = nil
        pictureInPictureFailureAlert = nil
        if retry {
            notice.retry()
        } else {
            notice.dismiss()
        }
    }

    private func retireSoftwarePictureInPictureFailureNotice(ownerID: ObjectIdentifier) {
        guard let pending = pictureInPictureFailureNoticeState.pending,
              case .software(let pendingOwnerID, _) = pending,
              pendingOwnerID == ownerID else { return }
        if let authority = pictureInPictureFailureNoticeState.pending {
            retirePictureInPictureFailureNotice(authority)
        }
    }

    private func dismissPictureInPictureFailureAlert() {
        guard let alert = pictureInPictureFailureAlert else { return }
        pictureInPictureFailureAlert = nil
        alert.dismiss(animated: false)
    }

    func replaceNativePictureInPicturePlayer(_ player: AVPlayer?) {
        let nextID = player.map { ObjectIdentifier($0) }
        guard nativePictureInPictureAuthority.playerID != nextID else { return }
        let wasEngaged = nativePictureInPictureAuthority.isEngaged
        let retired = nativePictureInPictureAuthority.replacePlayer(player)
        if let retired {
            retirePictureInPictureFailureNotice(.native(retired))
        }
        guard wasEngaged, engine.pictureInPictureActive,
              !systemPlaybackOwner.isPictureInPictureActive else { return }
        engine.pictureInPictureActive = false
        systemPlaybackOwner.setNativePictureInPictureActive(false)
        onPictureInPictureChange?(false)
    }

    func beginNativePictureInPicture(player: AVPlayer) -> Bool {
        if let retired = nativePictureInPictureAuthority.failure {
            retirePictureInPictureFailureNotice(.native(retired))
        }
        return nativePictureInPictureAuthority.willStart(player: player) != nil
    }

    func subtitleSystemPlaybackLimit(embedded: [TrackInfo], external: [PlayerHost.ExternalSub]) -> UIMenu? {
        let policy = DenSystemPlaybackSubtitleLimits(
            hasExternalSidecar: !external.isEmpty,
            hasBitmap: embedded.contains(where: Self.isBitmapSubtitle),
            subtitleChangedAfterLoad: subtitleSelectionChangedAfterLoad && {
                if case .embedded = subtitleChoice { return true }
                return false
            }()
        )
        var limits: [UIMenuElement] = []
        if policy.externalSidecarStaysInApp {
            limits.append(UIAction(
                title: String(localized: "External subtitles stay in Den during native Picture in Picture."),
                image: UIImage(systemName: "captions.bubble.fill"),
                attributes: .disabled
            ) { _ in })
        }
        if policy.recordedBitmapUsesNativeText && policy.liveBitmapStaysInApp {
            limits.append(UIAction(
                title: String(localized: "Native Picture in Picture converts recorded bitmap subtitles to text; live bitmap subtitles stay in Den."),
                image: UIImage(systemName: "captions.bubble.fill"),
                attributes: .disabled
            ) { _ in })
        }
        if policy.laterSubtitleSelectionMayStayInApp {
            limits.append(UIAction(
                title: PlayerResyncLocalization.text(
                    "A subtitle changed during playback may stay in Den until the next playback.", locale: locale
                ),
                image: UIImage(systemName: "captions.bubble.fill"),
                attributes: .disabled
            ) { _ in })
        }
        guard !limits.isEmpty else { return nil }
        return UIMenu(title: "", options: .displayInline, children: limits)
    }
}
