import DenLibraryClient
import SwiftUI

enum MobileProfileSelectionLayout: Equatable {
    case compactStack, regularGrid

    static func layout(for sizeClass: UserInterfaceSizeClass?) -> Self {
        sizeClass == .regular ? .regularGrid : .compactStack
    }
}

struct MobileProfileSelectionView: View {
    enum Presentation { case initial, switcher }

    let session: PairedLibrarySession
    let presentation: Presentation
    let onActivated: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.locale) private var locale
    @State private var pendingPIN: PairedProfileChoice?
    @State private var selectingID: String?
    @State private var notice: MobileProfileNotice?
    @State private var noticeGeneration = 0
    @AccessibilityFocusState private var noticeFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                profiles
                if let notice, let message = notice.message(locale: locale) {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(MobileTheme.danger)
                        .accessibilityIdentifier("profile_selection_error")
                        .accessibilityFocused($noticeFocused)
                }
                if session.profileChoices.isEmpty {
                    ContentUnavailableView(
                        "Profiles unavailable",
                        systemImage: "person.crop.circle.badge.exclamationmark",
                        description: Text("Den couldn’t find a supported profile in this household.")
                    )
                }
            }
            .padding(horizontalSizeClass == .regular ? 40 : 20)
            .padding(.vertical, 32)
            .frame(maxWidth: 900, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(background)
        .preferredColorScheme(.dark)
        .sheet(item: $pendingPIN) { profile in
            MobileProfilePINView(session: session, profile: profile, onActivated: onActivated)
        }
        .onChange(of: noticeGeneration) { _, _ in focusAndAnnounceNotice() }
        .onChange(of: locale) { _, _ in republishNoticeForLocaleChange() }
        .accessibilityIdentifier(presentation == .initial ? "initial_profile_chooser" : "profile_switcher")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            if presentation == .initial {
                Text("DEN")
                    .font(.system(.headline, design: .rounded, weight: .black))
                    .tracking(4)
                    .foregroundStyle(MobileTheme.accent)
                    .accessibilityLabel("Den")
            }
            Text(MobileLocalization.string(
                presentation == .initial ? "Who’s watching?" : "Switch profile", locale: locale
            ))
                .font(.largeTitle.bold())
                .foregroundStyle(MobileTheme.foreground)
            Text(MobileLocalization.string(
                presentation == .initial
                    ? "Choose a profile before Den opens or writes household activity."
                    : "Your current profile stays active unless another profile opens successfully.",
                locale: locale
            ))
                .font(.body)
                .foregroundStyle(MobileTheme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var profiles: some View {
        if MobileProfileSelectionLayout.layout(for: horizontalSizeClass) == .regularGrid {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 290, maximum: 410), spacing: 18)], spacing: 18) {
                cards
            }
        } else {
            LazyVStack(spacing: 14) { cards }
        }
    }

    @ViewBuilder private var cards: some View {
        ForEach(session.profileChoices) { profile in
            MobileProfileCard(
                profile: profile,
                isActive: session.activeProfile?.id == profile.id,
                isBusy: selectingID == profile.id.rawValue || (session.isSelectingProfile && selectingID == nil),
                isDisabled: selectingID != nil || session.isSelectingProfile
            ) {
                select(profile)
            }
        }
    }

    private var background: some View {
        ZStack {
            MobileTheme.background
            RadialGradient(colors: [MobileTheme.accent.opacity(0.16), .clear],
                           center: .topTrailing, startRadius: 20, endRadius: 520)
        }
        .ignoresSafeArea()
    }

    private func select(_ profile: PairedProfileChoice) {
        guard selectingID == nil, !session.isSelectingProfile else {
            publishNotice(.selectionAlreadyBusy)
            return
        }
        notice = nil
        selectingID = profile.id.rawValue
        Task {
            // PIN authority belongs to the session. The first request intentionally supplies no PIN.
            let result = await session.selectProfile(profile.id)
            selectingID = nil
            switch result {
            case .activated, .alreadyActive:
                onActivated()
            case .pinRequired:
                pendingPIN = profile
            case .incorrectPIN, .busy, .unavailable, .invalidProfile, .cleanupFailed:
                publishNotice(.selection(result, pinEntry: false))
            }
        }
    }

    private func publishNotice(_ next: MobileProfileNotice) {
        notice = next
        noticeGeneration &+= 1
    }

    private func focusAndAnnounceNotice() {
        guard let notice else { return }
        noticeFocused = notice.isFailure
        announceNotice()
    }

    private func announceNotice() {
        guard let message = notice?.message(locale: locale) else { return }
        AccessibilityNotification.Announcement(message).post()
    }

    private func republishNoticeForLocaleChange() {
        guard notice?.isFailure == true else { return }
        noticeFocused = true
        announceNotice()
    }
}
