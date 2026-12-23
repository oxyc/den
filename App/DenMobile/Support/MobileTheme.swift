import SwiftUI

/// The compact visual vocabulary shared by Den's native touch surfaces.
enum MobileTheme {
    static let background = Color(red: 11 / 255, green: 11 / 255, blue: 15 / 255)
    static let foreground = Color(red: 231 / 255, green: 231 / 255, blue: 234 / 255)
    static let muted = Color(red: 154 / 255, green: 154 / 255, blue: 166 / 255)
    static let card = Color(red: 22 / 255, green: 22 / 255, blue: 28 / 255)
    static let line = Color(red: 38 / 255, green: 38 / 255, blue: 47 / 255)
    // Accent is deliberately warm and nearly white. Blue is reserved for system links; Den's controls
    // use translucent glass like the web shell and the current Apple TV app.
    static let accent = Color(red: 244 / 255, green: 239 / 255, blue: 226 / 255)
    /// Content drawn on the nearly-white accent must be dark. SwiftUI otherwise defaults prominent controls
    /// to white, which makes symbols and labels disappear into Den's warm accent.
    static let onAccent = background
    /// Native swipe actions always render their symbol in white and don't expose a foreground style. Use a
    /// darker warm surface there instead of putting a white symbol on the nearly-white accent.
    static let swipeAction = Color(red: 98 / 255, green: 88 / 255, blue: 67 / 255)
    static let danger = Color(red: 255 / 255, green: 107 / 255, blue: 107 / 255)
    static let cornerRadius: CGFloat = 14
}

enum MobileTabMetrics {
    static let minimumHeight: CGFloat = 44
}

/// One touch-sized treatment for page-level value tabs. Search, filmographies, service channels and the compact
/// library all use this instead of UIKit's shorter segmented control; form choices remain ordinary Pickers.
struct MobileValueTabs<Value: Hashable>: View {
    @Binding var selection: Value
    let values: [Value]
    let accessibilityLabel: String
    let accessibilityID: String
    let title: (Value) -> String
    let valueID: (Value) -> String

    var body: some View {
        HStack(spacing: 4) {
            ForEach(values, id: \.self) { value in
                let selected = selection == value
                Button(title(value)) { selection = value }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(selected ? MobileTheme.foreground : MobileTheme.muted)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: MobileTabMetrics.minimumHeight)
                    .background {
                        if selected { Capsule().fill(.white.opacity(0.14)) }
                    }
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("\(accessibilityID)_tab_\(valueID(value))")
            }
        }
        .padding(3)
        .background(MobileTheme.card, in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityID)
    }
}

struct MobileGlassButtonStyle: ButtonStyle {
    var prominent = false
    var circular = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(MobileTheme.foreground)
            .padding(.horizontal, circular ? 0 : 15)
            .frame(minWidth: circular ? 46 : nil, minHeight: 46)
            .background {
                if #available(iOS 26.0, *) {
                    Color.clear.glassEffect(
                        prominent ? .regular.tint(.white.opacity(0.13)).interactive() : .regular.interactive(),
                        in: circular ? AnyShape(Circle()) : AnyShape(Capsule())
                    )
                } else {
                    (prominent ? Color.white.opacity(0.18) : Color.white.opacity(0.1))
                        .background(.ultraThinMaterial)
                        .clipShape(circular ? AnyShape(Circle()) : AnyShape(Capsule()))
                        .overlay {
                            (circular ? AnyShape(Circle()) : AnyShape(Capsule()))
                                .stroke(.white.opacity(0.18), lineWidth: 0.75)
                        }
                }
            }
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

/// Web keeps personal title actions as quiet glyphs on phones: the symbol carries the meaning and a restrained
/// tint carries state. Native glass remains reserved for primary playback and release actions, so four utilities
/// fit without a horizontal rail or a row of equally prominent bubbles.
struct MobileQuietActionButtonStyle: ButtonStyle {
    var selected = false
    var showsLabel = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(selected ? MobileTheme.foreground : MobileTheme.muted)
            .padding(.horizontal, showsLabel ? 10 : 0)
            .frame(minWidth: 44, minHeight: 44)
            .background {
                if showsLabel {
                    Capsule().fill(selected ? MobileTheme.accent.opacity(0.14) : .clear)
                } else {
                    Circle().fill(selected ? MobileTheme.accent.opacity(0.14) : .clear)
                }
            }
            .contentShape(showsLabel ? AnyShape(Capsule()) : AnyShape(Circle()))
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .opacity(isEnabled ? (configuration.isPressed ? 0.76 : 1) : 0.42)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct MobileActionLabelStyle: LabelStyle {
    let showsTitle: Bool

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 7) {
            configuration.icon
            if showsTitle { configuration.title }
        }
    }
}

extension ButtonStyle where Self == MobileGlassButtonStyle {
    static var denGlass: MobileGlassButtonStyle { MobileGlassButtonStyle() }
    static var denGlassProminent: MobileGlassButtonStyle { MobileGlassButtonStyle(prominent: true) }
    static var denGlassCircle: MobileGlassButtonStyle { MobileGlassButtonStyle(circular: true) }
}

/// A high-contrast switch matching Den's warm controls. The system switch keeps a white thumb when tinted with
/// our nearly-white accent, so its on state otherwise reads as a single indistinct beige pill.
struct MobileSettingsToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
            Spacer(minLength: 12)
            Capsule()
                .fill(configuration.isOn ? MobileTheme.accent : MobileTheme.line)
                .frame(width: 48, height: 29)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle()
                        .fill(configuration.isOn ? MobileTheme.background : MobileTheme.foreground)
                        .frame(width: 23, height: 23)
                        .padding(3)
                }
                .animation(.easeOut(duration: 0.16), value: configuration.isOn)
        }
        .contentShape(Rectangle())
        .onTapGesture { configuration.isOn.toggle() }
    }
}

extension ToggleStyle where Self == MobileSettingsToggleStyle {
    static var denSettings: MobileSettingsToggleStyle { MobileSettingsToggleStyle() }
}

private struct MobileGlassFieldModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.background {
            if #available(iOS 26.0, *) {
                Color.clear.glassEffect(.regular.interactive(), in: .capsule)
            } else {
                Capsule()
                    .fill(.ultraThinMaterial)
                    .overlay { Capsule().stroke(.white.opacity(0.14), lineWidth: 0.75) }
            }
        }
    }
}

extension View {
    func mobileGlassField() -> some View { modifier(MobileGlassFieldModifier()) }
}
