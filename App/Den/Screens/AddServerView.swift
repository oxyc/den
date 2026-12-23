import DenKit
import SwiftUI

/// Drives the real Settings "Connect" action (M2-08): authenticate against the server, persist
/// it, and report success/failure — replacing the former no-op `Button("Connect"){}`.
@MainActor
@Observable
final class AddServerModel {
    enum Phase: Equatable { case idle, connecting, connected(String), failed(String) }
    private(set) var phase: Phase = .idle

    private let connector: ServerConnector
    private let store: ServerStore
    private var generation: UInt64 = 0
    private var activeGeneration: UInt64?

    init(http: any HTTPClient, store: ServerStore) {
        self.connector = ServerConnector(http: http)
        self.store = store
    }

    /// `secret` is the Jellyfin password or the Plex token.
    func connect(kind: ConnectedServer.Kind, urlString: String, username: String, secret: String) async {
        guard let url = URL(string: urlString), url.scheme?.hasPrefix("http") == true else {
            phase = .failed("Enter a valid http(s) server URL.")
            return
        }
        generation &+= 1
        let token = generation
        activeGeneration = token
        phase = .connecting
        do {
            let server: ConnectedServer
            switch kind {
            case .jellyfin:
                server = try await connector.connectJellyfin(url: url, username: username, password: secret)
            case .plex:
                server = try await connector.connectPlex(url: url, token: secret)
            }
            guard accepts(token) else { return }
            guard store.save(server) else {
                phase = .failed("Den couldn’t save this server in Keychain. Your previous server is unchanged; try again.")
                return
            }
            phase = .connected(server.url.host ?? urlString)
        } catch {
            guard accepts(token) else { return }
            phase = .failed(DenErrorCopy.message(for: error))
        }
    }

    func cancel() {
        activeGeneration = nil
        generation &+= 1
        phase = .idle
    }

    func remove(_ kind: ConnectedServer.Kind) {
        if store.remove(kind) {
            phase = .idle
        } else {
            phase = .failed("Den couldn’t remove this server from Keychain. It remains connected; try again.")
        }
    }

    private func accepts(_ token: UInt64) -> Bool { activeGeneration == token && !Task.isCancelled }
}

/// Settings → Jellyfin/Plex servers (closes the M2 own-library usability gap). Matched titles
/// play from your own library first (SPEC). Tokens are stored in the Keychain (CC-07).
struct AddServerView: View {
    @Environment(AppModel.self) private var app
    @State private var model: AddServerModel?
    @State private var kind: ConnectedServer.Kind = .jellyfin
    @State private var serverURL = ""
    @State private var username = ""
    @State private var secret = ""   // Jellyfin password OR Plex token
    @State private var quickConnect: QuickConnectModel?
    private let connectionTaskName = "settings.server.connection"
    /// Server awaiting a remove confirmation.
    @State private var pendingRemove: ConnectedServer.Kind?

    private func quickConnectModel() -> QuickConnectModel {
        if let quickConnect { return quickConnect }
        let model = QuickConnectModel(http: app.http, store: app.serverStore)
        quickConnect = model
        return model
    }

    private var canConnect: Bool {
        serverURL.hasPrefix("http") && !secret.isEmpty
            && (kind == .plex || !username.isEmpty)
    }

    var body: some View {
        SettingsScreen("Servers",
                       description: "Matched titles play from your library first — instant, no rate limits.") {
        Form {
            if !app.serverStore.servers.isEmpty {
                Section("Connected") {
                    ForEach(app.serverStore.servers) { server in
                        HStack {
                            Label(server.kind.rawValue.capitalized,
                                  systemImage: server.kind == .jellyfin ? "play.tv" : "play.rectangle.on.rectangle")
                            Text(server.url.host ?? server.url.absoluteString).foregroundStyle(.secondary)
                            Spacer()
                            Button(role: .destructive) { pendingRemove = server.kind } label: {
                                Image(systemName: "trash")
                            }
                            .accessibilityLabel("Remove \(server.kind.rawValue.capitalized) server")
                            .accessibilityIdentifier("remove_server_\(server.kind.rawValue)")
                        }
                    }
                }
            }

            heldServers

            // Primary path: code login — no typed URL credentials needed.
            Section("Connect a server") {
                ForEach(ConnectedServer.Kind.allCases, id: \.self) { serverKind in
                    SelectRow(serverKind.rawValue.capitalized, isSelected: kind == serverKind) { kind = serverKind }
                        .accessibilityIdentifier("server_kind_\(serverKind.rawValue)")
                }
                TextInputRow(prompt: "https://jellyfin.local:8096", text: $serverURL)
                    .accessibilityIdentifier("server_url_field")
                PrimaryActionButton(title: kind == .jellyfin ? "Quick Connect (6-digit code)" : "Link with Plex (PIN)") {
                    guard let url = URL(string: serverURL) else { return }
                    let requestKind = kind
                    replaceConnection(using: .quick) {
                        if requestKind == .jellyfin {
                            await quickConnectModel().jellyfinQuickConnect(url: url)
                        } else {
                            await quickConnectModel().plexLink(url: url, clientID: "den-tvos")
                        }
                    }
                }
                .disabled(!serverURL.hasPrefix("http"))
                .accessibilityIdentifier("quick_connect_button")
            }

            quickConnectStatus

            // Secondary fallback: type credentials. The fields live in one VStack (one Form row) so they
            // stack tightly, instead of separate rows each padded by the Form's generous row spacing.
            Section("Or enter credentials manually") {
                VStack(spacing: 14) {
                    if kind == .jellyfin {
                        TextInputRow(prompt: "Username", text: $username)
                            .accessibilityIdentifier("server_username_field")
                        SecureInputRow(prompt: "Password", text: $secret)
                            .accessibilityIdentifier("server_secret_field")
                    } else {
                        SecureInputRow(prompt: "Plex token", text: $secret)
                            .accessibilityIdentifier("server_secret_field")
                    }
                }
                .listRowBackground(Color.clear)
                .settingsRowInset()
                PrimaryActionButton(title: "Connect") {
                    let requestKind = kind
                    let requestURL = serverURL
                    let requestUsername = username
                    let requestSecret = secret
                    replaceConnection(using: .manual) {
                        await model?.connect(kind: requestKind, urlString: requestURL,
                                             username: requestUsername, secret: requestSecret)
                    }
                }
                .disabled(!canConnect)
                .accessibilityIdentifier("connect_server_button")

                manualStatus
            }

        }
        }
        .accessibilityIdentifier("add_server_screen")
        .task { if model == nil { model = AddServerModel(http: app.http, store: app.serverStore) } }
        .onDisappear { cancelConnection() }
        .onChange(of: app.activeProfile.runtimeAuthorityID) { cancelConnection() }
        .confirmDelete($pendingRemove, title: "Remove server?",
                       message: { "Remove your \($0.rawValue.capitalized) server? Titles will stop playing "
                           + "from your own library." },
                       perform: { model?.remove($0) })
    }

    /// Servers another device connected that this TV hasn't taken, said in a footer band (a status, not a button).
    @ViewBuilder private var heldServers: some View {
        let held = app.serverStore.held
        if !held.isEmpty {
            Section {} footer: {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(ConnectedServer.Kind.allCases.filter { held[$0] != nil }, id: \.self) { kind in
                        if let server = held[kind] { Text(Self.heldNote(kind, server)) }
                    }
                }
                .accessibilityIdentifier("held_servers")
            }
        }
    }

    static func heldNote(_ kind: ConnectedServer.Kind, _ server: ServerStore.HeldServer) -> String {
        let host = URL(string: server.url)?.host ?? server.url
        let name = kind.rawValue.capitalized
        return server.rejected
            ? "The \(name) server another of your devices connected (\(host)) turned down its sign-in on this TV. "
                + "Connect it here to use it."
            : "The \(name) server another of your devices connected (\(host)) couldn't be reached from this TV yet. "
                + "Den tries again later."
    }

    @ViewBuilder private var quickConnectStatus: some View {
        switch quickConnect?.phase {
        case .requesting:
            Section {
                DestructiveActionButton(title: "Cancel") { cancelConnection() }
                    .accessibilityIdentifier("quick_connect_cancel")
            } header: {
                StatusRow.working("Requesting a connection code…", id: "quick_connect_requesting")
            }
        case .waiting(let code):
            Section {
                DestructiveActionButton(title: "Cancel") { cancelConnection() }
                    .accessibilityIdentifier("quick_connect_cancel")
            } header: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Enter this code on your device:").font(.caption).foregroundStyle(.secondary)
                    UserCodeDisplay(code, id: "quick_connect_code")
                    StatusRow.working("Waiting for approval…", id: "quick_connect_waiting")
                }
                .textCase(nil)
            }
        case .connected(let host):
            Section { StatusRow.success("Connected to \(host)", id: "quick_connect_connected") }
        case .failed(let failure):
            Section {
                PrimaryActionButton(title: "Retry") { retryQuickConnect() }
                    .accessibilityIdentifier("quick_connect_retry")
                Button("Cancel") { cancelConnection() }
                    .accessibilityIdentifier("quick_connect_cancel")
            } header: {
                StatusRow.failure(failure.message, id: "quick_connect_failed_\(failure.kind.rawValue)")
            }
        case .idle, .none:
            EmptyView()
        }
    }

    @ViewBuilder private var manualStatus: some View {
        switch model?.phase {
        case .connecting:
            StatusRow.working("Connecting…", id: "server_connecting")
        case .connected(let host):
            StatusRow.success("Connected to \(host)", id: "server_connected")
        case .failed(let message):
            StatusRow.failure(message, id: "server_failed")
        case .idle, .none:
            EmptyView()
        }
    }

    private func cancelConnection() {
        app.activeProfile.runtime.cancelTask(named: connectionTaskName)
        model?.cancel()
        quickConnect?.cancel()
    }

    private enum ConnectionMode { case quick, manual }

    private func replaceConnection(using mode: ConnectionMode, operation: @escaping @MainActor () async -> Void) {
        app.activeProfile.runtime.cancelTask(named: connectionTaskName)
        switch mode {
        case .quick: model?.cancel()
        case .manual: quickConnect?.cancel()
        }
        app.activeProfile.runtime.replaceTask(named: connectionTaskName) { _ in await operation() }
    }

    private func retryQuickConnect() {
        guard let quickConnect else { return }
        replaceConnection(using: .quick) { await quickConnect.retry() }
    }
}
