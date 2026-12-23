import DenLibraryClient
import SwiftUI

/// A local rendering of display-safe profile metadata.
///
/// Avatar values are opaque identifiers, not SF Symbols or URLs. Unknown and future identifiers deliberately
/// fall back to a role-aware monogram rather than being interpreted as executable or network-facing input.
struct MobileProfileAvatar: View {
    let profile: PairedProfileChoice
    var size: CGFloat = 64

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(gradient)
            Text(monogram)
                .font(.system(size: size * 0.38, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .minimumScaleFactor(0.6)
                .lineLimit(1)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var monogram: String {
        let trimmed = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let character = trimmed.first { return String(character).uppercased() }
        switch profile.role {
        case .owner: return "O"
        case .kid: return "K"
        case .visitor: return "V"
        }
    }

    private var gradient: LinearGradient {
        let colors: [Color] = switch profile.role {
        case .owner: [MobileTheme.accent, Color(red: 105 / 255, green: 78 / 255, blue: 218 / 255)]
        case .kid: [Color(red: 43 / 255, green: 184 / 255, blue: 160 / 255), MobileTheme.accent]
        case .visitor: [Color(red: 104 / 255, green: 113 / 255, blue: 128 / 255), MobileTheme.accent]
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}
