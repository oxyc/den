import DenKit
import Foundation

/// What a linked device left on den-edge.
extension AppModel {
    /// Links made with a six-character code are retired (issue #12, phase 3a): den-edge no longer carries their
    /// messages, and Den Web reads only the record log. Each one's inbox, shared plugins and settings, and the
    /// library backup filed under it are erased, then the link goes. One den-edge didn't confirm stays, and the
    /// next launch tries again.
    func retireSixCharacterLinks(_ links: CompanionLinks) async {
        for key in links.unpairedKeys {
            guard await forgetLink(key) else { continue }
            links.remove(key)
            DenLog.shared.info(.pairing, "a six-character link was retired and its data erased")
        }
    }

    /// Unlinking a device: erase what its link left on den-edge — its inbox, the plugins and settings shared with
    /// it, and any backup filed under it — so it can't read or add to them. False when den-edge didn't confirm.
    @discardableResult
    func forgetLink(_ inboxKey: String) async -> Bool {
        let inbox = await InboxClient(http: http, baseURL: DenEdge.baseURL()).forget(inboxKey: inboxKey)
        let backup = await LibraryBackup(client: SyncClient(http: http, baseURL: DenEdge.baseURL()), inboxKey: inboxKey)
            .forget()
        return inbox && backup
    }
}
