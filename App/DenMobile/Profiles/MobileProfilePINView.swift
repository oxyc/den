import DenKit
import DenLibraryClient
import SwiftUI

struct MobileProfilePINView: View {
    let session: PairedLibrarySession
    let profile: PairedProfileChoice
    /// With a title, the Owner PIN approves it for the active Kid `profile` instead of selecting `profile`.
    var approvingTitle: MediaIdentifier?
    let onActivated: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var pin = ""
    @State private var notice: MobileProfileNotice?
    @State private var noticeGeneration = 0
    @State private var isSubmitting = false
    @FocusState private var isFocused: Bool
    @AccessibilityFocusState private var errorFocused: Bool
    @ScaledMetric(relativeTo: .title2) private var slotSize = 50.0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    MobileProfileAvatar(profile: profile, size: 76)
                    VStack(spacing: 8) {
                        Text("Enter Owner PIN")
                            .font(.title2.bold())
                        Text(approvingTitle == nil
                             ? MobileProfileCopy.pinRequirement(profileName: displayName, locale: locale)
                             : MobileProfileCopy.titleApprovalRequirement(profileName: displayName, locale: locale))
                            .font(.subheadline)
                            .foregroundStyle(MobileTheme.muted)
                            .multilineTextAlignment(.center)
                    }

                    pinEntry

                    if let notice, let message = notice.message(locale: locale) {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(MobileTheme.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("profile_pin_error")
                            .accessibilityFocused($errorFocused)
                    }

                    Button(action: submit) {
                        HStack {
                            if isSubmitting { ProgressView().tint(MobileTheme.onAccent).accessibilityHidden(true) }
                            Text(MobileLocalization.string(
                                isSubmitting ? "Checking…" : "Continue", locale: locale
                            ))
                                .frame(maxWidth: .infinity)
                        }
                        .foregroundStyle(MobileTheme.onAccent)
                        .frame(minHeight: 48)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MobileTheme.accent)
                    .disabled(pin.count != 4 || isSubmitting)
                    .accessibilityIdentifier("profile_pin_submit")
                }
                .padding(24)
                .frame(maxWidth: 480)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(MobileTheme.background.ignoresSafeArea())
            .navigationTitle(approvingTitle == nil ? "Unlock Profile" : "Allow Title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSubmitting)
                }
            }
            .task { isFocused = true }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.large])
        .interactiveDismissDisabled(isSubmitting)
        .onChange(of: noticeGeneration) { _, _ in focusAndAnnounceNotice() }
        .onChange(of: locale) { _, _ in republishNoticeForLocaleChange() }
    }

    private var displayName: String {
        let defaultKey = switch profile.role {
        case .owner: "Owner"
        case .kid: "Kids"
        case .visitor: "Visitor"
        }
        return AppLocalization.profileName(
            profile.name, defaultKey: defaultKey, locale: locale
        )
    }

    private var pinEntry: some View {
        let accessibleSlotSize = min(slotSize, 58)
        return ZStack {
            HStack(spacing: 12) {
                ForEach(0..<4, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(MobileTheme.card)
                        .frame(width: accessibleSlotSize, height: accessibleSlotSize)
                        .overlay {
                            if index < pin.count {
                                Circle()
                                    .fill(MobileTheme.foreground)
                                    .frame(width: 12, height: 12)
                            }
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(notice == nil ? MobileTheme.line : MobileTheme.danger)
                        }
                }
            }
            SecureField("", text: $pin)
                .keyboardType(.numberPad)
                .textContentType(.password)
                .focused($isFocused)
                .opacity(0.02)
                .onChange(of: pin) { oldValue, value in
                    let normalized = String(value.filter { "0123456789".contains($0) }.prefix(4))
                    if pin != normalized { pin = normalized }
                    // Keep a rejection visible while the submitted PIN is cleared programmatically. The next
                    // digit starts a new attempt and clears it.
                    if !normalized.isEmpty {
                        notice = nil
                        errorFocused = false
                    }
                    if oldValue.count < 4, normalized.count == 4 { submit() }
                }
                .accessibilityLabel("Owner PIN")
                .accessibilityValue(MobileProfileCopy.pinDigitsEntered(pin.count, locale: locale))
                .accessibilityIdentifier("profile_pin_field")
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { isFocused = true }
    }

    private func submit() {
        guard pin.count == 4, !isSubmitting else { return }
        isFocused = false
        isSubmitting = true
        let submittedPIN = pin
        if let approvingTitle {
            Task { await approve(approvingTitle, pin: submittedPIN) }
            return
        }
        Task {
            let result = await session.selectProfile(profile.id, ownerPIN: submittedPIN)
            isSubmitting = false
            switch result {
            case .activated, .alreadyActive:
                dismiss()
                onActivated()
            case .incorrectPIN, .pinRequired:
                pin = ""
                publishNotice(.selection(result, pinEntry: true))
                isFocused = true
            case .busy, .unavailable, .invalidProfile, .cleanupFailed:
                publishNotice(.selection(result, pinEntry: true))
            }
        }
    }

    private func approve(_ title: MediaIdentifier, pin submittedPIN: String) async {
        let result = await session.approveKidTitle(title, ownerPIN: submittedPIN)
        isSubmitting = false
        switch result {
        case .approved:
            dismiss()
            onActivated()
        case .incorrectPIN:
            pin = ""
            publishNotice(.administration(.incorrectPIN, .approveTitle))
            isFocused = true
        case .failed:
            publishNotice(.administration(.unavailable, .approveTitle))
        }
    }

    private func publishNotice(_ next: MobileProfileNotice) {
        notice = next
        noticeGeneration &+= 1
    }

    private func focusAndAnnounceNotice() {
        guard let notice else { return }
        errorFocused = notice.isFailure
        announceNotice()
    }

    private func announceNotice() {
        guard let message = notice?.message(locale: locale) else { return }
        AccessibilityNotification.Announcement(message).post()
    }

    private func republishNoticeForLocaleChange() {
        guard notice?.isFailure == true else { return }
        errorFocused = true
        announceNotice()
    }
}
