import DenKit
import Observation
import SwiftUI

@MainActor
@Observable
final class AccessTokenModel {
    enum Phase: Equatable { case idle, saved, failed(String) }

    var clientID: String
    var clientSecret: String
    private(set) var phase: Phase = .idle
    private let secure: any SecureStore

    init(secure: any SecureStore = AppSecrets.secureStore, clientID: String? = nil,
         clientSecret: String? = nil) {
        self.secure = secure
        let current = AppSecrets.accessCredentials(secure: secure)
        self.clientID = clientID ?? current?.id ?? ""
        self.clientSecret = clientSecret ?? current?.secret ?? ""
    }

    /// Treats the two legacy Keychain items as one logical edit. If the second write is refused, the first is
    /// restored before failure is reported; a failed snapshot is never mistaken for an absent credential.
    func save() {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        switch AccessCredentialMutation.apply(
            to: secure, id: .set(id.isEmpty ? nil : id), secret: .set(secret.isEmpty ? nil : secret)
        ) {
        case .readFailed:
            phase = .failed("Den couldn’t read your current Access token from Keychain. Nothing was changed; try again.")
        case .writeFailed:
            phase = .failed(Self.saveFailure)
        case .rollbackFailed:
            phase = .failed("Den couldn’t save the complete Access token or restore its previous ID. "
                + "Keychain needs attention before retrying.")
        case .saved:
            phase = .saved
        }
    }

    private static let saveFailure =
        "Den couldn’t save the complete Access token in Keychain. Your previous token is unchanged; try again."
}

/// Settings → Advanced (M5-05): the genuine power-user residue — the player engine (informational),
/// the den-edge backend URL, and Diagnostics. Video quality, content filtering, and parental controls
/// now live at the top level (Playback / Content); Advanced stays for what a normal user never touches.
struct AdvancedSettingsView: View {
    @AppStorage(DenEdge.customKey) private var useCustomEdge = false
    @AppStorage(DenEdge.storageKey) private var denEdgeURL = ""
    @AppStorage("den.oledBlack") private var oledBlack = false
    @AppStorage("den.disableSeekPreviews") private var disableSeekPreviews = false
    // Filled from the Keychain once the screen appears: an `@State` initial value is evaluated on every init
    // of this view, and each would be a Keychain read.
    @State private var accessModel: AccessTokenModel?

    var body: some View {
        SettingsScreen("Advanced") {
        Form {
            Section {
                Toggle("True black background (OLED)", isOn: $oledBlack)
                    .accessibilityIdentifier("oled_toggle")
            } header: {
                Text("Appearance")
            } footer: {
                Text("Use a pure-black background for deeper contrast on OLED displays.")
            }

            Section {
                Toggle("Use a custom server", isOn: $useCustomEdge)
                    .accessibilityIdentifier("den_edge_custom_toggle")
                if useCustomEdge {
                    TextInputRow(prompt: "https://your-den-edge.example", text: $denEdgeURL)
                        .accessibilityIdentifier("den_edge_url_field")
                }
            } header: {
                Text("Backend")
            } footer: {
                Text(Self.backendFooter(custom: useCustomEdge,
                                        builtIn: DenServerConfiguration.current.isConfigured))
            }

            Section {
                if let accessModel {
                    SecureInputRow(prompt: "Client ID", text: Binding(
                        get: { accessModel.clientID }, set: { accessModel.clientID = $0 }
                    ))
                    .accessibilityIdentifier("access_id_field")
                    SecureInputRow(prompt: "Client secret", text: Binding(
                        get: { accessModel.clientSecret }, set: { accessModel.clientSecret = $0 }
                    ))
                    .accessibilityIdentifier("access_secret_field")
                    PrimaryActionButton(title: "Save") { accessModel.save() }
                        .accessibilityIdentifier("access_save")
                    switch accessModel.phase {
                    case .saved:
                        StatusRow.success("Saved.", id: "access_saved")
                    case .failed(let message):
                        StatusRow.failure(message, id: "access_failed")
                    case .idle:
                        EmptyView()
                    }
                }
            } header: {
                Text("Away from home")
            } footer: {
                Text("The Cloudflare Access service token that lets an Apple TV in another home reach your "
                    + "plugins. Enter it once; it syncs through your library.")
            }

            Section {
                Toggle("Seek previews", isOn: Binding(get: { !disableSeekPreviews },
                                                      set: { disableSeekPreviews = !$0 }))
                    .accessibilityIdentifier("seek_previews_toggle")
            } header: {
                Text("Playback")
            } footer: {
                Text("Thumbnails while paused and scrubbing. The player engine reads keyframes over a "
                     + "second connection, so the source must allow two connections. Applies to the next "
                     + "thing you play.")
            }

            Section {
                NavigationLink(value: SettingsRoute.diagnostics) {
                    Label("Diagnostics", systemImage: "stethoscope")
                }
            }
        }
        }
        .accessibilityIdentifier("advanced_settings")
        .task {
            // Once per screen: coming back from Diagnostics must not overwrite what is being typed.
            if accessModel == nil { accessModel = AccessTokenModel() }
        }
        .onChange(of: useCustomEdge) { _, _ in refreshFailureDestination() }
        .onChange(of: denEdgeURL) { _, _ in refreshFailureDestination() }
    }

    /// A build with no server of its own has nothing to fall back to, so the copy never promises one.
    private static func backendFooter(custom: Bool, builtIn: Bool) -> String {
        switch (custom, builtIn) {
        case (true, true):
            "Point Den at your own self-hosted den-edge (pairing, phone companion, and search). "
                + "Leave off to use Den’s built-in server."
        case (true, false):
            "Point Den at your own self-hosted den-edge (pairing, phone companion, and search)."
        case (false, true):
            "Den uses its built-in server for pairing, the phone companion, and search. "
                + "Turn this on only if you self-host den-edge."
        case (false, false):
            "This copy of Den has no built-in server, so pairing, the phone companion, and sync are off. "
                + "Turn this on to use your own den-edge."
        }
    }

    private func refreshFailureDestination() {
        guard !AppEnvironment.current.isTestRun, DenEdge.isConfigured() else { return }
        FailureAudit.configure(baseURL: DenEdge.baseURL(), platform: .appleTv)
    }
}
