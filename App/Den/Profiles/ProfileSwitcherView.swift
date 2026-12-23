import DenKit
import Observation
import SwiftUI

/// The on-demand profile surface. Selecting a profile is the whole setup; leaving a restricted profile reveals the
/// existing household PIN inline instead of introducing a launch picker or a stay-duration flow.
struct ProfileSwitcherView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.locale) private var locale
    @State private var ownerPIN = ""
    @State private var unlockTarget: ProfileMode?
    @State private var unlockKidID: ProfileDirectory.ProfileID?
    @State private var message: String?
    @State private var pinFocusRequest = 0
    @State private var switching = false

    var body: some View {
        SettingsScreen("Profiles", description: "This Apple TV opens in the last profile used.") {
            Form {
                Section {
                    HStack(spacing: 28) {
                        if let coordinator = app.profileCoordinator, coordinator.usesPersistentDirectory {
                            ForEach(coordinator.persistentChoices) { choice in
                                ProfileChoiceCard(
                                    name: choice.name,
                                    detail: choice.mode == .owner ? "Household" : "Kid",
                                    symbol: choice.mode == .owner
                                        ? "person.crop.circle" : "figure.2.and.child.holdinghands",
                                    selected: app.activeProfile.identity.rawValue == choice.id.rawValue
                                ) {
                                    requestPersistent(choice)
                                }
                                .disabled(switching)
                                .accessibilityIdentifier("profile_\(choice.mode.rawValue)_\(choice.id.rawValue)")
                            }
                        } else {
                            ProfileChoiceCard(name: "Owner", detail: "Household", symbol: "person.crop.circle",
                                              selected: app.activeProfile.mode == .owner) {
                                requestOwner()
                            }
                            .accessibilityIdentifier("profile_owner")

                            if app.profileCoordinator?.offersKid == true {
                                ProfileChoiceCard(
                                    name: "Kid", detail: "Preview", symbol: "figure.2.and.child.holdinghands",
                                    selected: app.activeProfile.mode == .kid
                                ) {
                                    requestKid()
                                }
                                .accessibilityIdentifier("profile_kid")
                            }
                        }

                        ProfileChoiceCard(name: "Visitor", detail: "Local only",
                                          symbol: "person.crop.circle.badge.clock",
                                          selected: app.activeProfile.mode == .visitor) {
                            requestVisitor()
                        }
                        .disabled(switching)
                        .accessibilityIdentifier("profile_visitor")
                    }
                } footer: {
                    Text("Visitor uses the Owner content policy. Its watch activity stays on this Apple TV and is "
                         + "erased when you switch back to Owner.")
                }

                if let unlockTarget {
                    Section {
                        ProfilePINInput(text: $ownerPIN, focusRequest: pinFocusRequest, onComplete: unlock)
                            .accessibilityIdentifier("profile_owner_pin")
                        PrimaryActionButton(title: AppLocalization.format(
                            "Switch to %@", locale: locale, arguments: [profileName(unlockTarget)]
                        )) { unlock() }
                            .disabled(ownerPIN.isEmpty)
                            .accessibilityIdentifier("profile_owner_unlock")
                    } footer: {
                        Text("The current restricted profile stays active until the Owner PIN is entered.")
                    }
                }

                if let message {
                    Section { StatusRow.failure(message, id: "profile_switch_error") }
                }
            }
        }
        .accessibilityIdentifier("profile_switcher")
    }

    private func requestVisitor() {
        guard let coordinator = app.profileCoordinator else { return }
        message = nil
        perform(target: .visitor) {
            await coordinator.activateVisitor(beforeActivation: router.prepareForProfileSwitch)
        }
    }

    private func requestKid() {
        guard let coordinator = app.profileCoordinator else { return }
        message = nil
        perform(target: .kid) {
            await coordinator.activateKid(beforeActivation: router.prepareForProfileSwitch)
        }
    }

    private func requestPersistent(_ choice: ProfileCoordinator.PersistentChoice) {
        guard let coordinator = app.profileCoordinator else { return }
        message = nil
        if choice.mode == .owner {
            requestOwner()
        } else {
            perform(target: .kid, kidID: choice.id) {
                await coordinator.activateKid(choice.id, beforeActivation: router.prepareForProfileSwitch)
            }
        }
    }

    private func perform(target: ProfileMode, kidID: ProfileDirectory.ProfileID? = nil,
                         transition: @escaping @MainActor () async -> ProfileCoordinator.Transition) {
        guard !switching else { return }
        switching = true
        Task {
            let result = await transition()
            switching = false
            handle(result, target: target, kidID: kidID)
        }
    }

    private func handle(_ transition: ProfileCoordinator.Transition, target: ProfileMode,
                        kidID: ProfileDirectory.ProfileID? = nil) {
        switch transition {
        case .activated:
            unlockTarget = nil
            unlockKidID = nil
            ownerPIN = ""
            router.completeProfileSwitch()
        case .storageFailed:
            message = app.activeProfile.mode == .visitor
                ? "Couldn’t finish switching. Visitor is still active; try again."
                : "This profile’s storage couldn’t be opened. Try again."
        case .pinRequired:
            unlockTarget = target
            unlockKidID = kidID
        case .incorrectPIN:
            message = "Wrong PIN."
            ownerPIN = ""
            pinFocusRequest += 1
        case .alreadyActive:
            router.resetForProfileSwitch()
        case .disabled:
            message = "That profile is no longer available."
        }
    }

    private func requestOwner() {
        guard let coordinator = app.profileCoordinator else { return }
        if coordinator.usesPersistentDirectory {
            let owner = coordinator.persistentChoices.first { $0.mode == .owner }
            guard app.activeProfile.identity.rawValue != owner?.id.rawValue || !coordinator.runtimeReady else { return }
        } else {
            guard app.activeProfile.mode != .owner else { return }
        }
        message = nil
        guard coordinator.ownerPINRequired else {
            unlockOwner()
            return
        }
        unlockTarget = .owner
    }

    private func unlockOwner() {
        unlockTarget = .owner
        unlock()
    }

    private func unlock() {
        guard let coordinator = app.profileCoordinator else { return }
        guard let target = unlockTarget else { return }
        guard !switching else { return }
        message = nil
        let pin = ownerPIN
        perform(target: target) {
            switch target {
            case .owner:
                await coordinator.activateOwner(pin: pin, beforeActivation: router.prepareForProfileSwitch)
            case .visitor:
                await coordinator.activateVisitor(pin: pin, beforeActivation: router.prepareForProfileSwitch)
            case .kid:
                await coordinator.activateKid(unlockKidID, pin: pin,
                                              beforeActivation: router.prepareForProfileSwitch)
            }
        }
    }

    private func profileName(_ mode: ProfileMode) -> String {
        let defaultKey = switch mode {
        case .owner: "Owner"
        case .kid: "Kid"
        case .visitor: "Visitor"
        }
        return AppLocalization.profileName("", defaultKey: defaultKey, locale: locale)
    }
}

private struct ProfileChoiceCard: View {
    let name: String
    let detail: String
    let symbol: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 14) {
                Image(systemName: symbol)
                    .font(.system(size: 52, weight: .medium))
                    .frame(height: 58)
                Text(name).font(.headline)
                Text(selected ? "Active" : detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 145)
            .padding(.horizontal, 20)
        }
        .buttonStyle(.bordered)
        .tint(selected ? .accentColor : nil)
        .accessibilityLabel(name)
        .accessibilityValue(selected ? "Active" : detail)
    }
}

/// A TV PIN is entered from across the room, so its state needs more presence than a generic settings text row.
/// The transparent native SecureField remains the focus/keyboard surface; the overlay presents exactly four masked
/// slots without exposing digits or replacing the system input experience.
struct ProfilePINInput: View {
    @Binding var text: String
    let focusRequest: Int
    let onComplete: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Owner PIN")
                .font(.headline)
            SecureField("Owner PIN", text: $text)
                .keyboardType(.numberPad)
                .focused($isFocused)
                .foregroundStyle(.clear)
                .tint(.clear)
                .frame(maxWidth: 440, minHeight: 88)
                .background(Color(white: 0.17), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay {
                    HStack(spacing: 22) {
                        ForEach(0..<4, id: \.self) { index in
                            ZStack {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(.secondary, lineWidth: 2)
                                    .frame(width: 64, height: 64)
                                if index < text.count {
                                    Circle().fill(.primary).frame(width: 18, height: 18)
                                }
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }
                .accessibilityLabel("Owner PIN")
                .accessibilityValue("\(text.count) of 4 digits entered")
                .onChange(of: text) { oldValue, value in
                    let digits = value.filter { $0.isASCII && $0.isNumber }
                    let normalized = String(digits.prefix(4))
                    guard normalized == value else {
                        text = normalized
                        return
                    }
                    if oldValue.count < 4, normalized.count == 4 {
                        onComplete()
                    }
                }
        }
        .listRowBackground(Color.clear)
        .settingsRowInset()
        .onAppear { isFocused = true }
        .onChange(of: focusRequest) { _, _ in isFocused = true }
    }
}

/// A corrupt marker or a Visitor namespace that cannot open never falls through to Owner content. This exceptional
/// recovery screen is the only launch-time prompt, and it uses the same PIN as the normal Visitor → Owner switch.
struct ProfileOwnerUnlockView: View {
    @Environment(AppModel.self) private var app
    @State private var pin = ""
    @State private var error: String?
    @State private var pinFocusRequest = 0
    @State private var opening = false

    var body: some View {
        SettingsScreen("Unlock Owner", description: "This Apple TV’s saved profile could not be opened.") {
            Form {
                Section {
                    if app.profileCoordinator?.ownerPINRequired == true {
                        ProfilePINInput(text: $pin, focusRequest: pinFocusRequest, onComplete: unlock)
                            .accessibilityIdentifier("profile_recovery_pin")
                    }
                    PrimaryActionButton(title: "Open Owner") { unlock() }
                        .disabled(opening || (app.profileCoordinator?.ownerPINRequired == true && pin.isEmpty))
                        .accessibilityIdentifier("profile_recovery_unlock")
                    if let error { StatusRow.failure(error, id: "profile_recovery_error") }
                } footer: {
                    Text("Owner content stays hidden until the PIN is entered.")
                }
            }
        }
        .accessibilityIdentifier("profile_recovery")
    }

    private func unlock() {
        guard let coordinator = app.profileCoordinator, !opening else { return }
        opening = true
        let enteredPIN = pin
        Task {
            let result = await coordinator.activateOwner(pin: enteredPIN)
            opening = false
            handle(result)
        }
    }

    private func handle(_ transition: ProfileCoordinator.Transition) {
        switch transition {
        case .activated, .alreadyActive:
            error = nil
            pin = ""
        case .storageFailed:
            error = "Owner storage couldn’t be opened. Try again."
            pinFocusRequest += 1
        case .incorrectPIN:
            error = "Wrong PIN."
            pin = ""
            pinFocusRequest += 1
        case .pinRequired:
            error = "Enter the Owner PIN."
        case .disabled:
            break
        }
    }
}

@MainActor
@Observable
private final class TVStartupLogoAnimation {
    static let shared = TVStartupLogoAnimation()

    var innerGlowRevealed = false
    var outerGlowRevealed = false
    private var started = false
    private var continuation: Task<Void, Never>?

    func start(reduceMotion: Bool) {
        guard !started else { return }
        started = true
        if reduceMotion {
            innerGlowRevealed = true
            outerGlowRevealed = true
            return
        }
        withAnimation(.easeOut(duration: 0.45)) { innerGlowRevealed = true }
        continuation = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled, let self else { return }
            withAnimation(.easeOut(duration: 0.55)) { self.outerGlowRevealed = true }
        }
    }
}

struct ProfileOpeningView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var logoAnimation = TVStartupLogoAnimation.shared

    var body: some View {
        Color.denPageBackground(oled: false)
            .ignoresSafeArea()
            .overlay {
                startupLogo(width: 720)
            }
            .onAppear { logoAnimation.start(reduceMotion: reduceMotion) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Den is opening")
            .accessibilityIdentifier("profile_opening")
    }

    private func startupLogo(width: CGFloat) -> some View {
        let height = width * 0.6
        return ZStack {
            Image("DenLogoHalo")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .opacity(reduceMotion || logoAnimation.outerGlowRevealed ? 1 : 0)
            Image("DenLogoGlow")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .opacity(reduceMotion || logoAnimation.innerGlowRevealed ? 1 : 0)
            Image("DenLogo")
                .resizable()
                .interpolation(.high)
                .scaledToFit()
        }
        .frame(width: width, height: height)
        .accessibilityHidden(true)
    }
}
