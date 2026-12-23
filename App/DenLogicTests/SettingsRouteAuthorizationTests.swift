import Foundation
import SwiftUI
import Testing
@testable import Den

@MainActor
@Suite("Settings route authorization")
struct SettingsRouteAuthorizationTests {
    private func authorize(_ router: Router, mode: ProfileMode, runtime: String,
                           persistentKid: Bool = false, kidSettingsAuthorized: Bool = true,
                           trackerManagementAvailable: Bool = true) {
        router.setSettingsAuthority(.init(
            runtimeAuthorityID: runtime, mode: mode, isPersistentKid: persistentKid,
            kidSettingsAuthorized: kidSettingsAuthorized,
            trackerManagementAvailable: trackerManagementAvailable
        ))
    }

    @Test("persistent Owner tracker routes are unavailable while its Web handoff remains truthful")
    func persistentOwnerTrackerPolicy() {
        let router = Router()
        authorize(router, mode: .owner, runtime: "persistent-owner",
                  trackerManagementAvailable: false)

        #expect(router.settingsDecision(for: .simkl) == .refuse(.unavailable))
        #expect(router.settingsDecision(for: .simklHeldRemovals) == .refuse(.unavailable))
        #expect(router.settingsDecision(for: .servers) == .allow)

        authorize(router, mode: .owner, runtime: "legacy-owner")
        #expect(router.settingsDecision(for: .simkl) == .allow)
    }

    @Test("Visitor personal routes open, while household routes render a refusal")
    func visitorRoutePolicy() {
        let router = Router()
        authorize(router, mode: .visitor, runtime: "visitor")

        #expect(router.settingsDecision(for: .plugins) == .refuse(.profileRole))
        #expect(router.handle(URL(string: "den://settings/plugins")!))
        #expect(router.settingsPath.count == 1)
        router.settingsPath = NavigationPath()
        router.openSettings(.plugins)
        #expect(router.selection == Router.settingsTag)
        #expect(router.settingsPath.count == 1, "programmatic refusal never opens the protected destination")
        router.settingsPath = NavigationPath()
        #expect(router.handle(URL(string: "den://settings/audioLanguage")!))
        #expect(router.settingsPath.count == 1)
    }

    @Test("routes fail closed until the shell installs a profile authority")
    func unresolvedAuthorityFailsClosed() {
        let router = Router()

        #expect(router.settingsDecision(for: .tmdbKey) == .refuse(.unavailable))
        #expect(router.handle(URL(string: "den://settings/tmdbKey")!))
        #expect(router.settingsPath.count == 1, "the destination renders a refusal while authority is unresolved")
    }

    @Test("profile replacement removes an already-open administration route")
    func replacementClearsSettingsStack() {
        let router = Router()
        authorize(router, mode: .owner, runtime: "owner")
        router.openSettings(.wakeController)
        #expect(!router.settingsPath.isEmpty)

        authorize(router, mode: .visitor, runtime: "visitor")

        #expect(router.settingsPath.isEmpty)
    }

    @Test("self-replacement preserves presentation identity but Menu and tab navigation retire it")
    func settingsPresentationGeneration() {
        let router = Router()
        authorize(router, mode: .kid, runtime: "kid-a", persistentKid: true)
        router.openSettings(.kidPolicy)
        let operationPresentation = router.settingsPresentationGeneration

        authorize(router, mode: .kid, runtime: "kid-b", persistentKid: true)
        #expect(router.settingsPath.isEmpty)
        #expect(router.settingsPresentationGeneration == operationPresentation,
                "the exact reconciliation replacement may complete durable readback")

        router.selection = AppTab.home.rawValue
        #expect(router.settingsPresentationGeneration != operationPresentation,
                "leaving Settings independently retires the old presentation")

        router.openSettings(.kidPolicy)
        let pushedPresentation = router.settingsPresentationGeneration
        router.popSelectedPath()
        #expect(router.settingsPresentationGeneration != pushedPresentation,
                "Menu/back independently retires the popped presentation")
    }

    @Test("startup/live URLs and programmatic opens hold a locked Kid route at the PIN root")
    func lockedKidSettingsRouteProducers() {
        for open in [
            { (router: Router) in _ = router.handle(URL(string: "den://settings/audioLanguage")!) },
            { (router: Router) in router.openSettings(.audioLanguage) },
        ] {
            let router = Router()
            authorize(router, mode: .kid, runtime: "kid-a", persistentKid: true,
                      kidSettingsAuthorized: false)

            open(router)

            #expect(router.selection == Router.settingsTag)
            #expect(router.settingsPath.isEmpty, "the protected destination is not constructed")
            #expect(router.pendingSettingsRoute == .audioLanguage)
        }
    }

    @Test("every personal route waits for the same Kid unlock, then the exact held route opens")
    func allPersonalRoutesUseKidGate() {
        for route in SettingsRoute.allCases where route.isPersonal {
            let router = Router()
            authorize(router, mode: .kid, runtime: "kid-a", persistentKid: true,
                      kidSettingsAuthorized: false)
            router.openSettings(route)
            #expect(router.settingsPath.isEmpty)
            #expect(router.pendingSettingsRoute == route)

            authorize(router, mode: .kid, runtime: "kid-a", persistentKid: true,
                      kidSettingsAuthorized: true)
            #expect(router.settingsPath.count == 1)
            #expect(router.pendingSettingsRoute == nil)
        }
    }

    @Test("wrong PIN/cancel, navigation away and replacement retire a held Kid route")
    func heldKidRouteRetirement() {
        let router = Router()
        authorize(router, mode: .kid, runtime: "kid-a", persistentKid: true,
                  kidSettingsAuthorized: false)
        router.openSettings(.audioLanguage)
        router.cancelPendingSettingsRoute() // wrong PIN, backgrounding or explicit cancellation
        authorize(router, mode: .kid, runtime: "kid-a", persistentKid: true,
                  kidSettingsAuthorized: true)
        #expect(router.settingsPath.isEmpty)

        authorize(router, mode: .kid, runtime: "kid-a", persistentKid: true,
                  kidSettingsAuthorized: false)
        router.openSettings(.subtitles)
        router.selection = AppTab.home.rawValue
        authorize(router, mode: .kid, runtime: "kid-a", persistentKid: true,
                  kidSettingsAuthorized: true)
        #expect(router.settingsPath.isEmpty)

        authorize(router, mode: .kid, runtime: "kid-a", persistentKid: true,
                  kidSettingsAuthorized: false)
        router.openSettings(.myServices)
        authorize(router, mode: .owner, runtime: "owner")
        authorize(router, mode: .kid, runtime: "kid-b", persistentKid: true,
                  kidSettingsAuthorized: true)
        #expect(router.settingsPath.isEmpty, "Kid -> Owner -> Kid ABA cannot publish the first Kid's route")
    }

    @Test("Kid policy is only an authorized persistent Kid route")
    func kidPolicyRoleAndPersistence() {
        let router = Router()
        authorize(router, mode: .owner, runtime: "owner")
        #expect(router.settingsDecision(for: .kidPolicy) == .refuse(.profileRole))
        authorize(router, mode: .visitor, runtime: "visitor")
        #expect(router.settingsDecision(for: .kidPolicy) == .refuse(.profileRole))
        authorize(router, mode: .kid, runtime: "preview")
        #expect(router.settingsDecision(for: .kidPolicy) == .refuse(.persistentKidRequired))
        authorize(router, mode: .kid, runtime: "persistent", persistentKid: true,
                  kidSettingsAuthorized: false)
        #expect(router.settingsDecision(for: .kidPolicy) == .holdForKidUnlock)
        authorize(router, mode: .kid, runtime: "persistent", persistentKid: true)
        #expect(router.settingsDecision(for: .kidPolicy) == .allow)
    }
}
