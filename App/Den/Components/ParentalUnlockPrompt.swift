import DenKit
import SwiftUI

extension View {
    /// Answers a play the limit stopped outside a detail page (`Router.blockedPlay`): an episode row, the Sources
    /// screen, Play on TV. The same prompt answers a deep link or linked-device open the policy refused
    /// (`Router.blockedOpen`). On a Kid, the Owner PIN approves the title for that Kid on every device
    /// (`AppModel.approveBlockedTitle`) and the play continues; elsewhere the prompt only says why. Cancel drops it.
    func parentalUnlockPrompt(router: Router, app: AppModel) -> some View {
        modifier(ParentalUnlockPrompt(router: router, app: app))
    }
}

private struct ParentalUnlockPrompt: ViewModifier {
    let router: Router
    let app: AppModel
    @State private var pin = ""
    @State private var notice: String?
    /// The approval is being written: the alert stays down until it answers.
    @State private var approving = false

    private var isBlocked: Bool { router.blockedPlay != nil || router.blockedOpen != nil }
    private var approvesForKid: Bool { app.offersOwnerTitleApproval }

    func body(content: Content) -> some View {
        content
            // The buttons clear the held play themselves: the binding's setter runs as the alert dismisses, which
            // could drop the route before Allow read it.
            .alert("Blocked by parental controls", isPresented: Binding(get: { isBlocked && !approving }, set: { _ in })) {
                if approvesForKid {
                    SecureField("Owner PIN", text: $pin)
                        .accessibilityIdentifier("parental_unlock_pin")
                    Button("Allow") { approve() }
                }
                Button("Cancel", role: .cancel) {
                    pin = ""
                    router.cancelBlockedPlay()
                    router.cancelBlockedOpen()
                }
            } message: {
                Text("“\(router.blockedPlay?.title ?? "This title")” is rated above this profile's limit, or its rating "
                     + "couldn't be checked."
                     + (approvesForKid ? " Enter the Owner PIN to allow it on this profile, on every device." : ""))
            }
            // The alert is the screen its PIN field lives on: once it is answered, drop the keyboard it built.
            .onChange(of: isBlocked) { _, blocked in if !blocked { KeyboardRelease.run() } }
            .toast($notice, accessibilityID: "parental_unlock_notice")
    }

    private func approve() {
        let entered = pin
        pin = ""
        guard let id = router.blockedPlay?.policySubjectID ?? router.blockedOpen?.id else {
            router.cancelBlockedPlay()
            router.cancelBlockedOpen()
            return
        }
        approving = true
        Task {
            defer { approving = false }
            switch await app.approveBlockedTitle(id, pin: entered) {
            case .approved:
                router.resumeBlockedPlay()
                router.resumeBlockedOpen()
            case .incorrectPIN:
                router.cancelBlockedPlay()
                router.cancelBlockedOpen()
                notice = String(localized: "Wrong PIN.")
            case .failed:
                router.cancelBlockedPlay()
                router.cancelBlockedOpen()
                notice = String(localized: "Couldn’t allow this title. Check your connection and try again.")
            }
        }
    }
}
