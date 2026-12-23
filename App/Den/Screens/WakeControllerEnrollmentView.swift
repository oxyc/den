import DenKit
import SwiftUI

/// Settings › Linked devices › Wake controller. The Owner mints a one-use enrollment credential and moves it
/// to the controller. It lives only in this view's memory: never Keychain, UserDefaults or a log.
struct WakeControllerEnrollmentView: View {
    private enum Phase: Equatable {
        case idle, making, shown(WakeControllerEnrollment), failed(String)
    }

    @Environment(AppModel.self) private var app
    @Environment(Router.self) private var router
    @Environment(\.isPresented) private var isPresented
    @Environment(\.scenePhase) private var scenePhase
    @State private var phase: Phase = .idle
    @State private var confirming = false

    var body: some View {
        SettingsScreen("Wake controller", description: "A controller on this home's network can wake an Apple TV "
                       + "when Den receives a remote Play request. It can only wake devices on its own network and "
                       + "cannot read your library or play request.") {
            Form {
                if app.activeProfile.mode != .owner {
                    Section {} footer: { Text("Switch to the Owner profile to enroll a controller.") }
                } else {
                    content
                }
            }
        }
        .accessibilityIdentifier("wake_controller_screen")
        .alert("Create a controller credential?", isPresented: $confirming) {
            Button("Create") { Task { await enroll() } }
            Button("Cancel", role: .cancel) { confirming = false }
        } message: {
            Text("It is shown once. Anyone who sees it can operate this library's wake controller until it is revoked.")
        }
        // Leaving, changing tabs or backgrounding drops the only in-app copy of the bearer secret.
        .onChange(of: isPresented) { _, presented in if !presented { phase = .idle } }
        .onChange(of: router.selection) { _, tab in if tab != Router.settingsTag { phase = .idle } }
        .onChange(of: scenePhase) { _, newPhase in if newPhase == .background { phase = .idle } }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .shown(let enrollment):
            Section {
                HStack(alignment: .center, spacing: 36) {
                    // Keep the secret and its transfer code in one compact row. A 360-point QR plus the code and
                    // focused Done row was taller than the tvOS Form viewport, which scrolled its top into the
                    // system fade. This still gives every QR module several physical pixels at 1080p.
                    QRCodeView(enrollment.credential, size: 260)
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Scan this with your phone, or enter it exactly:")
                            .foregroundStyle(.secondary)
                        Text(Self.display(enrollment.credential))
                            .font(.system(.body, design: .monospaced))
                            .accessibilityIdentifier("wake_controller_credential")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 24)
                .padding(.bottom, 8)
                PrimaryActionButton(title: "Done") { phase = .idle }
                    .accessibilityIdentifier("wake_controller_done")
            } header: {
                Text("Scan or enter this once")
            } footer: {
                Text("On the home server, run the controller setup and choose Enroll. Enter this credential at its "
                     + "prompt. Den will forget it when you leave this screen.")
            }
        default:
            Section {
                PrimaryActionButton(title: "Create enrollment credential") { confirming = true }
                    .disabled(phase == .making)
                    .accessibilityIdentifier("wake_controller_enroll")
                if phase == .making {
                    StatusRow.working("Creating…", id: "wake_controller_making")
                }
                if case .failed(let message) = phase {
                    StatusRow.failure(message, id: "wake_controller_failed")
                }
            } footer: {
                Text("Do this once for the controller on this home's network. Other households use their own "
                     + "controller and credential; guests and assistants do not enroll controllers.")
            }
        }
    }

    private func enroll() async {
        guard app.activeProfile.mode == .owner, let keys = RouteResolver.libraryKeys() else {
            phase = .failed("This TV does not have the Owner library key.")
            return
        }
        phase = .making
        do {
            phase = .shown(try await WakeControllerClient(http: app.http, baseURL: DenEdge.baseURL(), keys: keys)
                .enroll(name: "Home Hearth"))
        } catch WakeControllerClientError.server(403) {
            phase = .failed("This TV is not allowed to enroll a controller.")
        } catch WakeControllerClientError.server(409) {
            phase = .failed("This library already has the maximum of four controllers.")
        } catch WakeControllerClientError.server(429) {
            phase = .failed("Too many attempts. Wait an hour, then try again.")
        } catch {
            phase = .failed("Couldn't create the credential. Check the connection and try again.")
        }
    }

    /// Keep the controller id and secret on separate lines so the credential is readable at TV distance.
    private static func display(_ credential: String) -> String {
        credential.replacingOccurrences(of: ".", with: ".\n")
    }
}
