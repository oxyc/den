import DenKit
import SwiftUI

/// The pairing screen's first step on a phone with no Den server: connect to the household's den-edge, or keep a
/// library on this device alone. Once the server answers, the state is pointed at it (`MobileAppState.useServer`)
/// and the pairing screen moves on to linking. Every state keeps the address field and the local-library button.
struct MobileServerSetupView: View {
    let state: MobileAppState
    @State private var model = DenServerSetupModel(
        probe: DenServerProbe(http: MobileAppState.serverProbeHTTP), choice: .device
    )
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Connect to your Den").font(.largeTitle.bold())
            Text("""
                Enter the address of your Den server. It keeps your library in step across your devices and lets \
                you link this one.
                """)
                .foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("pairing_server_setup")

        VStack(alignment: .leading, spacing: 16) {
            TextField("den.example.com", text: $model.address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textContentType(.URL)
                .focused($addressFocused)
                .submitLabel(.go)
                .onSubmit { connect() }
                .padding(16)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
                .accessibilityLabel("Server address")
                .accessibilityIdentifier("pairing_server_address")

            phaseStatus

            Button(action: connect) {
                HStack {
                    if model.phase == .checking {
                        ProgressView().tint(MobileTheme.onAccent).accessibilityHidden(true)
                    }
                    Text(connectTitle).frame(maxWidth: .infinity)
                }
                .foregroundStyle(MobileTheme.onAccent)
                .frame(minHeight: 50)
            }
            .buttonStyle(.borderedProminent)
            .tint(MobileTheme.accent)
            .disabled(!model.canConnect)
            .accessibilityIdentifier("pairing_server_connect")

            if model.phase == .checking {
                Button("Cancel") { model.cancel() }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityIdentifier("pairing_server_cancel")
            }
        }
        Text("Use the address you reach den-edge at, such as den.example.com or 192.168.1.10:8094.")
            .font(.footnote)
            .foregroundStyle(.secondary)

        VStack(alignment: .leading, spacing: 8) {
            Text("No server?").font(.headline)
            Text("""
                Keep a library on this device instead, and add source add-ons by their address in \
                Settings › Add-ons. Linking devices needs a server.
                """)
                .foregroundStyle(.secondary)
        }
        Button { state.continueLocally() } label: {
            Text("Use a library on this device").frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("pairing_use_locally")
    }

    @ViewBuilder private var phaseStatus: some View {
        switch model.phase {
        case .failed(let failure):
            Label(DenServerSetupCopy.message(for: failure), systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(MobileTheme.danger)
                .accessibilityIdentifier("pairing_server_error")
        case .connected:
            Label("Connected.", systemImage: "checkmark.circle.fill")
        case .editing, .checking:
            EmptyView()
        }
    }

    private var connectTitle: LocalizedStringKey {
        switch model.phase {
        case .checking: "Checking the server…"
        case .failed: "Try again"
        case .editing, .connected: "Connect"
        }
    }

    private func connect() {
        guard model.canConnect else { return }
        addressFocused = false
        Task {
            guard let url = await model.connect() else { return }
            state.useServer(url)
        }
    }
}
