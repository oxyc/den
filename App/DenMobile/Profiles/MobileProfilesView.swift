import DenKit
import DenLibraryClient
import SwiftUI

struct MobileProfilesView: View {
    let session: PairedLibrarySession
    @Environment(\.locale) private var locale

    var body: some View {
        List {
            Section("Kids") {
                ForEach(session.profileChoices.filter { $0.role == .kid }) { kid in
                    NavigationLink {
                        MobileKidPolicyEditor(session: session, profileID: kid.id)
                    } label: {
                        LabeledContent {
                            Text(MobileProfileCopy.policyLabel(kid.policy, locale: locale))
                        } label: {
                            Label(profileName(kid), systemImage: "figure.and.child.holdinghands")
                        }
                    }
                    .accessibilityIdentifier("mobile_kid_profile_\(kid.id.rawValue)")
                }
                NavigationLink {
                    MobileCreateKidView(session: session)
                } label: {
                    Label("Add a Kid", systemImage: "person.badge.plus")
                }
                .accessibilityIdentifier("mobile_add_kid")
            }
            Section("More profile options") {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Rename, delete, and Adult profiles", systemImage: "info.circle")
                    Text("Renaming or deleting profiles and creating Adult profiles will be managed in Den on the web. These options aren’t available yet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("mobile_profile_lifecycle_notice")
            }
        }
        .navigationTitle("Profiles")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await session.synchronize() }
    }

    private func profileName(_ profile: PairedProfileChoice) -> String {
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? MobileLocalization.string("Kid", locale: locale) : name
    }

}

private struct MobileCreateKidView: View {
    let session: PairedLibrarySession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var name = MobileKidNameDraft()
    @State private var maximumAge = 12
    @State private var ownerPIN = ""
    @State private var isSaving = false
    @State private var notice: MobileProfileNotice?
    @State private var noticeGeneration = 0
    @State private var confirmsDiscard = false
    @State private var recoveryBlocked = false
    @AccessibilityFocusState private var noticeFocused: Bool

    var body: some View {
        Form {
            Section {
                TextField("Name", text: Binding(
                    get: { name.displayed(locale: locale) },
                    set: { name.replaceFromEditor($0) }
                ))
                    .textInputAutocapitalization(.words)
                    .accessibilityIdentifier("mobile_kid_name")
                Stepper(MobileProfileCopy.ageLimit(maximumAge, locale: locale),
                        value: $maximumAge, in: 0...18)
                SecureField("Owner PIN", text: $ownerPIN)
                    .keyboardType(.numberPad)
                    .textContentType(.password)
                    .accessibilityIdentifier("mobile_kid_owner_pin")
            } header: {
                Text("Profile")
            } footer: {
                Text("Titles without a verified rating stay hidden. The Kid gets separate activity and preferences.")
            }
            Section {
                Button("Create Kid") { create() }
                    .disabled(isSaving || name.submitted(locale: locale)
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || ownerPIN.isEmpty)
                    .accessibilityIdentifier("mobile_create_kid")
                if isSaving { ProgressView("Creating…") }
                if let notice, let message = notice.message(locale: locale) {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(MobileTheme.danger)
                        .accessibilityFocused($noticeFocused)
                }
                if recoveryBlocked {
                    Button("Discard Saved Attempt", role: .destructive) { confirmsDiscard = true }
                        .disabled(isSaving || ownerPIN.isEmpty)
                        .accessibilityIdentifier("mobile_discard_saved_kid_attempt")
                }
            }
        }
        .navigationTitle("Add a Kid")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Discard the saved Kid attempt? A remotely created profile or library may become inaccessible.",
            isPresented: $confirmsDiscard, titleVisibility: .visible
        ) {
            Button("Discard Saved Attempt", role: .destructive) { discardSavedAttempt() }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: noticeGeneration) { _, _ in focusAndAnnounceNotice() }
        .onChange(of: locale) { _, _ in republishNoticeForLocaleChange() }
    }

    private func create() {
        guard !isSaving else { return }
        let pin = ownerPIN
        let submittedName = name.submitted(locale: locale).trimmingCharacters(in: .whitespacesAndNewlines)
        ownerPIN = ""
        isSaving = true
        notice = nil
        noticeFocused = false
        recoveryBlocked = false
        Task {
            let result = await session.createKidProfile(
                name: submittedName,
                maximumAge: maximumAge,
                ownerPIN: pin
            )
            isSaving = false
            switch result {
            case .changed: dismiss()
            case .pendingCreation(let pendingName, let pendingAge):
                name.replaceFromRecovery(pendingName)
                maximumAge = pendingAge
                publishNotice(result, action: .createKid)
            case .recoveryBlocked:
                recoveryBlocked = true
                publishNotice(result, action: .createKid)
            case .differentHousehold:
                recoveryBlocked = true
                publishNotice(result, action: .createKid)
            case .unchanged, .incorrectPIN, .unavailable, .invalidInput, .operationBusy,
                 .secureStorageUnavailable:
                publishNotice(result, action: .createKid)
            }
        }
    }

    private func discardSavedAttempt() {
        guard !isSaving else { return }
        let pin = ownerPIN
        ownerPIN = ""
        isSaving = true
        Task {
            let result = await session.discardSavedKidProfileAttempt(ownerPIN: pin)
            isSaving = false
            switch result {
            case .changed:
                recoveryBlocked = false
                notice = nil
                noticeFocused = false
            default:
                publishNotice(result, action: .discardKidAttempt)
            }
        }
    }

    private func publishNotice(
        _ result: PairedLibrarySession.ProfileAdministrationResult,
        action: MobileProfileCopy.AdministrationAction
    ) {
        notice = .administration(result, action)
        noticeGeneration &+= 1
    }

    private func focusAndAnnounceNotice() {
        guard notice != nil else { return }
        noticeFocused = true
        announceNotice()
    }

    private func republishNoticeForLocaleChange() {
        guard notice != nil else { return }
        noticeFocused = true
        announceNotice()
    }

    private func announceNotice() {
        guard let message = notice?.message(locale: locale) else { return }
        AccessibilityNotification.Announcement(message).post()
    }
}

private struct MobileKidPolicyEditor: View {
    let session: PairedLibrarySession
    let profileID: ProfileDirectory.ProfileID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var maximumAge = 12
    @State private var hasAgeLimit = true
    @State private var blockUnknown = true
    @State private var ownerPIN = ""
    @State private var isSaving = false
    @State private var notice: MobileProfileNotice?
    @State private var noticeGeneration = 0
    @AccessibilityFocusState private var noticeFocused: Bool

    var body: some View {
        Form {
            if let profile {
                Section {
                    Toggle("Use an age limit", isOn: $hasAgeLimit)
                    if hasAgeLimit {
                        Stepper(MobileProfileCopy.ageLimit(maximumAge, locale: locale),
                                value: $maximumAge, in: 0...18)
                    }
                    Toggle("Hide unrated titles", isOn: $blockUnknown)
                    SecureField("Owner PIN", text: $ownerPIN)
                        .keyboardType(.numberPad)
                        .textContentType(.password)
                        .accessibilityIdentifier("mobile_kid_policy_pin")
                } header: {
                    Text("Content policy")
                } footer: {
                    Text("This policy applies to \(displayName(profile)) on every synced Den device.")
                }
                Section {
                    Button("Save policy") { save() }
                        .disabled(isSaving || ownerPIN.isEmpty)
                        .accessibilityIdentifier("mobile_save_kid_policy")
                    if isSaving { ProgressView("Saving…") }
                    if let notice, let message = notice.message(locale: locale) {
                        Label(message, systemImage: notice.isSuccess
                            ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(notice.isSuccess ? .green : MobileTheme.danger)
                            .accessibilityFocused($noticeFocused)
                            .accessibilityIdentifier(notice.isSuccess
                                ? "mobile_kid_policy_success" : "mobile_kid_policy_failure")
                    }
                }
            } else {
                ContentUnavailableView("Profile unavailable", systemImage: "person.crop.circle.badge.xmark")
            }
        }
        .navigationTitle(profile.map(displayName) ?? "Kid Policy")
        .navigationBarTitleDisplayMode(.inline)
        .task { loadPolicy() }
        .onChange(of: session.profileChoices) { _, _ in
            if profile == nil { dismiss() }
        }
        .onChange(of: noticeGeneration) { _, _ in focusAndAnnounceNotice() }
        .onChange(of: locale) { _, _ in republishNoticeForLocaleChange() }
    }

    private var profile: PairedProfileChoice? {
        session.profileChoices.first { $0.id == profileID && $0.role == .kid }
    }

    private func loadPolicy() {
        guard let policy = profile?.policy else { return }
        hasAgeLimit = policy.maximumAge != nil
        maximumAge = policy.maximumAge ?? 12
        blockUnknown = policy.unknownRatings == .block
    }

    private func save() {
        guard !isSaving else { return }
        let pin = ownerPIN
        ownerPIN = ""
        isSaving = true
        notice = nil
        noticeFocused = false
        Task {
            let result = await session.setKidProfilePolicy(
                profileID,
                maximumAge: hasAgeLimit ? maximumAge : nil,
                unknownRatings: blockUnknown ? .block : .allow,
                ownerPIN: pin
            )
            isSaving = false
            publishNotice(result)
        }
    }

    private func publishNotice(_ result: PairedLibrarySession.ProfileAdministrationResult) {
        notice = .administration(result, .saveKidPolicy)
        noticeGeneration &+= 1
    }

    private func focusAndAnnounceNotice() {
        guard notice != nil else { return }
        noticeFocused = true
        announceNotice()
    }

    private func republishNoticeForLocaleChange() {
        guard notice != nil else { return }
        noticeFocused = true
        announceNotice()
    }

    private func announceNotice() {
        guard let message = notice?.message(locale: locale) else { return }
        AccessibilityNotification.Announcement(message).post()
    }

    private func displayName(_ profile: PairedProfileChoice) -> String {
        let name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? MobileLocalization.string("Kid", locale: locale) : name
    }
}
