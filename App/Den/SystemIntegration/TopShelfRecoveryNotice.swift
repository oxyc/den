import SwiftUI

@MainActor
enum TopShelfRecoveryAnnouncement {
    enum Transition: Hashable { case clearing, clearFailed, retrying, publishFailed }

    /// SwiftUI cancels the old `.task(id:)` when the notice changes, but cancellation can arrive after its yield.
    /// Re-read the visible transition before posting so a superseded failure is never announced over current UI.
    static func postIfCurrent(
        _ transition: Transition?, message: String?,
        settle: () async -> Void = { await Task.yield() },
        current: () -> Transition?,
        post: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    ) async {
        guard let transition, let message else { return }
        await settle()
        guard !Task.isCancelled, current() == transition else { return }
        post(message)
    }
}

/// Durable revocation remains explicit while it is pending and offers recovery if storage rejects it.
struct TopShelfRecoveryNotice: View {
    private let store = TopShelfSnapshotStore.shared
    var bottomClearance: CGFloat = 40

    var body: some View {
        notice
            .task(id: announcementTransition) {
                let transition = announcementTransition
                let message = announcementMessage
                // One task per visible state transition: repeated write failures while a retry cycle is already
                // visible neither steal focus nor announce again. Yield so VoiceOver sees the new focusable notice.
                await TopShelfRecoveryAnnouncement.postIfCurrent(
                    transition, message: message,
                    current: { announcementTransition }
                )
            }
    }

    @ViewBuilder
    private var notice: some View {
        switch store.invalidationState {
        case .ready:
            publicationNotice
        case .pending:
            VStack(spacing: 12) {
                ProgressView()
                    .accessibilityLabel("Clearing Home screen titles…")
                Text("Clearing Home screen titles…")
                    .font(.headline)
                Text("Previous titles may remain briefly. New Home screen publication is paused until clearing finishes.")
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(.bottom, bottomClearance)
            .accessibilityIdentifier("top_shelf_clear_pending")
        case .failed:
            VStack(spacing: 12) {
                Text("Home screen titles could not be cleared")
                    .font(.headline)
                Text("Previous titles may still appear on the Apple TV Home screen. Try again to clear them.")
                Button("Try Again") { TopShelfSnapshotStore.shared.clear() }
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(.bottom, bottomClearance)
            .accessibilityIdentifier("top_shelf_clear_retry")
        }
    }

    private var announcementTransition: TopShelfRecoveryAnnouncement.Transition? {
        switch store.invalidationState {
        case .pending: .clearing
        case .failed: .clearFailed
        case .ready:
            switch store.publicationState {
            case .ready: nil
            case .retrying: .retrying
            case .failed: .publishFailed
            }
        }
    }

    private var announcementMessage: String? {
        switch announcementTransition {
        case .clearing: String(localized: "Clearing Home screen titles…")
        case .clearFailed: String(localized: "Home screen titles could not be cleared")
        case .retrying: String(localized: "Home screen titles couldn’t be updated") + ". "
            + String(localized: "Den will keep trying. You can try again now.")
        case .publishFailed: String(localized: "Home screen titles couldn’t be updated") + ". "
            + String(localized: "Previous titles may still appear on the Apple TV Home screen. Try again to update them.")
        case nil: nil
        }
    }

    @ViewBuilder
    private var publicationNotice: some View {
        switch store.publicationState {
        case .ready:
            EmptyView()
        case .retrying:
            VStack(spacing: 12) {
                ProgressView()
                    .accessibilityLabel("Updating Home screen titles…")
                Text("Home screen titles couldn’t be updated")
                    .font(.headline)
                Text("Den will keep trying. You can try again now.")
                Button("Try Again") { store.retryPublication() }
            }
            .recoveryNoticeStyle(identifier: "top_shelf_publish_retrying", bottomClearance: bottomClearance)
        case .failed:
            VStack(spacing: 12) {
                Text("Home screen titles couldn’t be updated")
                    .font(.headline)
                Text("Previous titles may still appear on the Apple TV Home screen. Try again to update them.")
                Button("Try Again") { store.retryPublication() }
            }
            .recoveryNoticeStyle(identifier: "top_shelf_publish_retry", bottomClearance: bottomClearance)
        }
    }
}

private extension View {
    func recoveryNoticeStyle(identifier: String, bottomClearance: CGFloat) -> some View {
        padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding(.bottom, bottomClearance)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier(identifier)
    }
}
