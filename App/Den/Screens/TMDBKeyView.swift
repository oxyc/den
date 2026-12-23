import SwiftUI

/// Settings → TMDB key (M5-09). Enter your BYO TMDB key; Den validates it against TMDB and
/// stores it in the Keychain. Applied on next launch.
struct TMDBKeyView: View {
    @Environment(AppModel.self) private var app
    @State private var model: TMDBKeyModel?
    @State private var saveOwner = ValidatedKeySaveOwner()

    var body: some View {
        SettingsScreen("TMDB Key",
                       description: "Den uses your own TMDB key (free at themoviedb.org). It's stored in "
                           + "the Keychain, never synced in plain text.") {
        Form {
            Section("TMDB API key") {
                if let model {
                    SecureInputRow(prompt: "Your TMDB API key",
                                   text: Binding(get: { model.key }, set: {
                                       saveOwner.inputChanged()
                                       model.retireAttempt()
                                       model.key = $0
                                   }))
                        .accessibilityIdentifier("tmdb_key_field")
                    PrimaryActionButton(title: "Save & validate") {
                        saveOwner.start(app: app, credential: .tmdb, fieldValue: model.key) { lease in
                            await model.save(lease: lease)
                        }
                    }
                    .accessibilityIdentifier("tmdb_key_save")
                    switch model.phase {
                    case .validating:
                        StatusRow.working("Checking with TMDB…", id: "tmdb_key_validating")
                    case .valid:
                        StatusRow.success("Saved — discovery is loading.", id: "tmdb_key_valid")
                    case .invalid(let message):
                        StatusRow.failure(message, id: "tmdb_key_invalid")
                    case .idle:
                        EmptyView()
                    }
                }
            }
        }
        }
        .accessibilityIdentifier("tmdb_key_screen")
        .onAppear { saveOwner.present() }
        .onDisappear { retireSave() }
        .onChange(of: app.activeProfile.runtimeAuthorityID) { replaceRuntime() }
        .task {
            if model == nil {
                let created = TMDBKeyModel(http: app.http)
                created.onSaved = { app.reloadDiscovery() }   // reload in place, no relaunch (UX-03)
                model = created
            }
        }
    }

    private func retireSave() {
        saveOwner.invalidate()
        model?.retireAttempt()
    }

    private func replaceRuntime() {
        saveOwner.runtimeChanged()
        model?.retireAttempt()
    }
}
