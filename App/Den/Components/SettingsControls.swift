import SwiftUI

/// Shared settings-screen metrics. `edge` is the 10-foot horizontal inset the pinned title and the Form
/// rows both anchor to, so they share one left edge (rows zero their own leading inset via
/// `.settingsRowInset()`).
enum SettingsMetrics {
    static let edge: CGFloat = 60
}

/// The standard settings-screen scaffold: a static title (+ optional description) pinned at
/// the top, then the content (a `Form`). Used instead of `.navigationTitle`, whose heading
/// floats on tvOS. Every settings screen wraps its `Form` in this so they all look alike.
struct SettingsScreen<Content: View>: View {
    private let title: String
    private let description: String?
    /// When true the title/description are NOT pinned — the screen renders content only, and the caller
    /// puts a `SettingsScrollingHeader` in its first Form section so the heading scrolls away with a long
    /// list (Audio/Subtitle language, hide-lists). Default keeps the pinned header.
    private let scrollsHeader: Bool
    private let content: Content

    init(_ title: String, description: String? = nil, scrollsHeader: Bool = false,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.description = description
        self.scrollsHeader = scrollsHeader
        self.content = content()
    }

    var body: some View {
        scaffold
            // Every settings text row and PIN field sits in this scaffold.
            .releasesKeyboardOnDisappear()
    }

    @ViewBuilder private var scaffold: some View {
        if scrollsHeader {
            content.safeAreaPadding(.horizontal, SettingsMetrics.edge)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, SettingsMetrics.edge)
                    .padding(.top, 40)
                if let description {
                    Text(description)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 1100, alignment: .leading)
                        .padding(.horizontal, SettingsMetrics.edge)
                        .padding(.top, 8)
                }
                // Match the heading's horizontal inset so the Form's row pills line up with the title
                // (instead of overhanging it), and add a bit more breathing room under the heading.
                // `safeAreaPadding` (not `.padding`) insets the rows but keeps the Form's clip region
                // full-width, so a focused row's scale-up isn't cropped at the left/right edge.
                content
                    .padding(.top, 28)
                    .safeAreaPadding(.horizontal, SettingsMetrics.edge)
            }
        }
    }
}

/// A single-choice settings row: a label with a checkmark when selected. The ONE control for
/// subtitle language, max resolution, maturity, provider, etc. — use inside a `Form` (a plain
/// Button gets the smooth system row-focus + correct label colour on focus).
struct SelectRow: View {
    let title: String
    let isSelected: Bool
    let select: () -> Void

    init(_ title: String, isSelected: Bool, select: @escaping () -> Void) {
        self.title = title
        self.isSelected = isSelected
        self.select = select
    }

    var body: some View {
        Button(action: select) {
            HStack {
                Text(title)
                Spacer()
                // .primary so the checkmark inverts with the row text on the focus highlight
                // (a fixed colour can wash out when the focused row turns light).
                // `.isSelected` trait already announces selection — hide the decorative glyph.
                if isSelected { Image(systemName: "checkmark").foregroundStyle(.primary).accessibilityHidden(true) }
            }
        }
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

/// A small count pill (e.g. how many languages are hidden); renders nothing when zero.
/// `.badge()` isn't available on tvOS, so this is the stand-in.
struct CountBadge: View {
    private let value: Int
    init(_ value: Int) { self.value = value }
    var body: some View {
        if value > 0 {
            // Plain adaptive count (no fixed white-on-tint that vanishes when the row's focus
            // cascade recolours its label).
            Text("\(value)")
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

/// A Connections-section row: a title + a right-aligned status badge (green ✓ when active, orange !
/// when not), wrapped in a `NavigationLink` to its detail screen. The ONE control for every
/// authenticate/configure connection — TMDB, SIMKL — so they read identically (icon + text,
/// never colour alone; UX-08).
struct ConnectionStatusRow: View {
    let title: String
    let route: SettingsRoute
    let isActive: Bool
    var activeText: String = "Connected"
    var inactiveText: String = "Not connected"
    /// Verified health, when the connection can be probed. Supplied ⇒ the row reports what a real call
    /// found, so "Connected" means the service answered rather than "a credential is stored".
    var health: ConnectionHealth?
    /// Accessibility id on the status badge (UI tests look this up per connection, e.g. "tmdb_status").
    let statusID: String

    private var statusText: String {
        switch health {
        case nil: return isActive ? activeText : inactiveText
        case .absent: return inactiveText
        case .checking: return "Checking…"
        case .ok: return activeText
        case .failing: return "Not responding"
        }
    }

    var body: some View {
        NavigationLink(value: route) {
            LabeledContent(title) {
                // A quiet secondary-grey value, exactly like every other Settings row ("Audio
                // language → Original", "Linked devices → 1 linked"). `.secondary` is hierarchical, so
                // tvOS resolves it to dark-grey on the focused white plate automatically — no wash-out,
                // no colour to carry a chip. Meaning is the word alone (UX-08: never colour/glyph only).
                Text(statusText)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier(statusID)
            }
        }
    }
}

/// A large screen title (+ description) that SCROLLS with the list instead of pinning, for long
/// select-lists where a fixed header eats the viewport. Put it in the first Form section's `header:`
/// and pair with `SettingsScreen(scrollsHeader: true)`.
struct SettingsScrollingHeader: View {
    let title: String
    let description: String?
    init(_ title: String, description: String? = nil) { self.title = title; self.description = description }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.largeTitle.bold()).foregroundStyle(.primary).accessibilityAddTraits(.isHeader)
            if let description {
                Text(description).font(.callout).foregroundStyle(.secondary)
            }
        }
        .textCase(nil)
        .padding(.top, 24).padding(.bottom, 8)
    }
}

/// A compact "what's selected" summary for the top of a hide/select list — e.g. "3 hidden · Horror,
/// Reality, Anime". Renders `emptyText` when nothing is selected. Place it in the first section header.
struct SelectionSummaryHeader: View {
    let names: [String]
    var noun = "selected"
    var emptyText = "None selected"
    var body: some View {
        Group {
            if names.isEmpty {
                Text(emptyText)
            } else {
                Text("\(names.count) \(noun) · \(names.sorted().formatted())")
            }
        }
        .font(.callout).foregroundStyle(.secondary)
        .textCase(nil)
        .lineLimit(2)
    }
}

/// The one text-input row for Settings — a **rounded-rectangle** input box (14pt radius, solid dark fill,
/// short height), per the HIG ("a text field is a rectangular area") + VortX. NOT the SwiftUI `Form`
/// capsule row (cleared below). Placeholder + full-screen keyboard on select. Use `SecureInputRow`.
struct TextInputRow: View {
    let prompt: String
    @Binding var text: String
    var isSecure = false
    var body: some View {
        Group {
            if isSecure { SecureField(prompt, text: $text) } else { TextField(prompt, text: $text) }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Color(white: 0.17), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .listRowBackground(Color.clear)
        // Align the box's left edge to the pinned title / the section's pilled rows (which span to the
        // safe-area edge) instead of sitting inset by the Form's default row inset.
        .settingsRowInset()
    }
}

/// A secret text-input row (TMDB key, password, PIN, Plex token) — same plain field as `TextInputRow`.
struct SecureInputRow: View {
    let prompt: String
    @Binding var text: String
    var body: some View { TextInputRow(prompt: prompt, text: $text, isSecure: true) }
}

/// The primary action in a settings Form (Save, Connect, Back up) — the standard tvOS filled-accent
/// capsule (`.borderedProminent`), so it reads as *the* action and brightens crisply on focus. Not
/// Liquid Glass: glass is for controls floating over media, not flat form CTAs (HIG). Content-hugging
/// and left-aligned to the shared title edge, floating over a cleared row.
struct PrimaryActionButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(title, action: action)
            .buttonStyle(.borderedProminent)
            .listRowBackground(Color.clear)
            .settingsRowInset()   // left-align the button to the title / pilled-row edge
    }
}

/// A destructive settings action (Disconnect, Restore) — a neutral `.bordered` capsule with red *text*, so
/// it reads destructive by colour without a loud red fill (tvOS gives `role:.destructive` a solid red fill,
/// which over-shouts and washes its own label). Red-on-neutral stays legible on the tvOS focus highlight;
/// the actual guard is the `.confirmDelete`/confirm alert every caller pairs with it.
struct DestructiveActionButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).foregroundStyle(.red)
        }
        .buttonStyle(.bordered)
        .listRowBackground(Color.clear)
        .settingsRowInset()   // left-align the button to the title / pilled-row edge
    }
}

/// A row of related action buttons (a related pair like Back up + Restore) laid out side by side and
/// left-aligned to the shared title edge. A lone action button doesn't need it.
struct ActionButtonRow<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content
    init(spacing: CGFloat = 24, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }
    var body: some View {
        HStack(spacing: spacing) { content }
            .listRowBackground(Color.clear)
            .settingsRowInset()   // left-align the button row to the title / pilled-row edge
    }
}

private struct RetainsFocus: ViewModifier {
    @FocusState private var focused: Bool
    func body(content: Content) -> some View {
        content.focusable().focused($focused).defaultFocus($focused, true)
    }
}

extension View {
    /// Hold focus inside a screen whose content is mostly non-focusable, so Menu pops to the parent
    /// Settings screen instead of bouncing focus to the tab bar (which exits the app). Extracted from
    /// TermsView; also lets the remote scroll the content.
    func retainsFocus() -> some View { modifier(RetainsFocus()) }

    /// Zero a settings row's leading inset so its content/pill aligns to the pinned title's left edge
    /// (`SettingsMetrics.edge`) instead of the Form's extra grouped inset. Apply to every row so the
    /// screen shares one left edge with its title.
    func settingsRowInset() -> some View {
        listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
    }

    /// A shared destructive confirmation. Bind `item` to a `@State var pending: T?`; set it to request
    /// confirmation, and the alert runs `perform` on confirm. Used by every Settings delete/remove/unlink
    /// so no single click is silently destructive.
    func confirmDelete<T>(_ item: Binding<T?>, title: String, confirmLabel: String = "Remove",
                          message: @escaping (T) -> String = { _ in "This can't be undone." },
                          perform: @escaping (T) -> Void) -> some View {
        alert(title, isPresented: Binding(get: { item.wrappedValue != nil },
                                          set: { if !$0 { item.wrappedValue = nil } }),
              presenting: item.wrappedValue) { value in
            Button(confirmLabel, role: .destructive) { perform(value); item.wrappedValue = nil }
            Button("Cancel", role: .cancel) { item.wrappedValue = nil }
        } message: { value in Text(message(value)) }
    }
}

/// A hide/show row that states the actual result ("Hidden" with an eye-slash) instead of an
/// ambiguous On/Off, so it's obvious at a glance which entries are hidden.
struct HideRow: View {
    let title: String
    let isHidden: Bool
    let toggle: () -> Void

    var body: some View {
        // A plain Button so the enclosing Form gives it smooth row-focus + correct colours;
        // hidden rows carry an eye-slash "Hidden" marker on the right and dim lightly.
        Button(action: toggle) {
            HStack {
                Text(title)
                Spacer()
                if isHidden {
                    // `.accessibilityValue("Hidden")` below already announces state — hide the visual marker.
                    Label("Hidden", systemImage: "eye.slash")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .opacity(isHidden ? 0.7 : 1)
        }
        .accessibilityValue(isHidden ? "Hidden" : "Shown")
    }
}
