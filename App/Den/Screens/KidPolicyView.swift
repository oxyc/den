import DenKit
import DenLibraryClient
import Observation
import SwiftUI

/// A Kid's age limit and unrated-title policy, changed from the Kid's own Settings (profiles-v1 §5). Settings open
/// only with the Owner PIN (`KidSettingsGateView`), which is what authorizes this directory write.
struct KidPolicyView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale
    @State private var mutation = KidPolicyMutation()

    static let ages: [Int?] = [nil, 3, 6, 8, 10, 12, 13, 15, 16, 18]

    static func label(_ age: Int?, locale: Locale) -> String {
        AppLocalization.ageLimitLabel(maximumAge: age, locale: locale)
    }

    private var policy: ProfileContentPolicy? { app.activeProfile.contentPolicy }

    var body: some View {
        SettingsScreen("Age limit", scrollsHeader: true) {
            Form {
                if app.activeProfile.mode == .kid, let policy {
                    Section {
                        ForEach(Self.ages, id: \.self) { age in
                            SelectRow(Self.label(age, locale: locale), isSelected: policy.maximumAge == age) {
                                change(maximumAge: age, unknownRatings: policy.unknownRatings)
                            }
                            .accessibilityIdentifier("kid_age_\(age.map(String.init) ?? "none")")
                        }
                    } header: {
                        SettingsScrollingHeader("Age limit",
                            description: "Titles rated above this age are hidden on this profile, on every device.")
                    }
                    Section {
                        SelectRow("Hide unrated titles", isSelected: policy.unknownRatings == .block) {
                            change(maximumAge: policy.maximumAge, unknownRatings: .block)
                        }
                        .accessibilityIdentifier("kid_unrated_block")
                        SelectRow("Show unrated titles", isSelected: policy.unknownRatings == .allow) {
                            change(maximumAge: policy.maximumAge, unknownRatings: .allow)
                        }
                        .accessibilityIdentifier("kid_unrated_allow")
                    } footer: {
                        Text("A title with no age rating is hidden or shown by this choice.")
                    }
                    if let message = mutation.message {
                        Section { StatusRow.failure(message, id: "kid_policy_error") }
                    }
                }
            }
        }
        .disabled(mutation.saving)
        .accessibilityIdentifier("kid_policy_screen")
        .onDisappear {
            guard let operation = mutation.operation,
                  mutation.awaitingReadback,
                  app.hasKidPolicyReadback(
                      operation, outcome: .changed,
                      presentationGeneration: router.settingsPresentationGeneration,
                      maximumAge: mutation.requestedMaximumAge,
                      unknownRatings: mutation.requestedUnknownRatings
                  ) else {
                mutation.retire()
                return
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { mutation.retire() }
        }
    }

    private func change(maximumAge: Int?, unknownRatings: ProfileContentPolicy.UnknownRatings) {
        guard !mutation.saving,
              let engine = app.makeKidAdministrationCoordinator(),
              let operation = app.beginKidPolicyOperation(
                  presentationGeneration: router.settingsPresentationGeneration
              ) else {
            mutation.showUnavailable()
            return
        }
        let writer = KidPolicyWriter(controls: app.parentalControls, engine: engine)
        let rating: ProfileDirectory.UnknownRatings = unknownRatings == .block ? .block : .allow
        mutation.start(
            writer: writer,
            operation: operation,
            request: .init(profile: operation.source.profile, maximumAge: maximumAge, unknownRatings: rating),
            isCurrent: {
                app.ownsKidPolicyWrite(
                    operation, presentationGeneration: router.settingsPresentationGeneration
                )
                    && (!app.parentalControls.hasPIN || app.parentalControls.settingsUnlocked)
            },
            readback: { outcome in
                guard app.ownsKidPolicyWrite(
                    operation, presentationGeneration: router.settingsPresentationGeneration
                ), let coordinator = app.profileCoordinator else {
                    return false
                }
                await coordinator.syncPersistentState()
                return app.hasKidPolicyReadback(
                    operation, outcome: outcome,
                    presentationGeneration: router.settingsPresentationGeneration,
                    maximumAge: maximumAge, unknownRatings: rating
                )
            },
            retire: { app.retireKidPolicyOperation(operation) }
        )
    }
}

/// What writes a Kid's policy to the household directory.
protocol KidPolicyWriting: Sendable {
    func set(profile: ProfileDirectory.ProfileID, maximumAge: Int?,
             unknownRatings: ProfileDirectory.UnknownRatings,
             isAuthorized: @escaping @MainActor @Sendable () -> Bool) async throws
        -> KidProfilePolicyEngine.Outcome
}

extension KidProfilePolicyEngine: KidPolicyWriting {
    func set(profile: ProfileDirectory.ProfileID, maximumAge: Int?,
             unknownRatings: ProfileDirectory.UnknownRatings,
             isAuthorized: @escaping @MainActor @Sendable () -> Bool) async throws -> Outcome {
        try await set(
            profile: profile, maximumAge: maximumAge, unknownRatings: unknownRatings,
            expectedHouseholdGeneration: nil, isAuthorized: isAuthorized
        )
    }
}

extension KidProfileAdministrationCoordinator: KidPolicyWriting {
    func set(profile: ProfileDirectory.ProfileID, maximumAge: Int?,
             unknownRatings: ProfileDirectory.UnknownRatings,
             isAuthorized: @escaping @MainActor @Sendable () -> Bool) async throws
        -> KidProfilePolicyEngine.Outcome {
        try await setKidPolicy(
            profile: profile, maximumAge: maximumAge, unknownRatings: unknownRatings,
            isAuthorized: isAuthorized
        )
    }
}

/// The Age limit screen's write. The Owner PIN authorizes it: Settings open only after `unlockSettings`, and the write
/// itself refuses while a PIN is set and has not been entered this session.
@MainActor
struct KidPolicyWriter {
    enum WriteError: Error, Equatable { case locked, superseded }

    let controls: ParentalControls
    let engine: any KidPolicyWriting

    func set(profile: ProfileDirectory.ProfileID, maximumAge: Int?,
             unknownRatings: ProfileDirectory.UnknownRatings,
             isAuthorized: @escaping @MainActor @Sendable () -> Bool) async throws
        -> KidProfilePolicyEngine.Outcome {
        guard !controls.hasPIN || controls.settingsUnlocked else { throw WriteError.locked }
        guard isAuthorized() else { throw WriteError.superseded }
        let outcome = try await engine.set(
            profile: profile, maximumAge: maximumAge, unknownRatings: unknownRatings,
            isAuthorized: isAuthorized
        )
        guard isAuthorized() else { throw WriteError.superseded }
        return outcome
    }
}

/// Owns one Age-limit mutation from the button press through authenticated readback. `retire` changes an independent
/// generation as well as cancelling the task, so a writer that deliberately ignores cancellation still observes a
/// false authority predicate before it can enter the directory CAS.
@MainActor
@Observable
final class KidPolicyMutation {
    enum MutationError: Error { case readbackUnavailable }

    struct Request {
        let profile: ProfileDirectory.ProfileID
        let maximumAge: Int?
        let unknownRatings: ProfileDirectory.UnknownRatings
    }

    private(set) var message: String?
    private(set) var saving = false
    private(set) var awaitingReadback = false
    private(set) var operation: AppModel.KidPolicyOperationAuthority?
    var requestedMaximumAge: Int? { request?.maximumAge }
    var requestedUnknownRatings: ProfileDirectory.UnknownRatings {
        request?.unknownRatings ?? .block
    }
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var request: Request?
    @ObservationIgnored private var retireOperation: (@MainActor () -> Void)?

    func showUnavailable() {
        message = "Couldn’t reach your library. Try again."
    }

    @discardableResult
    func start(
        writer: KidPolicyWriter,
        operation: AppModel.KidPolicyOperationAuthority,
        request: Request,
        isCurrent: @escaping @MainActor @Sendable () -> Bool,
        readback: @escaping @MainActor @Sendable (KidProfilePolicyEngine.Outcome) async -> Bool,
        retire: @escaping @MainActor () -> Void = { }
    ) -> Task<Void, Never>? {
        guard !saving else { return nil }
        generation &+= 1
        let attempt = generation
        saving = true
        awaitingReadback = false
        message = nil
        self.operation = operation
        self.request = request
        retireOperation = retire
        let ownsAttempt: @MainActor @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.generation == attempt && isCurrent()
        }
        let task = Task { @MainActor [weak self] in
            do {
                let outcome = try await writer.set(
                    profile: request.profile, maximumAge: request.maximumAge,
                    unknownRatings: request.unknownRatings,
                    isAuthorized: ownsAttempt
                )
                guard ownsAttempt(), let self else { return }
                self.awaitingReadback = true
                guard await readback(outcome), self.generation == attempt else {
                    throw MutationError.readbackUnavailable
                }
            } catch {
                guard let self, self.generation == attempt else { return }
                if ownsAttempt() {
                    DenLog.shared.error(.app, "kid policy: the change couldn’t be saved: \(error)")
                    self.message = "Couldn’t save that. Check your connection and try again."
                }
            }
            guard let self, self.generation == attempt else { return }
            self.saving = false
            self.awaitingReadback = false
            self.task = nil
            self.retireOperation?()
            self.retireOperation = nil
            self.operation = nil
            self.request = nil
        }
        self.task = task
        return task
    }

    func retire() {
        generation &+= 1
        task?.cancel()
        task = nil
        saving = false
        awaitingReadback = false
        message = nil
        retireOperation?()
        retireOperation = nil
        operation = nil
        request = nil
    }
}
