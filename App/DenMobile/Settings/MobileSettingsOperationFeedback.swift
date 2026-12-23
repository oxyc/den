import DenKit
import DenLibraryClient
import Observation
import SwiftUI

/// Owns feedback for user-initiated Settings writes without becoming an authority for the setting itself.
/// Tickets are scoped to one presentation and profile. A completion from an older request, profile, or screen
/// therefore cannot replace feedback for what the person is looking at now.
@MainActor @Observable
final class MobileSettingsOperationFeedback {
    struct Scope: Equatable {
        let library: ObjectIdentifier
        let authority: String
    }

    struct Ticket: Equatable {
        fileprivate let operation: String
        fileprivate let scope: Scope
        fileprivate let presentation: UInt64
        fileprivate let request: UInt64
    }

    struct Failure {
        let operation: String
        let message: String
        fileprivate let retry: () -> Void
    }

    private(set) var failure: Failure?
    private var scope: Scope?
    private var presentation: UInt64 = 0
    private var requests: [String: UInt64] = [:]
    private var retries: [String: (request: UInt64, action: () -> Void)] = [:]

    @discardableResult
    func activate(_ scope: Scope) -> UInt64 {
        guard self.scope != scope else { return presentation }
        presentation &+= 1
        self.scope = scope
        requests.removeAll(keepingCapacity: true)
        retries.removeAll(keepingCapacity: true)
        failure = nil
        return presentation
    }

    @discardableResult
    func present(_ scope: Scope) -> UInt64 {
        presentation &+= 1
        self.scope = scope
        requests.removeAll(keepingCapacity: true)
        retries.removeAll(keepingCapacity: true)
        failure = nil
        return presentation
    }

    func deactivate() {
        presentation &+= 1
        scope = nil
        requests.removeAll(keepingCapacity: true)
        retries.removeAll(keepingCapacity: true)
        failure = nil
    }

    func deactivate(presentation expected: UInt64) {
        guard presentation == expected else { return }
        deactivate()
    }

    func begin(operation: String, scope: Scope, retry: @escaping () -> Void) -> Ticket {
        activate(scope)
        let request = requests[operation, default: 0] &+ 1
        requests[operation] = request
        retries[operation] = (request, retry)
        if failure?.operation == operation { failure = nil }
        return Ticket(operation: operation, scope: scope, presentation: presentation, request: request)
    }

    func finish(_ ticket: Ticket, saved: Bool, currentScope: Scope?, message: String,
                retry: @escaping () -> Void) {
        guard currentScope == ticket.scope, scope == ticket.scope, presentation == ticket.presentation,
              requests[ticket.operation] == ticket.request else { return }
        if saved {
            retries[ticket.operation] = nil
            if failure?.operation == ticket.operation { failure = nil }
        } else {
            let exactRetry = retries[ticket.operation]
                .flatMap { $0.request == ticket.request ? $0.action : nil } ?? retry
            failure = Failure(operation: ticket.operation, message: message, retry: exactRetry)
        }
    }

    func retry() {
        guard let failure, scope != nil else { return }
        self.failure = nil
        failure.retry()
    }
}

extension MobileSettingsOperationFeedback {
    static func scope(session: PairedLibrarySession, library: LibraryModel) -> Scope? {
        guard session.playbackPreferences != nil, let authority = session.settingsAuthorityIdentity else { return nil }
        return Scope(library: ObjectIdentifier(library), authority: authority)
    }

    @discardableResult
    func activate(session: PairedLibrarySession, library: LibraryModel) -> UInt64? {
        guard let scope = Self.scope(session: session, library: library) else { deactivate(); return nil }
        return activate(scope)
    }

    @discardableResult
    func present(session: PairedLibrarySession, library: LibraryModel) -> UInt64? {
        guard let scope = Self.scope(session: session, library: library) else { deactivate(); return nil }
        return present(scope)
    }

    func beginPreference(_ operation: String, session: PairedLibrarySession, library: LibraryModel,
                         retry: @escaping () -> Void) -> Ticket? {
        guard let scope = Self.scope(session: session, library: library) else { return nil }
        return begin(operation: operation, scope: scope, retry: retry)
    }

    func finishPreference(_ ticket: Ticket?, saved: Bool, session: PairedLibrarySession,
                          library: LibraryModel, retry: @escaping () -> Void) {
        guard let ticket else { return }
        finish(
            ticket, saved: saved, currentScope: Self.scope(session: session, library: library),
            message: "Couldn’t save this change. Your current setting is still shown.", retry: retry
        )
    }
}

struct MobileSettingsFailureSection: View {
    let feedback: MobileSettingsOperationFeedback

    var body: some View {
        if let failure = feedback.failure {
            Section { MobileSettingsFailureContent(feedback: feedback, failure: failure) }
        }
    }
}

struct MobileSettingsFailureBanner: View {
    let feedback: MobileSettingsOperationFeedback

    var body: some View {
        if let failure = feedback.failure {
            MobileSettingsFailureContent(feedback: feedback, failure: failure)
                .padding(.horizontal)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(.regularMaterial)
        }
    }
}

private struct MobileSettingsFailureContent: View {
    let feedback: MobileSettingsOperationFeedback
    let failure: MobileSettingsOperationFeedback.Failure
    @Environment(\.locale) private var locale

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(verbatim: MobileLocalization.string(failure.message, locale: locale))
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
            }
            .foregroundStyle(.red)
            .accessibilityIdentifier("mobile_settings_failure")
            .task(id: failure.message) {
                AccessibilityNotification.Announcement(
                    MobileLocalization.string(failure.message, locale: locale)
                ).post()
            }
            Button("Retry") { feedback.retry() }
                .accessibilityHint(MobileLocalization.string("Tries the same change again.", locale: locale))
                .accessibilityIdentifier("mobile_settings_retry")
        }
    }
}

extension View {
    func mobileSettingsFeedbackLifecycle(_ feedback: MobileSettingsOperationFeedback,
                                         session: PairedLibrarySession, library: LibraryModel) -> some View {
        modifier(MobileSettingsFeedbackLifecycle(
            feedback: feedback, session: session, library: library
        ))
    }
}

private struct MobileSettingsFeedbackLifecycle: ViewModifier {
    let feedback: MobileSettingsOperationFeedback
    let session: PairedLibrarySession
    let library: LibraryModel
    @State private var presentation: UInt64?

    func body(content: Content) -> some View {
        content
            .onAppear { presentation = feedback.present(session: session, library: library) }
            .onDisappear {
                if let presentation { feedback.deactivate(presentation: presentation) }
            }
            .onChange(of: session.settingsAuthorityIdentity) { _, _ in
                presentation = feedback.activate(session: session, library: library)
            }
    }
}
