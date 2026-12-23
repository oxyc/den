import DenKit
import Foundation
import Observation

/// Drives Settings › Linked devices (EPIC-companion-phone / COMP-06): this TV hosts a pairing (den-spec pairing
/// v1) through den-edge's `/pair` relay. It shows a code (text + QR), the phone or computer joins with it, and
/// once both sides have confirmed the key, the user is asked to allow the device by the name it gave — a name
/// den-edge can't change. Only then does the TV hand over the library key and the device's own link key.
@MainActor
@Observable
final class CompanionLinkModel {
    enum Phase: Equatable {
        case idle
        case code(Pairing.Code)
        /// Waiting for this TV's user to allow the named device.
        case approving(String)
        case linked
        case failed(String)
    }
    private(set) var phase: Phase = .idle

    private let client: PairingClient
    private let label: String
    private let deviceID: () -> String?
    private let libraryKey: () async -> Data?
    /// The device's credential at den-edge, the name it gave itself, and its link key.
    private let onLink: (String, String, Data) -> Void
    private var approval: CheckedContinuation<Bool, Never>?

    init(client: PairingClient, label: String = "Apple TV", deviceID: @escaping () -> String? = { nil },
         libraryKey: @escaping () async -> Data?,
         onLink: @escaping (String, String, Data) -> Void) {
        self.client = client
        self.label = label
        self.deviceID = deviceID
        self.libraryKey = libraryKey
        self.onLink = onLink
    }

    func link() async {
        guard let libraryKey = await libraryKey() else {
            DenLog.shared.error(.pairing, "pairing: no library key to hand over")
            phase = .failed("This TV's library isn't ready to share yet. Try again in a moment.")
            return
        }
        do {
            let outcome = try await client.host(
                label: label, deviceID: deviceID(), libraryKey: libraryKey,
                showCode: { [weak self] code in await self?.show(code) },
                approve: { [weak self] device in await self?.ask(device) ?? false })
            switch outcome {
            case .linked(let credential, let device, let linkKey):
                onLink(credential, device, linkKey)
                phase = .linked
            case .expired:
                phase = .failed("The code expired — get a new one.")
            case .failed:
                phase = .failed("The code didn't match. Get a new one and try again.")
            case .declined:
                phase = .idle
            }
        } catch {
            DenLog.shared.error(.pairing, "pairing failed: \(error)")
            phase = .failed(DenErrorCopy.message(for: error))
        }
    }

    /// The user's answer to "Allow …?". Only the first answer counts; leaving the screen answers no.
    func answer(_ allowed: Bool) {
        approval?.resume(returning: allowed)
        approval = nil
    }

    private func show(_ code: Pairing.Code) {
        phase = .code(code)
    }

    private func ask(_ device: String) async -> Bool {
        await withCheckedContinuation { continuation in
            approval = continuation
            phase = .approving(device)
        }
    }
}
