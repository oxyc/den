import SwiftUI

/// Settings → OMDb key. Enter your BYO OMDb key (free at omdbapi.com); Den validates it and stores it
/// in the Keychain. Powers the IMDb / Rotten Tomatoes / Metacritic ratings — TMDB works without it.
struct OMDbKeyView: View {
    @Environment(AppModel.self) private var app
    @State private var model: OMDbKeyModel?
    @State private var saveOwner = ValidatedKeySaveOwner()

    var body: some View {
        SettingsScreen("OMDb Key",
                       description: "OMDb adds IMDb, Rotten Tomatoes, and Metacritic ratings on detail "
                           + "pages (free key at omdbapi.com). It's stored in the Keychain. Without it, "
                           + "Den shows TMDB ratings only.") {
        Form {
            Section("OMDb API key") {
                if let model {
                    SecureInputRow(prompt: "Your OMDb API key",
                                   text: Binding(get: { model.key }, set: {
                                       saveOwner.inputChanged()
                                       model.retireAttempt()
                                       model.key = $0
                                   }))
                        .accessibilityIdentifier("omdb_key_field")
                    PrimaryActionButton(title: "Save & validate") {
                        saveOwner.start(app: app, credential: .omdb, fieldValue: model.key) { lease in
                            await model.save(lease: lease)
                        }
                    }
                    .accessibilityIdentifier("omdb_key_save")
                    switch model.phase {
                    case .validating:
                        StatusRow.working("Checking with OMDb…", id: "omdb_key_validating")
                    case .valid:
                        StatusRow.success("Saved — ratings are enabled.", id: "omdb_key_valid")
                    case .invalid(let message):
                        StatusRow.failure(message, id: "omdb_key_invalid")
                    case .idle:
                        EmptyView()
                    }
                }
            }
        }
        }
        .accessibilityIdentifier("omdb_key_screen")
        .onAppear { saveOwner.present() }
        .onDisappear { retireSave() }
        .onChange(of: app.activeProfile.runtimeAuthorityID) { replaceRuntime() }
        .task {
            if model == nil {
                let created = OMDbKeyModel(http: app.http)
                created.onSaved = { app.reloadRatings() }   // rebuild ratings in place, no relaunch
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
