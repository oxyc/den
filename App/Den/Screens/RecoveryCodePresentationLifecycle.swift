import DenKit
import Foundation
import SwiftUI

struct LibraryJoinDeviceIdentity {
    let client: InboxClient
    let name: String
    let deviceID: String
}

/// Maps the four lifecycle signals wired by `RecoveryCodeView` to the one presentation action each must perform.
/// Keeping the mapping here makes Back, tab, scene and authority cleanup part of the tested production wiring.
enum RecoveryCodePresentationLifecycle {
    enum EndReason: CaseIterable, Equatable, Sendable { case screen, tab, background, authorityReplacement }
    enum Action: Equatable, Sendable {
        case resume, end(EndReason), replaceAuthority, ignore

        func perform(resume: () -> Void, end: (EndReason) -> Void) {
            switch self {
            case .resume: resume()
            case .end(let reason): end(reason)
            case .replaceAuthority:
                end(.authorityReplacement)
                resume()
            case .ignore: break
            }
        }
    }

    static func screen(isPresented: Bool) -> Action {
        isPresented ? .resume : .end(.screen)
    }

    static func tab(settingsSelected: Bool) -> Action {
        settingsSelected ? .resume : .end(.tab)
    }

    static func scene(_ phase: ScenePhase) -> Action {
        switch phase {
        case .active: .resume
        case .background: .end(.background)
        case .inactive: .ignore
        @unknown default: .ignore
        }
    }

    static let authorityReplacement = Action.replaceAuthority
}

/// The exact production seam used by both Settings views' SwiftUI lifecycle hooks. Tests drive these methods rather
/// than reconstructing the mapper's `Action`, so a missing or miswired Back/tab/scene/authority callback fails at
/// the same handler the views call.
@MainActor
struct LibraryJoinPresentationHooks {
    let resume: () -> Void
    let end: (RecoveryCodePresentationLifecycle.EndReason) -> Void

    func screenVisibilityChanged(isPresented: Bool) {
        perform(RecoveryCodePresentationLifecycle.screen(isPresented: isPresented))
    }

    func routerSelectionChanged(_ selection: String) {
        perform(RecoveryCodePresentationLifecycle.tab(settingsSelected: selection == Router.settingsTag))
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        perform(RecoveryCodePresentationLifecycle.scene(phase))
    }

    func authorityReplaced() {
        perform(RecoveryCodePresentationLifecycle.authorityReplacement)
    }

    private func perform(_ action: RecoveryCodePresentationLifecycle.Action) {
        action.perform(resume: resume, end: end)
    }
}

/// Owns one presentation's potentially durable library join. Cancellation is only a request: `LibraryLogSync.join`
/// can already be inside its Keychain/move commit when a view leaves. The lease therefore has two deliberately
/// different fences:
///
/// - `isCurrent` protects every operation before the durable join and every later UI publication.
/// - `reconcileCommittedLinks()` finishes only the exact device records captured before a successful join. It does
///   not depend on the presentation still existing, because those credentials hold the library key that was moved.
///
/// A changed record is a replacement owner's state and is never removed. There is no retry or polling here; each
/// explicit attempt owns one task and preserves the existing pairing/join request count.
@MainActor
final class LibraryJoinOperationOwner {
    private let testForgetLink: (@MainActor (String) async -> Void)?

    init(forgetLink: (@MainActor (String) async -> Void)? = nil) {
        testForgetLink = forgetLink
    }

    @MainActor
    final class Lease {
        fileprivate weak var owner: LibraryJoinOperationOwner?
        fileprivate let generation: UInt64
        fileprivate let currentAuthority: @MainActor () -> Bool
        fileprivate let forgetLink: @MainActor (String) async -> Void

        let profile: ProfileSession
        let runtimeAuthorityID: String
        let sync: LibraryLogSync
        let links: CompanionLinks
        let linksID: ObjectIdentifier
        let pairedDevices: [CompanionLinks.Device]

        fileprivate init(owner: LibraryJoinOperationOwner, generation: UInt64, app: AppModel,
                         links: CompanionLinks) {
            self.owner = owner
            self.generation = generation
            profile = app.activeProfile
            runtimeAuthorityID = profile.runtimeAuthorityID
            sync = app.librarySync!
            self.links = links
            linksID = ObjectIdentifier(links)
            pairedDevices = links.devices.filter(\.isPaired)

            let exactProfile = profile
            let exactSync = sync
            let exactAuthority = runtimeAuthorityID
            currentAuthority = { [weak app, weak exactProfile, weak exactSync] in
                guard let app, let exactProfile, let exactSync else { return false }
                return app.activeProfile === exactProfile
                    && exactProfile.runtimeAuthorityID == exactAuthority
                    && app.librarySync === exactSync
            }

            if let testing = owner.testForgetLink {
                forgetLink = testing
            } else {
                let http = app.http
                forgetLink = { key in
                    _ = await InboxClient(http: http, baseURL: DenEdge.baseURL()).forget(inboxKey: key)
                    _ = await LibraryBackup(client: SyncClient(http: http, baseURL: DenEdge.baseURL()), inboxKey: key)
                        .forget()
                }
            }
        }

        var isCurrent: Bool {
            owner?.generation == generation && owner?.currentLinksID == linksID
                && currentAuthority() && !Task.isCancelled
        }

        /// Complete the credential side of an already-committed library move. Equality includes the link key,
        /// direction and identity fields, so a replacement record reusing the same inbox credential is preserved.
        func reconcileCommittedLinks() async {
            // An unstructured task does not inherit the canceled presentation task's cancellation state. Once the
            // join commits, this bounded cleanup must finish even when Back/background supplied the cancellation.
            await Task { @MainActor [links, pairedDevices, forgetLink] in
                for expected in pairedDevices {
                    guard links.devices.contains(expected) else { continue }
                    links.remove(expected.inboxKey)
                    await forgetLink(expected.inboxKey)
                }
            }.value
        }

        /// File the host credential produced by a committed pairing join. A record created by a replacement
        /// presentation wins; an identical already-filed credential is safe to finish identifying.
        func reconcileCommittedHost(inboxKey: String, name: String, deviceID: String?, linkKey: Data,
                                    identity: LibraryJoinDeviceIdentity?) async {
            await Task { @MainActor [links] in
                if let existing = links.devices.first(where: { $0.inboxKey == inboxKey }) {
                    guard existing.isOutgoing, existing.linkKey == linkKey.base64EncodedString() else { return }
                } else {
                    links.addHost(inboxKey: inboxKey, name: name, deviceID: deviceID, linkKey: linkKey)
                }
                if let identity {
                    await links.syncOutgoingIdentity(for: inboxKey, using: identity.client,
                                                     name: identity.name, deviceID: identity.deviceID)
                }
            }.value
        }
    }

    fileprivate var generation: UInt64 = 0
    fileprivate var currentLinksID: ObjectIdentifier?
    private var task: Task<Void, Never>?
    private(set) var isRunning = false

    static func authorizationID(app: AppModel, links: CompanionLinks) -> String {
        guard app.activeProfile.mode == .owner, let sync = app.librarySync else { return "unavailable" }
        return "\(app.activeProfile.runtimeAuthorityID):\(ObjectIdentifier(sync)):\(ObjectIdentifier(links))"
    }

    /// Replaces any earlier presentation attempt and starts only with a complete exact authority snapshot.
    @discardableResult
    func start(app: AppModel, links: CompanionLinks,
               operation: @escaping @MainActor (Lease) async -> Void) -> Bool {
        invalidate()
        guard app.activeProfile.mode == .owner, app.librarySync != nil else { return false }
        let expected = generation
        let lease = Lease(owner: self, generation: expected, app: app, links: links)
        currentLinksID = ObjectIdentifier(links)
        isRunning = true
        task = Task { @MainActor [weak self] in
            await operation(lease)
            guard let self, self.generation == expected else { return }
            self.task = nil
            self.isRunning = false
        }
        return true
    }

    func invalidate() {
        generation &+= 1
        task?.cancel()
        task = nil
        currentLinksID = nil
        isRunning = false
    }
}
