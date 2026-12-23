import SwiftUI

/// Settings → Content Warnings key. Enter your BYO doesthedogdie.com key (free at
/// doesthedogdie.com/api); Den validates it and stores it in the Keychain. Powers the Detail-page
/// content warnings — everything else works without it.
struct ContentWarningsKeyView: View {
    @Environment(AppModel.self) private var app
    @State private var model: ContentWarningsKeyModel?
    @State private var saveOwner = ValidatedKeySaveOwner()

    var body: some View {
        SettingsScreen("Content Warnings",
                       description: "doesthedogdie.com adds crowdsourced content warnings — a dog dies, "
                           + "flashing lights, and ~100 more — to detail pages (free key at "
                           + "doesthedogdie.com/api). It's stored in the Keychain.") {
        Form {
            Section("doesthedogdie.com API key") {
                if let model {
                    SecureInputRow(prompt: "Your doesthedogdie.com API key",
                                   text: Binding(get: { model.key }, set: {
                                       saveOwner.inputChanged()
                                       model.retireAttempt()
                                       model.key = $0
                                   }))
                        .accessibilityIdentifier("ddd_key_field")
                    PrimaryActionButton(title: "Save & validate") {
                        saveOwner.start(app: app, credential: .contentWarnings, fieldValue: model.key) { lease in
                            await model.save(lease: lease)
                        }
                    }
                    .accessibilityIdentifier("ddd_key_save")
                    switch model.phase {
                    case .validating:
                        StatusRow.working("Checking with doesthedogdie…", id: "ddd_key_validating")
                    case .valid:
                        StatusRow.success("Saved — content warnings are enabled.", id: "ddd_key_valid")
                    case .invalid(let message):
                        StatusRow.failure(message, id: "ddd_key_invalid")
                    case .idle:
                        EmptyView()
                    }
                }
            }
        }
        }
        .accessibilityIdentifier("ddd_key_screen")
        .onAppear { saveOwner.present() }
        .onDisappear { retireSave() }
        .onChange(of: app.activeProfile.runtimeAuthorityID) { replaceRuntime() }
        .task {
            if model == nil {
                let created = ContentWarningsKeyModel(http: app.http)
                created.onSaved = { app.reloadContentWarnings() }   // rebuild warnings in place, no relaunch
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
