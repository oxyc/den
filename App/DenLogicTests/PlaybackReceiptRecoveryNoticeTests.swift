import DenKit
import Foundation
import Testing
@testable import Den

@MainActor
@Suite("Playback receipt recovery presentation")
struct PlaybackReceiptRecoveryNoticeTests {
    @Test("a delayed old start and completion cannot publish any replacement presentation state")
    func delayedReplacementStart() throws {
        let host = TVPlaybackReceiptRecoveryHost()
        host.activate(authority: "profile-a/runtime-1")
        let oldAttempt = try #require(host.begin(authority: "profile-a/runtime-1"))

        host.activate(authority: "profile-b/runtime-2")
        #expect(host.visibleState(authority: "profile-b/runtime-2") == .idle)
        #expect(host.begin(authority: "profile-a/runtime-1") == nil,
                "a delayed old runtime must not restart its notice after replacement")

        let replacement = try #require(host.begin(authority: "profile-b/runtime-2"))
        host.resolve(.empty, retry: false, for: oldAttempt)
        #expect(host.state == .pending,
                "even an old outcome that resolves to idle must not clear replacement presentation")

        host.resolve(.pending(.transport), retry: false, for: replacement)
        #expect(host.state == .failed)
    }

    @Test("authority invalidation retires failed and recovered notices")
    func terminalNoticeRetirement() throws {
        let host = TVPlaybackReceiptRecoveryHost()
        host.activate(authority: "profile-a/runtime-1")
        let failed = try #require(host.begin(authority: "profile-a/runtime-1"))
        host.resolve(.pending(.durableReadback), retry: false, for: failed)
        #expect(host.state == .failed)

        host.activate(authority: "profile-a/runtime-2")
        #expect(host.state == .idle)

        let recovered = try #require(host.begin(authority: "profile-a/runtime-2"))
        host.resolve(.completed, retry: true, for: recovered)
        #expect(host.state == .recovered)

        host.activate(authority: "profile-b/runtime-1")
        #expect(host.state == .idle)
    }

    @Test("selected profile locale drives visible copy and the VoiceOver announcement")
    func selectedLocaleCopy() {
        let spanish = Locale(identifier: InterfaceLanguage.spanish.localeIdentifier)
        let swedish = Locale(identifier: InterfaceLanguage.swedish.localeIdentifier)

        #expect(PlaybackReceiptRecoveryNotice.message(for: .failed, locale: spanish)
                == "No se pudo actualizar el progreso de reproducción. La finalización sigue pendiente.")
        #expect(PlaybackReceiptRecoveryNotice.message(for: .recovered, locale: swedish)
                == "Visningsförloppet har uppdaterats.")
        #expect(PlaybackReceiptRecoveryNotice.retryHint(locale: spanish)
                == "Intenta actualizar el progreso de reproducción una vez")
    }

    @Test("tvOS standing notices occupy one collision-free lane above transient toasts")
    func standingNoticeLayout() {
        #expect(TVStandingNoticeLayout.spacing > 0)
        #expect(TVStandingNoticeLayout.bottomClearance >= 250)
        #expect(ProfileApprovalRefreshNotice.bottomClearance > TVStandingNoticeLayout.bottomClearance)
    }
}
