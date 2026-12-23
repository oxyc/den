import DenKit
import SwiftUI

/// Settings → SIMKL (TRACK-01). PIN device auth: tap Connect, enter the shown code at simkl.com/pin on
/// your phone, and Den stores the token + records what you watch. A visible link back to simkl.com is a
/// SIMKL API-compliance requirement.
struct SimklConnectView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingsScreen("SIMKL",
                       description: "SIMKL (simkl.com) syncs your watch history and records what you "
                           + "watch (optional).") {
        switch app.simklAccount.phase {
        case .connected:
            Form {
                if !app.simklAccount.heldRemovals.titles.isEmpty { heldRemovals }
                Section {
                    DestructiveActionButton(title: "Disconnect") {
                        app.simklAccount.disconnect()
                    }
                    .accessibilityIdentifier("simkl_disconnect_button")
                } header: {
                    StatusRow.success("Connected", id: "simkl_connected")
                }
            }
        case .awaitingCode(let userCode, let url):
            Form {
                Section {
                    DestructiveActionButton(title: "Cancel") {
                        app.simklAccount.cancelConnect()
                    }
                    .accessibilityIdentifier("simkl_cancel_button")
                } header: {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("On your phone, open \(url) and enter this code:")
                        UserCodeDisplay(userCode, id: "simkl_user_code")
                        StatusRow.working("Waiting for you to authorize…", id: "simkl_waiting")
                    }
                    .textCase(nil)
                }
            }
        case .checking:
            Form {
                Section {
                    DestructiveActionButton(title: "Disconnect") {
                        app.simklAccount.disconnect()
                    }
                    .accessibilityIdentifier("simkl_disconnect_button")
                } header: {
                    StatusRow.working("Checking this connection…", id: "simkl_checking")
                }
            }
        case .unverified(let why):
            // A stored token SIMKL refuses. Reconnecting fixes a revoked token; it cannot fix an API key
            // the service has stopped accepting, so the reason is shown rather than a bare "try again".
            Form {
                Section {
                    connectButton
                    DestructiveActionButton(title: "Disconnect") {
                        app.simklAccount.disconnect()
                    }
                    .accessibilityIdentifier("simkl_disconnect_button")
                } header: {
                    StatusRow.failure("SIMKL isn't accepting this connection: \(why)", id: "simkl_unverified")
                }
            }
        case .failed(let message):
            Form { Section { connectButton } header: { StatusRow.failure(message, id: "simkl_failed") } }
        case .idle:
            Form { Section { connectButton } }
        }
        }
        .accessibilityIdentifier("simkl_screen")
    }

    /// The SIMKL row's status in Settings: "Connected", or how many watchlist removals wait for approval.
    nonisolated static func status(heldRemovals count: Int) -> String {
        switch count {
        case 0: "Connected"
        case 1: "1 removal held"
        default: "\(count) removals held"
        }
    }

    /// More than 20 watchlist removals at once are held rather than sent to SIMKL (a bad import or a wiped list
    /// looks the same), until someone who has seen every one approves, on the screen this row pushes.
    private var heldRemovals: some View {
        Section {
            ConnectionStatusRow(title: "Held watchlist removals", route: .simklHeldRemovals, isActive: true,
                                activeText: "\(app.simklAccount.heldRemovals.titles.count)",
                                statusID: "simkl_held_removals_count")
        } footer: {
            Text("Den held these back instead of sending them to SIMKL, because there were so many at once. "
                 + "Open the list to check each one before approving.")
        }
    }

    private var connectButton: some View {
        PrimaryActionButton(title: "Connect SIMKL") {
            app.simklAccount.beginConnect()
        }
        .accessibilityIdentifier("simkl_connect_button")
    }
}
