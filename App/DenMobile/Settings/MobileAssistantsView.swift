import DenLibraryClient
import SwiftUI

enum MobileAssistantRefreshIntent: CaseIterable {
    case initial
    case user
    case foreground
    case mutationReadback

    enum SyncMode: Equatable { case none, fresh, foreground }

    var syncMode: SyncMode {
        switch self {
        case .initial, .mutationReadback: .none
        case .user: .fresh
        case .foreground: .foreground
        }
    }
    var supersedes: Bool { self != .initial }
}

/// Owner-only administration of assistant grants held in the active encrypted library.
struct MobileAssistantsView: View {
    let session: PairedLibrarySession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var connections: [PairedAssistantConnection]?
    @State private var pendingRevocation: PairedAssistantConnection?
    @State private var notice: String?
    @State private var loadFailed = false
    @State private var loadLease = AssistantPermissionsLoadLease()

    var body: some View {
        List {
            if let handoff = AssistantOnboardingHandoff.url {
                Section {
                    Link(destination: handoff) {
                        Label("Connect assistants on the web", systemImage: "safari")
                    }
                    .accessibilityIdentifier("mobile_assistant_onboarding_handoff")
                    Text(LocalizedStringKey(
                        "In a browser linked to this household, open Settings › Assistants to connect, review, or "
                        + "disconnect Claude or ChatGPT."
                    ))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let notice {
                Section {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(MobileTheme.accent)
                    Button("Retry", systemImage: "arrow.clockwise") {
                        Task { await load(.user) }
                    }
                    .disabled(loadLease.isLoading)
                    .accessibilityIdentifier("mobile_assistant_authority_retry")
                }
            }
            Section {
                if let connections {
                    if connections.isEmpty {
                        ContentUnavailableView(
                            "No assistant library permissions",
                            systemImage: "sparkles",
                            description: Text("Assistant library permissions created on Den Web will appear here.")
                        )
                    } else {
                        ForEach(connections) { connection in
                            VStack(alignment: .leading, spacing: 8) {
                                Label(clientName(connection), systemImage: "sparkles")
                                    .font(.headline)
                                Text(capabilitySummary(connection))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Text(stateSummary(connection))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .swipeActions {
                                if connection.isRevocable {
                                    Button("Revoke", systemImage: "trash", role: .destructive) {
                                        pendingRevocation = connection
                                    }
                                }
                            }
                            .contextMenu {
                                if connection.isRevocable {
                                    Button("Revoke assistant", systemImage: "trash", role: .destructive) {
                                        pendingRevocation = connection
                                    }
                                }
                            }
                            .accessibilityIdentifier("mobile_assistant_\(connection.id.prefix(8))")
                        }
                    }
                } else if !loadFailed {
                    ProgressView("Checking assistants…")
                }
            } footer: {
                Text(LocalizedStringKey(
                    "This screen shows durable library permissions. Search-only assistant sessions are managed "
                    + "on Den Web. Revoke a permission to stop it changing or reading this library, or asking a "
                    + "TV to play."
                ))
            }
        }
        .navigationTitle("Assistants")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load(.user) }
        .task { await load(.initial) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await load(.foreground) } }
        }
        .onChange(of: session.canManageDevices) { _, canManage in
            if !canManage {
                loadLease.retire()
                dismiss()
            }
        }
        .onDisappear { loadLease.retire() }
        .confirmationDialog(
            "Revoke this assistant?",
            isPresented: Binding(
                get: { pendingRevocation != nil },
                set: { if !$0 { pendingRevocation = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingRevocation
        ) { connection in
            Button("Revoke \(clientName(connection))", role: .destructive) {
                Task { await revoke(connection) }
            }
        } message: { connection in
            Text("\(clientName(connection)) will no longer be able to use this Den library.")
        }
    }

    private func load(_ intent: MobileAssistantRefreshIntent) async {
        let authority = ObjectIdentifier(session)
        guard let ticket = loadLease.begin(authority: authority, supersede: intent.supersedes) else { return }
        defer { loadLease.finish(ticket) }
        switch intent.syncMode {
        case .none: break
        case .fresh: await session.synchronize()
        case .foreground: await session.synchronizeWithForeground()
        }
        guard !Task.isCancelled, loadLease.owns(ticket, authority: authority) else { return }
        let refreshed = await session.assistantConnections()
        guard !Task.isCancelled, loadLease.owns(ticket, authority: authority) else { return }
        if let refreshed {
            connections = refreshed
            notice = nil
            loadFailed = false
        } else {
            notice = "Assistant authority is unavailable. Refresh when the household is online."
            loadFailed = true
        }
    }

    private func revoke(_ connection: PairedAssistantConnection) async {
        pendingRevocation = nil
        if await session.revokeAssistant(connection.id) {
            await load(.mutationReadback)
        } else {
            notice = "The revocation could not be saved. Refresh and try again."
        }
    }

    private func clientName(_ connection: PairedAssistantConnection) -> String {
        let trimmed = connection.client?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Unknown assistant" : trimmed
    }

    private func capabilitySummary(_ connection: PairedAssistantConnection) -> String {
        var labels: [String] = []
        if connection.capabilities.contains(.changeLibrary) { labels.append("Change library") }
        if connection.capabilities.contains(.readLibrary) { labels.append("Read watchlist and history") }
        if connection.capabilities.contains(.playOnTV) { labels.append("Play on TV") }
        return labels.joined(separator: " · ")
    }

    private func stateSummary(_ connection: PairedAssistantConnection) -> String {
        if connection.states == [.active] { return "Active" }
        if connection.states.allSatisfy({ $0 == .revoked }) { return "Revoked" }
        if connection.states.contains(.malformed) || connection.states.contains(.newer) { return "Refused on this device" }
        if connection.states.contains(.expired) { return "Expired" }
        return connection.states.map(\.rawValue).sorted().joined(separator: " · ").capitalized
    }
}
