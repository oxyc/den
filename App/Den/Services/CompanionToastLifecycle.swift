import SwiftUI

/// Owns one visible companion toast from its accessible announcement through expiry. Kept outside the
/// view so cancellation and replacement races exercise the same callback the production `.task(id:)` uses.
@MainActor
enum CompanionToastLifecycle {
    static func present(
        _ confirmation: CompanionInbox.Confirmation,
        in inbox: CompanionInbox,
        settle: () async -> Void = { await Task.yield() },
        sleep: () async throws -> Void = { try await Task.sleep(for: .seconds(3)) },
        post: (String) -> Void = { AccessibilityNotification.Announcement($0).post() }
    ) async {
        // Let SwiftUI install the new accessibility element before announcing it. A replacement can land
        // during that yield, so recheck both task cancellation and presentation ownership before speaking.
        await settle()
        guard !Task.isCancelled, inbox.confirmation?.id == confirmation.id else { return }
        post(confirmation.message)

        do {
            try await sleep()
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        inbox.clearConfirmation(ownedBy: confirmation.id)
    }
}
