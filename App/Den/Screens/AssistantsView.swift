import DenKit
import DenLibraryClient
import SwiftUI

/// Settings › Linked devices › Assistants. The assistants (Claude, ChatGPT) allowed to change this library while no Den
/// is open, or to read its watchlist and history, or to play on the TV, from the library's sealed grants, read and play rows (den-spec
/// wire/assistant-v1.md §5, §15) — not from den-edge — with a revoke for each. A revoked connection is refused on every
/// device that reads the rows, and on this TV at once.
struct AssistantsView: View {
    private enum FocusedRow: Hashable { case handoff, retry }

    @Environment(AppModel.self) private var app
    @State private var connections: [PairedAssistantConnection]?
    @State private var pendingRevoke: PairedAssistantConnection?
    @State private var revokeFailed = false
    @State private var loadFailed = false
    @State private var loadLease = AssistantPermissionsLoadLease()
    @FocusState private var focusedRow: FocusedRow?

    private var syncAuthority: ObjectIdentifier? { app.librarySync.map(ObjectIdentifier.init) }
    private var loading: Bool { loadLease.isLoading }

    var body: some View {
        SettingsScreen("Assistants",
                       description: "Assistants you've allowed to change your library — add to or take off the "
                                  + "watchlist, mark seen, rate — or to read your watchlist and history. Revoke one to "
                                  + "stop it on every device.") {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Connect assistants on the web", systemImage: "safari")
                        Text(LocalizedStringKey(
                            "In a browser linked to this household, open Settings › Assistants to connect, "
                            + "review, or disconnect Claude or ChatGPT."
                        ))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if let url = AssistantOnboardingHandoff.url {
                            Text(url.absoluteString)
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(Text("Web address: \(url.absoluteString)"))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
                    .focusable()
                    .focusEffectDisabled()
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("assistant_onboarding_handoff")
                    .focused($focusedRow, equals: .handoff)
                }
                if let connections {
                    if connections.isEmpty {
                        Section {} footer: {
                            Text("No assistant has been allowed to change or read this library.").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(connections) { connection in
                        Section {
                            if connection.isRevocable {
                                DestructiveActionButton(title: "Revoke") { pendingRevoke = connection }
                                    .accessibilityIdentifier("revoke_assistant_\(connection.id.prefix(8))")
                            }
                        } header: {
                            Text(connection.client ?? "Unknown assistant")
                        } footer: {
                            Text(Self.summary(connection))
                        }
                    }
                }
                if connections == nil && !loadFailed {
                    Section {
                        ProgressView("Checking assistants…")
                    }
                }
                if loadFailed {
                    Section {
                        PrimaryActionButton(title: "Retry") { Task { await load() } }
                            .accessibilityIdentifier("retry_assistant_authority")
                            .focused($focusedRow, equals: .retry)
                            .disabled(loading)
                    } footer: {
                        Text("Assistant authority is unavailable. Retry when the household is online.")
                            .foregroundStyle(.red)
                    }
                }
                if revokeFailed {
                    Section {} footer: {
                        Text("Couldn't save the revocation to the library. This TV refuses the assistant now; try again "
                             + "so your other devices do too.").foregroundStyle(.red)
                    }
                }
            }
            .defaultFocus($focusedRow, .handoff)
        }
        .onChange(of: syncAuthority) { _, _ in
            connections = nil
            pendingRevoke = nil
            revokeFailed = false
            loadFailed = false
        }
        .task(id: syncAuthority) { await load() }
        .confirmDelete($pendingRevoke, title: "Revoke this assistant?", confirmLabel: "Revoke",
                       message: { "\($0.client ?? "It") will no longer be able to change or read your library, or play on this TV." },
                       perform: { connection in
            Task {
                revokeFailed = await app.librarySync?.revokeAssistantGrant(connection.id) != true
                await load()
            }
        })
    }

    private func load() async {
        guard let sync = app.librarySync else {
            loadFailed = true
            return
        }
        let authority = ObjectIdentifier(sync)
        guard let ticket = loadLease.begin(authority: authority) else { return }
        defer { loadLease.finish(ticket) }
        let refreshed = await sync.assistantConnections()
        guard !Task.isCancelled, app.librarySync === sync,
              loadLease.owns(ticket, authority: authority) else { return }
        if let refreshed {
            connections = PairedAssistantConnection.project(refreshed)
            loadFailed = false
        } else {
            loadFailed = true
            if connections == nil { focusedRow = .retry }
        }
    }

    /// What the connection may do and where it stands, in a line.
    static func summary(_ connection: PairedAssistantConnection) -> String {
        var parts: [String] = []
        if let value = connection.state(for: .changeLibrary) {
            parts.append("Change your library: \(state(value))")
        }
        if let value = connection.state(for: .readLibrary) {
            parts.append("Read your watchlist and history: \(state(value))")
        }
        if let value = connection.state(for: .playOnTV) { parts.append("Play on this TV: \(state(value))") }
        return parts.joined(separator: " · ")
    }

    private static func state(_ state: AssistantGrant.State) -> String {
        switch state {
        case .active: "active"
        case .expired: "expired, renewed from Den on the web while it stays connected"
        case .revoked: "revoked"
        case .newer: "made by a newer Den, refused here"
        case .malformed: "not readable, refused here"
        }
    }
}
