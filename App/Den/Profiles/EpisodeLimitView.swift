import DenKit
import SwiftUI

extension View {
    /// Answers an episode the Kid's limit stopped (`Router.limitedPlay`) with a full-screen message. The player is a
    /// cover of the same screen, so an episode the Owner PIN allows starts only once this one has closed.
    func episodeLimitMessage(router: Router, app: AppModel) -> some View {
        fullScreenCover(isPresented: Binding(get: { router.limitedPlay != nil }, set: { _ in }),
                        onDismiss: { router.advanceIfPending() }, content: {
            EpisodeLimitView()
                .environment(app)
                .environment(router)
        })
    }
}

/// "Time for a break": what a Kid sees instead of the next episode once a sitting has had its two. It leads back to
/// Home, or on with the Owner PIN. Without a PIN there is nobody to ask, so, as with a blocked title, it offers no way on.
struct EpisodeLimitView: View {
    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @State private var asksPIN = false
    @State private var pin = ""
    @State private var wrong = false
    @State private var pinFocusRequest = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 32) {
                Image(systemName: "moon.stars.fill").font(.system(size: 90)).foregroundStyle(.tint)
                    .accessibilityHidden(true)   // decorative: the heading below says it
                Text("Time for a break").font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("That was the last episode for now. The next one will be here later.")
                    .font(.title3).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 900)
                if asksPIN {
                    ProfilePINInput(text: $pin, focusRequest: pinFocusRequest, onComplete: allowMore)
                        .frame(maxWidth: 440)   // the field's own width
                        .accessibilityIdentifier("episode_limit_pin")
                    if wrong { StatusRow.failure("Wrong PIN.", id: "episode_limit_error") }
                }
                HStack(spacing: 32) {
                    Button("Back to Home") { router.leaveLimitedPlay() }
                        .accessibilityIdentifier("episode_limit_home")
                    if app.parentalControls.hasPIN, !asksPIN {
                        Button("Watch two more") { asksPIN = true }
                            .accessibilityIdentifier("episode_limit_more")
                    }
                }
            }
            .padding(60)
        }
        .onExitCommand { router.leaveLimitedPlay() }
        .releasesKeyboardOnDisappear()
    }

    private func allowMore() {
        let entered = pin
        pin = ""
        wrong = !app.parentalControls.verify(entered)
        guard !wrong else {
            pinFocusRequest += 1
            return
        }
        app.activeProfile.episodeLimit?.allowMore()
        router.resumeLimitedPlay()
    }
}

/// The limit's on/off setting, in the Kid's own Settings, which the Owner PIN opens (`KidSettingsGateView`).
struct EpisodeLimitSection: View {
    @AppStorage private var isOn: Bool

    init(defaults: UserDefaults) {
        _isOn = AppStorage(wrappedValue: true, EpisodeLimit.settingKey, store: defaults)
    }

    var body: some View {
        Section {
            Toggle("Stop after two episodes", isOn: $isOn)
                .accessibilityIdentifier("episode_limit_toggle")
        } footer: {
            Text("The Owner PIN allows two more. Two hours without playing start the count over. Only on this Apple TV.")
        }
    }
}
