import DenKit
import Foundation

/// Owns one Settings credential screen's validation task. Cancellation is only a request: an HTTP client can
/// still return a response after cancellation, so every model must use the lease again at its commit boundary.
@MainActor
final class ValidatedKeySaveOwner {
    enum Credential: Equatable, Sendable {
        case tmdb
        case omdb
        case contentWarnings
    }

    @MainActor
    final class Lease {
        private weak var owner: ValidatedKeySaveOwner?
        private weak var app: AppModel?
        private weak var profile: ProfileSession?
        private let generation: UInt64
        private let runtimeAuthorityID: String
        private let credential: Credential
        private let fieldValue: String

        fileprivate init(owner: ValidatedKeySaveOwner, generation: UInt64, app: AppModel,
                         credential: Credential, fieldValue: String) {
            self.owner = owner
            self.app = app
            profile = app.activeProfile
            self.generation = generation
            runtimeAuthorityID = app.activeProfile.runtimeAuthorityID
            self.credential = credential
            self.fieldValue = fieldValue
        }

        /// Includes presentation, attempt, exact profile/runtime, credential kind and captured field identity.
        func isCurrent(fieldValue: String, credential: Credential) -> Bool {
            guard let owner, let app, let profile else { return false }
            return owner.isPresented
                && owner.generation == generation
                && owner.credential == credential
                && owner.fieldValue == fieldValue
                && self.credential == credential
                && self.fieldValue == fieldValue
                && app.activeProfile === profile
                && profile.mode == .owner
                && profile.runtimeAuthorityID == runtimeAuthorityID
                && !Task.isCancelled
        }
    }

    private(set) var isPresented = false
    private var generation: UInt64 = 0
    private var credential: Credential?
    private var fieldValue: String?
    private var task: Task<Void, Never>?

    func present() {
        invalidate()
        isPresented = true
    }

    @discardableResult
    func start(app: AppModel, credential: Credential, fieldValue: String,
               operation: @escaping @MainActor (Lease) async -> Void) -> Task<Void, Never>? {
        retireAttempt()
        guard isPresented, app.activeProfile.mode == .owner else { return nil }
        let expected = generation
        self.credential = credential
        self.fieldValue = fieldValue
        let lease = Lease(owner: self, generation: expected, app: app,
                          credential: credential, fieldValue: fieldValue)
        let started = Task { @MainActor [weak self] in
            await operation(lease)
            guard let self, self.generation == expected else { return }
            self.task = nil
        }
        task = started
        return started
    }

    /// Retires a save when its input changes while keeping this presentation available for a fresh attempt.
    func inputChanged() {
        retireAttempt()
    }

    /// Retires work owned by the replaced profile runtime without dismissing a route that is still mounted.
    /// A replacement Owner can therefore start a new attempt immediately; `invalidate` remains departure-only.
    func runtimeChanged() {
        retireAttempt()
    }

    /// Synchronously retires this exact presentation before its view or Owner authority can disappear.
    func invalidate() {
        retireAttempt()
        isPresented = false
    }

    private func retireAttempt() {
        generation &+= 1
        task?.cancel()
        task = nil
        credential = nil
        fieldValue = nil
    }
}
