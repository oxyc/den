import DenKit
import DenLibraryClient
import SwiftUI

struct MobileServersView: View {
    let session: PairedLibrarySession
    @State private var kind: ConnectedServer.Kind = .jellyfin
    @State private var address = ""
    @State private var username = ""
    @State private var secret = ""
    @State private var phase = Phase.idle
    @State private var pendingRemoval: ConnectedServer.Kind?
    @State private var feedback = MobileSettingsOperationFeedback()

    private enum Phase: Equatable { case idle, connecting, connected, failed }

    var body: some View {
        Form {
            Section {
                if session.serverConnections.isEmpty {
                    ContentUnavailableView(
                        "No media servers", systemImage: "externaldrive.badge.questionmark",
                        description: Text("Connect Jellyfin or Plex to prefer releases from your own library.")
                    )
                } else {
                    ForEach(session.serverConnections) { server in
                        HStack(spacing: 12) {
                            Label(server.name, systemImage: icon(server.kind))
                            Spacer()
                            Text(server.origin).foregroundStyle(.secondary).lineLimit(1)
                            Button("Remove", systemImage: "trash", role: .destructive) {
                                pendingRemoval = server.kind
                            }
                            .labelStyle(.iconOnly)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                            .accessibilityIdentifier("mobile_remove_server_\(server.kind.rawValue)")
                        }
                    }
                }
            } header: {
                Text("Connected")
            }

            Section {
                Picker("Server", selection: $kind) {
                    ForEach(ConnectedServer.Kind.allCases, id: \.self) { value in
                        Text(name(value)).tag(value)
                    }
                }
                .pickerStyle(.segmented)
                TextField("https://server.example", text: $address)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .accessibilityIdentifier("mobile_server_url")
                if kind == .jellyfin {
                    TextField("Username", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                SecureField(kind == .jellyfin ? "Password" : "Plex token", text: $secret)
                    .textContentType(.password)
                    .privacySensitive()
                    .accessibilityIdentifier("mobile_server_secret")
                Button {
                    Task { await connect() }
                } label: {
                    if phase == .connecting { ProgressView() } else { Text("Connect") }
                }
                .disabled(!canConnect || phase == .connecting)
                .accessibilityLabel(phase == .connecting ? "Connecting" : "Connect")
                .accessibilityIdentifier("mobile_connect_server")
            } header: {
                Text("Connect a server")
            } footer: {
                Text("Credentials are sent only to that server, then synchronized inside your encrypted household library. Den never displays them again.")
            }

            if phase == .connected {
                Section { Label("Server connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            } else if phase == .failed {
                Section { Label("The server did not accept that connection.", systemImage: "exclamationmark.triangle.fill") }
            }
            MobileSettingsFailureSection(feedback: feedback)
        }
        .navigationTitle("Media Servers")
        .onAppear { presentFeedback() }
        .onDisappear { feedback.deactivate() }
        .onChange(of: session.settingsAuthorityIdentity) { _, _ in activateFeedback() }
        .confirmationDialog("Remove this server?", isPresented: removalPresented, titleVisibility: .visible) {
            Button("Remove Server", role: .destructive) {
                guard let kind = pendingRemoval else { return }
                pendingRemoval = nil
                disconnect(kind)
            }
        } message: {
            Text("Den will stop preferring releases from this server on linked devices.")
        }
    }

    private var removalPresented: Binding<Bool> {
        Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } })
    }

    private var canConnect: Bool {
        guard let url = URL(string: address), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              !secret.isEmpty else { return false }
        return kind == .plex || !username.isEmpty
    }

    private var feedbackScope: MobileSettingsOperationFeedback.Scope? {
        guard session.canManageDevices, let authority = session.settingsAuthorityIdentity else { return nil }
        return .init(library: ObjectIdentifier(session), authority: authority)
    }

    private func activateFeedback() {
        if let feedbackScope { feedback.activate(feedbackScope) } else { feedback.deactivate() }
    }

    private func presentFeedback() {
        if let feedbackScope { feedback.present(feedbackScope) } else { feedback.deactivate() }
    }

    private func disconnect(_ kind: ConnectedServer.Kind) {
        guard let scope = feedbackScope else { return }
        let ticket = feedback.begin(operation: "server.disconnect.\(kind.rawValue)", scope: scope) {
            disconnect(kind)
        }
        Task {
            let removed = await session.disconnectServer(kind)
            let absent = !session.serverConnections.contains(where: { $0.kind == kind })
            feedback.finish(
                ticket, saved: removed || absent, currentScope: feedbackScope,
                message: "Couldn’t remove this server. The current connection is still shown."
            ) { disconnect(kind) }
        }
    }

    private func connect() async {
        guard let url = URL(string: address) else { return }
        phase = .connecting
        switch await session.connectServer(kind: kind, url: url, username: username, secret: secret) {
        case .changed:
            secret = ""
            phase = .connected
        case .rejected: phase = .failed
        case .unavailable: phase = .idle
        }
    }

    private func name(_ kind: ConnectedServer.Kind) -> String { kind == .jellyfin ? "Jellyfin" : "Plex" }
    private func icon(_ kind: ConnectedServer.Kind) -> String {
        kind == .jellyfin ? "play.tv" : "play.rectangle.on.rectangle"
    }
}

struct MobileTrackersView: View {
    let session: PairedLibrarySession
    let library: LibraryModel
    @State private var phase = Phase.idle
    @State private var authorizationTask: Task<Void, Never>?
    @State private var isConfirmingDisconnect = false
    @State private var feedback = MobileSettingsOperationFeedback()

    private enum Phase: Equatable {
        case idle
        case requesting
        case waiting(PairedSimklChallenge)
        case connected
        case failed
    }

    var body: some View {
        Form {
            Section {
                if session.trackerConnections.contains(where: { $0.provider == .simkl }) {
                    Label("SIMKL connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Button("Disconnect SIMKL", role: .destructive) { isConfirmingDisconnect = true }
                        .accessibilityIdentifier("mobile_disconnect_simkl")
                } else {
                    Label("SIMKL", systemImage: "arrow.triangle.2.circlepath")
                    Button("Connect SIMKL") { beginConnection() }
                        .disabled(isBusy)
                        .accessibilityIdentifier("mobile_connect_simkl")
                }
            } header: {
                Text("Watch-history sync")
            } footer: {
                Text("SIMKL belongs to the current profile. Watch history continues to converge through Den across mobile, web and TV.")
            }

            switch phase {
            case .requesting:
                Section { ProgressView("Requesting a code…") }
            case .waiting(let challenge):
                Section {
                    Link("Open \(challenge.verificationURL.host ?? "simkl.com")", destination: challenge.verificationURL)
                    LabeledContent("Code") {
                        Text(challenge.userCode).font(.title2.monospaced().bold()).textSelection(.enabled)
                    }
                    ProgressView("Waiting for authorization…")
                    Button("Cancel", role: .cancel) { cancelConnection() }
                } header: {
                    Text("Authorize on SIMKL")
                }
                .accessibilityIdentifier("mobile_simkl_challenge")
            case .connected:
                Section { Label("SIMKL connected", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
            case .failed:
                Section { Label("SIMKL did not complete the connection. Try again.", systemImage: "exclamationmark.triangle.fill") }
            case .idle:
                EmptyView()
            }

            MobileSettingsFailureSection(feedback: feedback)
        }
        .navigationTitle("Trackers")
        .task { presentFeedback() }
        .onChange(of: session.settingsAuthorityIdentity) { _, _ in
            cancelConnection()
            activateFeedback()
        }
        .onDisappear {
            authorizationTask?.cancel()
            feedback.deactivate()
        }
        .confirmationDialog("Disconnect SIMKL?", isPresented: $isConfirmingDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) {
                disconnectSimkl()
            }
        } message: {
            Text("This profile will stop synchronizing new watch-history changes with SIMKL.")
        }
    }

    private var isBusy: Bool {
        if case .requesting = phase { return true }
        if case .waiting = phase { return true }
        return false
    }

    private var feedbackScope: MobileSettingsOperationFeedback.Scope? {
        guard let authority = session.settingsAuthorityIdentity else { return nil }
        return .init(library: ObjectIdentifier(library), authority: authority)
    }

    private func activateFeedback() {
        if let feedbackScope { feedback.activate(feedbackScope) } else { feedback.deactivate() }
    }

    private func presentFeedback() {
        if let feedbackScope { feedback.present(feedbackScope) } else { feedback.deactivate() }
    }

    private func disconnectSimkl() {
        guard let scope = feedbackScope else { return }
        let ticket = feedback.begin(operation: "tracker.disconnect.simkl", scope: scope) { disconnectSimkl() }
        Task {
            let removed = await session.disconnectSimkl(from: library)
            let absent = !session.trackerConnections.contains(where: { $0.provider == .simkl })
            feedback.finish(
                ticket, saved: removed || absent,
                currentScope: session.playbackPreferences == nil ? nil : feedbackScope,
                message: "Couldn’t disconnect SIMKL. The current connection is still shown."
            ) { disconnectSimkl() }
        }
    }

    private func beginConnection() {
        authorizationTask?.cancel()
        authorizationTask = Task {
            phase = .requesting
            guard let challenge = await session.beginSimklConnection(from: library), !Task.isCancelled else {
                if !Task.isCancelled { phase = .failed }
                return
            }
            phase = .waiting(challenge)
            let result = await session.completeSimklConnection(challenge, from: library)
            guard !Task.isCancelled else { return }
            phase = result == .changed ? .connected : .failed
        }
    }

    private func cancelConnection() {
        authorizationTask?.cancel()
        authorizationTask = nil
        phase = .idle
    }
}
