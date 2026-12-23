import SwiftUI

/// Async screen state — every data screen handles loading / loaded / empty / error
/// explicitly (a ticket DoD requirement across M1-05…M1-09).
enum Loadable<Value> {
    case loading
    case loaded(Value)
    case empty
    case failed(String)

    /// The value of a loaded state; nil in any other.
    var loadedValue: Value? { if case .loaded(let value) = self { value } else { nil } }
}

private struct NetworkOnlineKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    /// Whether the network is reachable (injected by RootView from OfflineMonitor). Defaults to `true`
    /// so views rendered without the injection (previews/tests) behave normally.
    var networkOnline: Bool {
        get { self[NetworkOnlineKey.self] }
        set { self[NetworkOnlineKey.self] = newValue }
    }
}

/// A focusable loading spinner — focusable so a pushed screen holds focus while loading
/// (otherwise Menu quits the app instead of popping). Use for `model == nil` placeholders.
/// `message` says why a wait is long (a source lookup taking longer than usual); nil is the plain spinner.
struct LoadingView: View {
    var message: String?
    @FocusState private var focused: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        let localizedMessage = message.map { AppLocalization.string($0, locale: locale) }
        VStack(spacing: 20) {
            ProgressView()
            if let localizedMessage {
                Text(verbatim: localizedMessage)
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .focusable()
        .focused($focused)
        .defaultFocus($focused, true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(localizedMessage.map { Text(verbatim: $0) } ?? Text("Loading"))
    }
}

/// Renders a `Loadable` with consistent loading/empty/error chrome + a Retry action.
/// The loading/empty states are **focusable** so that on a pushed screen focus stays in
/// the view (otherwise it bounces to the tab bar and Menu quits the app instead of
/// popping — a systemic trap on any slow detail/sources/person load).
struct LoadableView<Value, Content: View>: View {
    let state: Loadable<Value>
    var emptyTitle = "Nothing here"
    var emptyMessage = "Nothing here yet."
    /// Optional action on the empty state (UX-02) — e.g. "Add TMDB key" / "Open Plugins".
    var emptyActionLabel: String?
    var emptyAction: (() -> Void)?
    /// Optional second empty-state action, shown below the primary (e.g. "Connect Plex or Jellyfin"
    /// alongside "Add TMDB key"). Requires the primary action to be set.
    var secondaryActionLabel: String?
    var secondaryAction: (() -> Void)?
    let retry: () -> Void
    /// Auto-retry the failed state on recovery signals (network restored / app foregrounded). On by
    /// default; pass `false` for terminal errors that won't fix themselves (missing key, unauthorized).
    var retryableFailure = true
    /// Optional placeholder shown during `.loading` instead of the spinner (e.g. a row/grid skeleton, so a
    /// screen reads as "content loading" with its chrome up). nil → the focusable spinner.
    var loadingContent: AnyView?
    @ViewBuilder let content: (Value) -> Content
    @FocusState private var holdsFocus: Bool
    @Environment(\.networkOnline) private var networkOnline
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.locale) private var locale

    var body: some View {
        switch state {
        case .loading:
            if let loadingContent {
                loadingContent.accessibilityIdentifier("state_loading")
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .focusable()
                    .focused($holdsFocus)
                    .defaultFocus($holdsFocus, true)
                    .accessibilityLabel("Loading")
                    .accessibilityIdentifier("state_loading")
            }
        case .loaded(let value):
            content(value)
        case .empty:
            let localizedTitle = AppLocalization.string(emptyTitle, locale: locale)
            let localizedMessage = AppLocalization.string(emptyMessage, locale: locale)
            if let emptyActionLabel, let emptyAction {
                // The action button is itself focusable, so Menu/Back still works (no need for
                // the focus-holding placeholder used in the no-action case).
                ContentUnavailableView {
                    Label {
                        Text(verbatim: localizedTitle)
                    } icon: {
                        Image(systemName: "tray")
                    }
                } description: {
                    Text(verbatim: localizedMessage)
                } actions: {
                    // Side by side (an HStack) rather than the default vertical stack, so the two
                    // "connect a source" choices read as peers.
                    HStack(spacing: 16) {
                        Button(action: emptyAction) {
                            Text(verbatim: AppLocalization.string(emptyActionLabel, locale: locale))
                        }
                        .accessibilityIdentifier("empty_action")
                        if let secondaryActionLabel, let secondaryAction {
                            Button(action: secondaryAction) {
                                Text(verbatim: AppLocalization.string(secondaryActionLabel, locale: locale))
                            }
                            .accessibilityIdentifier("empty_secondary_action")
                        }
                    }
                }
                .accessibilityIdentifier("state_empty")
            } else {
                ContentUnavailableView {
                    Label {
                        Text(verbatim: localizedTitle)
                    } icon: {
                        Image(systemName: "tray")
                    }
                } description: {
                    Text(verbatim: localizedMessage)
                }
                    .focusable()
                    .focused($holdsFocus)
                    .defaultFocus($holdsFocus, true)
                    .accessibilityIdentifier("state_empty")
            }
        case .failed(let message):
            // The WHOLE area is the focusable retry target (not just a centred button), so it's reachable
            // by moving into it from any height — e.g. Right from a category low in a side rail, which
            // otherwise finds nothing at the centred button's height and gets stuck.
            FailedStateView(message: message, retry: retry)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("state_error")
                // Auto-recover: re-run the load when the network comes back or the app returns to the
                // foreground, so a transient TMDB failure clears itself instead of needing a manual tap.
                // Edge-triggered (only on the online/active transition) → no loop, no hammering.
                .onChange(of: networkOnline) { wasOnline, isOnline in
                    if isOnline, !wasOnline, retryableFailure { retry() }
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active, retryableFailure { retry() }
                }
        }
    }
}

/// The error state as a single full-area focusable control: icon + message + "Retry", with a subtle
/// highlight on focus. Being one big target (vs a small centred button) means focus can reach it by
/// moving in from any height — the fix for a centred Retry being unreachable from a side rail.
private struct FailedStateView: View {
    let message: String
    let retry: () -> Void
    @Environment(\.locale) private var locale

    private var localizedMessage: String {
        AppLocalization.string(message, locale: locale)
    }

    var body: some View {
        Button(action: retry) {
            VStack(spacing: 14) {
                Image(systemName: "wifi.exclamationmark").font(.system(size: 56)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)   // decorative — the failure is stated by the text below
                Text("Couldn’t load").font(.title3.weight(.semibold))
                Text(localizedMessage).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Text("Retry").font(.callout.weight(.semibold)).padding(.top, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(FailedButtonStyle())
        // This explicit label replaces the visible descendants for VoiceOver, so it must carry the reason too.
        // Keep Retry here exactly once: the button remains one concise action instead of announcing each Text.
        .accessibilityLabel(AppLocalization.string("Couldn’t load", locale: locale) + ". "
            + localizedMessage + " " + AppLocalization.string("Retry", locale: locale) + ".")
    }

    private struct FailedButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View { FocusLabel(configuration: configuration) }
        private struct FocusLabel: View {
            let configuration: ButtonStyle.Configuration
            @Environment(\.isFocused) private var focused: Bool
            var body: some View {
                configuration.label
                    .background(RoundedRectangle(cornerRadius: 20)
                        .fill(.white.opacity(focused ? 0.08 : 0))
                        .padding(40))
                    .animation(.easeOut(duration: 0.15), value: focused)
            }
        }
    }
}
