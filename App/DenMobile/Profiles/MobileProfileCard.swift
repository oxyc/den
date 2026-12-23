import DenLibraryClient
import SwiftUI

enum MobileProfileAccessibilityIdentifier {
    static func authority(_ profile: PairedProfileChoice) -> String {
        authority(role: profile.role, rawID: profile.id.rawValue)
    }

    static func authority(role: PairedProfileChoice.Role, rawID: String) -> String {
        role == .visitor ? "visitor" : rawID
    }

    static func card(_ profile: PairedProfileChoice) -> String {
        card(role: profile.role, rawID: profile.id.rawValue)
    }

    static func card(role: PairedProfileChoice.Role, rawID: String) -> String {
        "profile_card_\(authority(role: role, rawID: rawID))"
    }

    static func settingsActive(_ profile: PairedProfileChoice) -> String {
        settingsActive(role: profile.role, rawID: profile.id.rawValue)
    }

    static func settingsActive(role: PairedProfileChoice.Role, rawID: String) -> String {
        "settings_active_profile_\(authority(role: role, rawID: rawID))"
    }
}

struct MobileProfileCard: View {
    let profile: PairedProfileChoice
    let isActive: Bool
    let isBusy: Bool
    let isDisabled: Bool
    let action: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        Button(action: action) {
            HStack(spacing: 16) {
                MobileProfileAvatar(profile: profile)
                VStack(alignment: .leading, spacing: 5) {
                    Text(displayName)
                        .font(.headline)
                        .foregroundStyle(MobileTheme.foreground)
                        .lineLimit(2)
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(MobileTheme.muted)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                if isBusy {
                    ProgressView()
                        .tint(MobileTheme.foreground)
                        .accessibilityHidden(true)
                } else if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(MobileTheme.accent)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(MobileTheme.muted)
                        .accessibilityHidden(true)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
            .background(MobileTheme.card, in: RoundedRectangle(cornerRadius: MobileTheme.cornerRadius,
                                                               style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: MobileTheme.cornerRadius, style: .continuous)
                    .stroke(isActive ? MobileTheme.accent : MobileTheme.line,
                            lineWidth: isActive ? 2 : 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: MobileTheme.cornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled || isActive)
        .hoverEffect(.highlight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(displayName)
        .accessibilityValue(
            isActive ? MobileLocalization.format("%@, current profile", locale: locale, summary) : summary
        )
        .accessibilityHint(MobileLocalization.string(
            isActive ? "Currently selected" : "Selects this profile", locale: locale
        ))
        .accessibilityIdentifier(MobileProfileAccessibilityIdentifier.card(profile))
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

    private var summary: String {
        switch profile.role {
        case .owner:
            MobileLocalization.string("Owner profile", locale: locale)
        case .kid:
            if let maximumAge = profile.policy.maximumAge {
                MobileLocalization.format("Kids · Up to age %d", locale: locale, maximumAge)
            } else {
                MobileLocalization.string("Kids profile", locale: locale)
            }
        case .visitor:
            MobileLocalization.string("Private on this device · Erased when you switch", locale: locale)
        }
    }
}
