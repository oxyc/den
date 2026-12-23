import DenKit
import SwiftUI

/// First launch of a build with no Den server (`DenServerChoice.needsSetup`): connect to the household's den-edge, or
/// go on without one, either to Settings › Plugins to add a source plugin by its address or straight to Home. Shown
/// before the app's model is built, so a server chosen here is the one everything starts with. Every state keeps the
/// address field and the two ways on focusable, so Menu never lands on an empty screen.
struct ServerSetupView: View {
    enum Outcome: Equatable {
        case connected
        case addPlugin
        case withoutServer
    }

    @State private var model: DenServerSetupModel
    private let finish: (Outcome) -> Void

    init(model: DenServerSetupModel, finish: @escaping (Outcome) -> Void) {
        _model = State(initialValue: model)
        self.finish = finish
    }

    var body: some View {
        SettingsScreen(String(localized: "Connect to your Den"), description: String(localized: """
            Enter the address of your Den server. It keeps your library in step across your devices and lets you \
            link a phone or another TV.
            """)) {
            Form {
                Section {
                    TextInputRow(prompt: "den.example.com", text: $model.address)
                        .accessibilityIdentifier("server_setup_address")
                    phaseRows
                } footer: {
                    Text("Use the address you reach den-edge at, such as den.example.com or 192.168.1.10:8094.")
                }

                Section {
                    Button {
                        model.decline()
                        finish(.addPlugin)
                    } label: {
                        Label("Add a source plugin", systemImage: "puzzlepiece.extension")
                    }
                    .accessibilityIdentifier("server_setup_add_plugin")
                    Button {
                        model.decline()
                        finish(.withoutServer)
                    } label: {
                        Label("Continue without a server", systemImage: "arrow.right.circle")
                    }
                    .accessibilityIdentifier("server_setup_skip")
                } header: {
                    Text("No server?")
                } footer: {
                    Text("""
                        Den then keeps its library on this Apple TV. Browse with a TMDB key or Plex and Jellyfin, \
                        and add source plugins by their address. Linking devices needs a server, which you can add \
                        later in Settings › Advanced.
                        """)
                }
            }
        }
        .accessibilityIdentifier("server_setup_screen")
    }

    @ViewBuilder private var phaseRows: some View {
        switch model.phase {
        case .editing:
            PrimaryActionButton(title: String(localized: "Connect")) { connect() }
                .disabled(!model.canConnect)
                .accessibilityIdentifier("server_setup_connect")
        case .checking:
            StatusRow.working(String(localized: "Checking the server…"), id: "server_setup_checking")
            Button(String(localized: "Cancel")) { model.cancel() }
                .accessibilityIdentifier("server_setup_cancel")
        case .failed(let failure):
            StatusRow.failure(DenServerSetupCopy.message(for: failure), id: "server_setup_failed")
            PrimaryActionButton(title: String(localized: "Try again")) { connect() }
                .disabled(!model.canConnect)
                .accessibilityIdentifier("server_setup_retry")
        case .connected:
            StatusRow.success(String(localized: "Connected."), id: "server_setup_connected")
        }
    }

    private func connect() {
        Task {
            if await model.connect() != nil { finish(.connected) }
        }
    }
}
