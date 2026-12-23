import DenKit
import Foundation

/// The record log's wiring (Den Web P2): the library, episode progress and settings it keeps in step, and what
/// schedules a sync.
extension AppModel {
    /// The devices that hold the library, as the record log's `devices` group lists them.
    var libraryDevices: LibraryDevices? {
        profileLibrarySessions?.householdDevices ?? librarySync?.devices
    }

    /// Off in a test run: no network, and no log state carried between test runs.
    func makeLibrarySync(isTestRun: Bool) -> LibraryLogSync {
        // Settings another device changed land here: republish the preferences, and rebuild whatever an API key
        // that changed feeds, as the companion inbox's key messages do. A SIMKL token is checked with SIMKL before
        // Settings calls it connected, and a changed key is announced.
        let http = self.http
        let defaults = AppEnvironment.current.defaultsSuite
        let secure = secureStore
        let devices = LibraryDevices(defaults: defaults,
                                     libraryID: { isTestRun ? nil : RouteResolver.libraryKeys()?.id },
                                     secure: secure,
                                     deviceIdentity: deviceIdentity)
        let settings = SettingsLogBridge(defaults: defaults, secure: secure,
                                         scope: .automaticHousehold, addons: addonStore,
                                         servers: serverStore,
                                         checkServer: { try await ServerConnector(http: http).check($0) },
                                         trust: TrustedKeyStore(defaults: AppEnvironment.current.defaultsSuite),
                                         devices: devices,
                                         onApplied: { [weak self] changedKeys in
            guard let self else { return }
            // This bridge is the household/legacy Owner log. A sync completing while Kid or Visitor is active
            // must update Owner's retained preferences, never reload the active profile's private namespace.
            ownerPreferences.reload()
            parentalControls.reload()
            if let notice = SettingsLogBridge.notice(for: changedKeys) { credentialNotice = notice }
            if changedKeys.contains("tmdb") { reloadDiscovery() }
            if changedKeys.contains("omdb") { reloadRatings() }
            if changedKeys.contains("doesthedogdie") { reloadContentWarnings() }
            if changedKeys.contains("simkl") { Task { await self.simklAccount.verify() } }
        })
        let librarySync = LibraryLogSync(library: library, episodes: episodeProgress, settings: settings, http: http,
                                         statePath: isTestRun ? nil : LibraryLogSync.statePath(),
                                         secure: secure, defaults: defaults,
                                         deviceIdentity: deviceIdentity, wireVersion: 5)
        RouteResolver.observeUpdateRequired { [weak librarySync] libraryID, minimum in
            await librarySync?.rememberUpdateRequired(minimum, for: libraryID)
        }
        #if DEBUG
        if isTestRun, ProcessInfo.processInfo.arguments.contains("--assistant-list-recovers") {
            var calls = 0
            librarySync.assistantConnectionsFixture = {
                calls += 1
                return calls == 1 ? nil : AssistantConnections()
            }
        }
        #endif
        librarySync.devices = devices
        librarySync.beforeSync = { await settings.retryHeldServers() }
        configureTrackerDelivery(librarySync, http: http)
        configureLibraryFormat(librarySync)
        librarySync.onRecoveryNotice = { [weak self] notice in self?.credentialNotice = notice }
        configureDownloads(librarySync)
        parentalControls.onChange = { [weak librarySync] in librarySync?.scheduleSync() }
        library.onChange = { [weak librarySync] in librarySync?.scheduleSync() }
        episodeProgress.onChange = { [weak librarySync] in librarySync?.scheduleSync() }
        let outbox = pushOutbox
        episodeProgress.onTrackerEvents = { events in
            Task {
                do {
                    await outbox.enqueueEvents(try events.flatMap { try $0.pushes(current: $0.after) })
                } catch {
                    DenLog.shared.error(.library,
                                        "Tracker policy rejected an event; persisted journal retained for retry")
                }
            }
        }
        addonStore.onSaved = { [weak librarySync] in librarySync?.scheduleSync() }
        devices.pendingAddons = { [weak self] in self?.addonStore.pending.map(\.absoluteString) ?? [] }
        return librarySync
    }

    /// Settings › About's format value and the standing notice.
    private func configureLibraryFormat(_ librarySync: LibraryLogSync) {
        librarySync.onKeyReset = { TopShelfSnapshotStore.shared.clear() }
        librarySync.onFormat = { [weak self, weak librarySync] format, profiles in
            guard let self else { return }
            let profileTopologyPresent = switch profiles {
            case .absent: false
            case .valid, .invalid: true
            }
            let status = LibraryFormatStatus(format: format, resetUnknown: librarySync?.heldMove == true,
                                             profileTopologyPresent: profileTopologyPresent)
            if libraryFormat != status { libraryFormat = status }
            // The household turned out to be split into profiles, with no remote gate having said so: its activity
            // now has to go to the profile libraries, which only the persistent sessions open.
            // A coordinator may already exist for the legacy Owner/Visitor switcher when the split commits while
            // the app is running. It still points at the household log, which now refuses profile-owned rows.
            if profileTopologyPresent, profileLibrarySessions == nil {
                activateProfilesAfterConfigRefresh(householdProfileAware: true)
            }
        }
        librarySync.onHeldRemovals = { [weak self] held in
            guard let self, simklAccount.heldRemovals != held else { return }
            simklAccount.heldRemovals = held
        }
    }

    /// Approve the SIMKL removals the person was shown; the next delivery pass decides them. False when the list
    /// changed meanwhile, which is then shown again.
    @discardableResult
    func approveSimklRemovals(_ held: HeldRemovals) async -> Bool {
        guard let librarySync, await librarySync.approveHeldRemovals(held) else { return false }
        simklAccount.heldRemovals = HeldRemovals()
        return true
    }

    /// Wire profile authorization and device naming for the durable Hearth downloads observer.
    private func configureDownloads(_ librarySync: LibraryLogSync) {
        let queue = downloads
        queue.pollingAllowed = { [weak self] in self?.canManageDownloads == true }
        queue.deviceName = { [weak librarySync] id in
            librarySync?.devices?.devices.first { $0.id == id }?.name
        }
    }

    private func configureTrackerDelivery(_ librarySync: LibraryLogSync, http: any HTTPClient) {
        librarySync.tracker = { connection in
            guard connection.provider == TrackerID.simkl.rawValue else { return nil }
            let token = connection.token
            return SimklTracker(client: SimklClient(httpClient: http, clientID: AppSecrets.simklClientID),
                                token: { token })
        }
    }
}
