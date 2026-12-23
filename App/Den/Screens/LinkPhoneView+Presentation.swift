import DenKit
import Foundation
import SwiftUI

extension LinkPhoneView {
    /// What to do with a code: open the web page and scan it, or, with no web page in the build, type it.
    @ViewBuilder func codeInstructions(_ code: Pairing.Code) -> some View {
        if let webPage, let pairingURL = pairingURL(code) {
            Text("On your phone or computer open **\(webPage)** and scan this code, or type it:")
                .font(.caption).foregroundStyle(.secondary)
            QRCodeView(pairingURL)
                .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 8)
        } else {
            Text("On the other device, open Den on the web and type this code:")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Codes are exchanged through den-edge, so a build without one can't link anything: say so, and point at
    /// Advanced, where a server of their own is set.
    var noServerSection: some View {
        Section {
            NavigationLink(value: SettingsRoute.advanced) {
                Label("Use your own server", systemImage: "server.rack")
            }
            .accessibilityIdentifier("link_no_server")
        } header: {
            Text("Link a device").font(.headline).textCase(nil)
        } footer: {
            Text("Linking needs a Den server, and this copy of Den has none. Add your own den-edge in "
                 + "Settings › Advanced.")
        }
    }

    /// A listed device by the name it gave, or by its kind when it gave none.
    static func deviceName(_ device: LibraryDevices.Device) -> String {
        device.name ?? (device.kind == "tv" ? "Apple TV" : "Browser")
    }

    /// Den on the web, as shown in copy: host and port when there is one — no scheme noise. The port matters: the
    /// den-edge may sit on a non-default port such as :8443, and the address without it is some other service.
    /// Nil when the build names no Den on the web.
    var webPage: String? {
        guard let page = DenEdge.companionBaseURL() else { return nil }
        guard let host = page.host else { return page.absoluteString }
        return host + (page.port.map { ":\($0)" } ?? "")
    }

    /// The QR payload puts the code in the fragment, which a browser never sends to a server. Nil when the
    /// build names no Den on the web.
    func pairingURL(_ code: Pairing.Code) -> String? {
        guard let page = DenEdge.companionBaseURL() else { return nil }
        var components = URLComponents(url: page, resolvingAgainstBaseURL: false)
        components?.path = "/"
        components?.fragment = "pair=\(code.nameplate)\(code.secret)"
        return components?.url?.absoluteString ?? page.absoluteString
    }

    static func symbol(for name: String?) -> String {
        guard let name else { return "iphone" }
        if name.contains("Apple TV") { return "appletv" }
        if name.contains("iPad") || name.contains("tablet") { return "ipad" }
        if name.contains("Mac") || name.contains("Chromebook") { return "laptopcomputer" }
        if name.contains("PC") { return "desktopcomputer" }
        if name.contains("iPhone") || name.contains("phone") { return "iphone" }
        return "globe"
    }

    static func joinFailure(_ outcome: PairingClient.JoinOutcome) -> String {
        switch outcome {
        case .mistyped: "That isn't a whole code: it's 12 letters and digits."
        case .expired: "That code expired or doesn't exist. Get a new one on the other TV."
        case .claimed: "Another device used that code first. Get a new one on the other TV."
        case .throttled: "Too many tries. Wait a few minutes, then try again."
        case .failed, .joined: "The code didn't match, or the other TV didn't allow this one."
        }
    }
}
