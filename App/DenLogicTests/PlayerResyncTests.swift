import AetherEngine
import DenKit
import Foundation
import Testing
import UIKit
@testable import Den

private actor ResyncOutcomeGate {
    private var nextID = 0
    private var waiters: [Int: CheckedContinuation<PlayerResyncOutcome, Never>] = [:]

    var count: Int { nextID }

    func wait() async -> PlayerResyncOutcome {
        let id = nextID
        nextID += 1
        return await withCheckedContinuation { waiters[id] = $0 }
    }

    func resolve(_ id: Int, with outcome: PlayerResyncOutcome) {
        waiters.removeValue(forKey: id)?.resume(returning: outcome)
    }
}

@MainActor
@Suite("Manual A/V re-sync ownership")
struct PlayerResyncTests {
    private let english = Locale(identifier: "en_US")

    private struct ManualLocaleExpectation {
        let locale: Locale
        let started: String
        let succeeded: String
        let transient: String
        let terminal: String
        let retry: String
    }

    private struct SubtitleLocaleExpectation {
        let locale: Locale
        let started: String
        let succeeded: String
        let failed: String
    }

    private func model(_ stub: StubBackend) async -> PlayerModel {
        let model = PlayerModel(candidates: [URL(string: "https://x/a.mkv")!], makeBackend: { _ in stub })
        await model.start()
        stub.reportedState = .playing
        stub.reportedFirstFrame = true
        await model.refreshState(generation: model.generation)
        return model
    }

    private func waitFor(_ expected: Int, in gate: ResyncOutcomeGate) async {
        for _ in 0..<100 {
            if await gate.count >= expected { break }
            await Task.yield()
        }
        #expect(await gate.count == expected)
    }

    private func action(named title: String, in elements: [UIMenuElement]) -> UIAction? {
        for element in elements {
            if let action = element as? UIAction, action.title == title { return action }
            if let menu = element as? UIMenu, let found = action(named: title, in: menu.children) {
                return found
            }
        }
        return nil
    }

    private func expectMenuTitle(_ subtitle: String, audioVideo: String,
                                 host: PlayerHostController) throws {
        let action = try #require(action(named: subtitle, in: host.transportBarCustomMenuItems))
        #expect(action.title == subtitle)
        #expect(PlayerResyncLocalization.text("Re-sync audio & video", locale: host.locale) == audioVideo)
    }

    private func subtitleLocaleExpectations() -> [SubtitleLocaleExpectation] {
        [
            SubtitleLocaleExpectation(locale: Locale(identifier: "en_US"),
                                      started: "Re-syncing subtitles with audio…",
                                      succeeded: "Subtitles re-synced · +1.5s",
                                      failed: "Re-sync failed: network error"),
            SubtitleLocaleExpectation(locale: Locale(identifier: "es_ES"),
                                      started: "Resincronizando los subtítulos con el audio…",
                                      succeeded: "Subtítulos resincronizados · +1,5s",
                                      failed: "Error de resincronización: error de red"),
            SubtitleLocaleExpectation(locale: Locale(identifier: "sv_SE"),
                                      started: "Synkroniserar om undertexter med ljudet…",
                                      succeeded: "Undertexter har synkroniserats om · +1,5s",
                                      failed: "Omsynkroniseringen misslyckades: nätverksfel"),
        ]
    }

    @Test("the production Aether URL reopen reports terminal failure and can retry", .timeLimit(.minutes(1)))
    func aetherURLReopenFailureAndRetry() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "Den/Resources/sample.mkv")
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "den-resync-\(UUID().uuidString)", directoryHint: .isDirectory)
        let media = directory.appending(path: "sample.mkv")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: media)
        let backend = try AetherBackend()
        defer {
            backend.stop()
            try? FileManager.default.removeItem(at: directory)
        }
        #expect(await backend.load(url: media, headers: nil, startAt: 0))

        try FileManager.default.removeItem(at: media)
        #expect(await backend.resync() == .failed(terminal: true))
        guard case .failed = backend.state else {
            Issue.record("the real URL reload did not publish its terminal player error")
            return
        }

        try FileManager.default.copyItem(at: fixture, to: media)
        #expect(await backend.resync() == .succeeded)
    }

    @Test("a terminal URL reopen failure has one accessible recovery and retry succeeds")
    func terminalFailureAndRetry() async {
        let stub = StubBackend(kind: .universal)
        let model = await model(stub)
        stub.resyncOperation = {
            stub.reportedState = .failed("controlled URL reopen failure")
            return .failed(terminal: true)
        }

        await model.resyncAudioVideo(locale: english)

        #expect(model.errorMessage == "Couldn’t re-sync audio & video. Retry, or pick another source.")
        #expect(model.canRetryResync)
        #expect(model.toastMessage == nil, "the terminal recovery must not be duplicated by a failure toast")

        let retryGate = ResyncOutcomeGate()
        stub.resyncOperation = { await retryGate.wait() }
        let retry = Task { await model.resyncAudioVideo(locale: english) }
        await waitFor(1, in: retryGate)
        await model.refreshState(generation: model.generation) // may still observe the previous terminal state
        stub.reportedState = .playing
        await retryGate.resolve(0, with: .succeeded)
        await retry.value

        #expect(model.errorMessage == nil)
        #expect(model.canRetryResync == false)
        #expect(model.toastMessage == "Audio & video re-synced")
        #expect(stub.calls.filter { $0 == "resync" }.count == 2)
    }

    @Test("notices, terminal recovery and Retry follow live profile locale changes")
    func profileLocaleReplacement() async {
        let stub = StubBackend(kind: .universal)
        let model = await model(stub)
        let expectations = [
            ManualLocaleExpectation(locale: Locale(identifier: "en_US"),
                                    started: "Re-syncing audio & video…", succeeded: "Audio & video re-synced",
                                    transient: "Couldn’t re-sync audio & video. Try again.",
                                    terminal: "Couldn’t re-sync audio & video. Retry, or pick another source.",
                                    retry: "Retry re-sync"),
            ManualLocaleExpectation(locale: Locale(identifier: "es_ES"),
                                    started: "Resincronizando audio y vídeo…",
                                    succeeded: "Audio y vídeo resincronizados",
                                    transient: "No se pudieron resincronizar el audio y el vídeo. Inténtalo de nuevo.",
                                    terminal: "No se pudieron resincronizar el audio y el vídeo. Reinténtalo o elige otra fuente.",
                                    retry: "Reintentar la resincronización"),
            ManualLocaleExpectation(locale: Locale(identifier: "sv_SE"),
                                    started: "Synkroniserar om ljud och bild…",
                                    succeeded: "Ljud och bild har synkroniserats om",
                                    transient: "Det gick inte att synkronisera om ljud och bild. Försök igen.",
                                    terminal: "Det gick inte att synkronisera om ljud och bild. Försök igen eller välj en annan källa.",
                                    retry: "Försök synka om igen"),
        ]

        let gate = ResyncOutcomeGate()
        stub.resyncOperation = { await gate.wait() }
        let request = Task { await model.resyncAudioVideo(locale: expectations[0].locale) }
        await waitFor(1, in: gate)
        #expect(model.toastMessage == expectations[0].started)

        model.refreshResyncLocalization(locale: expectations[1].locale)
        #expect(model.toastMessage == expectations[1].started,
                "the held operation must redraw without being restarted")
        await gate.resolve(0, with: .succeeded)
        await request.value
        #expect(model.toastMessage == expectations[1].succeeded,
                "completion must read the live locale, not the initiating locale")

        model.refreshResyncLocalization(locale: expectations[2].locale)
        #expect(model.toastMessage == expectations[2].succeeded,
                "an already-visible result remains semantic through profile replacement")

        stub.resyncOperation = { .failed(terminal: false) }
        await model.resyncAudioVideo(locale: expectations[0].locale)
        #expect(model.toastMessage == expectations[0].transient)
        model.refreshResyncLocalization(locale: expectations[1].locale)
        #expect(model.toastMessage == expectations[1].transient)

        stub.resyncOperation = { .failed(terminal: true) }
        await model.resyncAudioVideo(locale: expectations[0].locale)
        #expect(model.errorMessage == expectations[0].terminal)
        model.refreshResyncLocalization(locale: expectations[2].locale)
        #expect(model.errorMessage == expectations[2].terminal)
        #expect(PlayerView.retryResyncTitle(locale: expectations[2].locale) == expectations[2].retry)
    }

    @Test("tvOS re-sync menus follow live profile locale changes")
    func resyncMenuProfileLocaleReplacement() throws {
        let host = PlayerHostController(engine: try AetherEngine(), meta: PlayerMeta(),
                                        locale: Locale(identifier: "en_US"),
                                        onShowStreams: nil, onShowDetails: nil, onExit: {})
        let picked = PlayerHost.ExternalSub(
            id: "os-3444233", language: "en",
            url: URL(string: "https://subs.example/subtitle/3444233.srt")!
        )
        host.onResync = { _ in .failed(.service) }
        host.setSubtitleResyncSource(.init(
            streamID: 0, streamURL: URL(string: "https://stream.example/release.mkv")!,
            releaseIdentity: "release"
        ))
        host.setSubtitleOptions(external: [picked], allowedLanguages: [], maxPerLanguage: 3)
        host.beginSidecarSelection(picked, candidates: [picked])

        try expectMenuTitle("Re-sync with audio", audioVideo: "Re-sync audio & video", host: host)
        host.setLocale(Locale(identifier: "es_ES"))
        try expectMenuTitle("Resincronizar con el audio", audioVideo: "Resincronizar audio y vídeo", host: host)
        host.setLocale(Locale(identifier: "sv_SE"))
        try expectMenuTitle("Synkronisera om med ljudet", audioVideo: "Synkronisera om ljud och bild", host: host)
        #expect(host.subtitleChoice == .external("os-3444233"),
                "menu relocalization must preserve the selected subtitle authority")
    }

    @Test("subtitle re-sync notices follow live profile locale changes")
    func subtitleResyncNoticeProfileLocaleReplacement() throws {
        let subtitle = PlayerHost.ExternalSub(
            id: "os-3444233", language: "en",
            url: URL(string: "https://subs.example/subtitle/3444233.srt")!
        )
        let request = PlayerHost.SubtitleResyncRequest(
            sessionID: UUID(), sourceGeneration: 1,
            source: .init(streamID: 0, streamURL: URL(string: "https://stream.example/release")!,
                          releaseIdentity: "release"),
            audioStreamIndex: 2, subtitle: subtitle, sequence: 1, contentKey: "tv-1-s1e1"
        )
        let model = PlayerModel(candidates: [])
        let suite = "PlayerResyncTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let expectations = subtitleLocaleExpectations()

        model.showResyncNotice(.subtitleProgress, locale: expectations[0].locale)
        #expect(model.toastMessage == expectations[0].started)
        model.refreshResyncLocalization(locale: expectations[1].locale)
        #expect(model.toastMessage == expectations[1].started)

        PlayerView.publishSubtitleResync(
            .synced(url: subtitle.url, viaSparse: false, offset: 1.5),
            request: request, model: model, locale: expectations[1].locale, defaults: defaults
        )
        #expect(model.toastMessage == expectations[1].succeeded)
        model.refreshResyncLocalization(locale: expectations[2].locale)
        #expect(model.toastMessage == expectations[2].succeeded)

        PlayerView.publishSubtitleResync(
            .failed(.network), request: request, model: model,
            locale: expectations[2].locale, defaults: defaults
        )
        #expect(model.toastMessage == expectations[2].failed)
        model.refreshResyncLocalization(locale: expectations[0].locale)
        #expect(model.toastMessage == expectations[0].failed)
    }

    @Test("every production subtitle failure reason is localized without raw service tokens")
    func subtitleFailureReasonsAreLocalized() {
        let locales = [Locale(identifier: "en_US"), Locale(identifier: "es_ES"), Locale(identifier: "sv_SE")]
        let reasons: [PlayerHost.SubtitleResyncFailureReason] = [
            .invalidSubtitleURL, .network, .alignment, .referenceUnavailable,
            .serviceUnavailable, .http(502), .service,
        ]
        let expected = [
            ["invalid subtitle URL", "network error", "subtitle alignment failed",
             "reference subtitle unavailable", "re-sync service unavailable",
             "server error (HTTP 502)", "re-sync service error"],
            ["URL de subtítulos no válida", "error de red", "falló la alineación de subtítulos",
             "subtítulo de referencia no disponible", "servicio de resincronización no disponible",
             "error del servidor (HTTP 502)", "error del servicio de resincronización"],
            ["ogiltig undertextadress", "nätverksfel", "undertextjusteringen misslyckades",
             "referensundertexten är inte tillgänglig", "omsynkroniseringstjänsten är inte tillgänglig",
             "serverfel (HTTP 502)", "fel i omsynkroniseringstjänsten"],
        ]

        for (localeIndex, locale) in locales.enumerated() {
            for (reasonIndex, reason) in reasons.enumerated() {
                #expect(PlayerResyncLocalization.subtitleFailure(reason, locale: locale)
                    == expected[localeIndex][reasonIndex])
            }
        }
    }

    @Test("the watchdog publishes the same terminal recovery before the reload returns")
    func watchdogSeesTerminalFailureFirst() async {
        let stub = StubBackend(kind: .universal)
        let model = await model(stub)
        let gate = ResyncOutcomeGate()
        stub.resyncOperation = { await gate.wait() }
        let request = Task { await model.resyncAudioVideo(locale: english) }
        await waitFor(1, in: gate)

        stub.reportedState = .failed("controlled URL reopen failure")
        await model.refreshState(generation: model.generation)
        #expect(model.canRetryResync)
        #expect(model.toastMessage == nil)

        await gate.resolve(0, with: .failed(terminal: true))
        await request.value
        #expect(model.errorMessage == "Couldn’t re-sync audio & video. Retry, or pick another source.")
        #expect(model.toastMessage == nil)
    }

    @Test("a rapid newer re-sync suppresses an older late failure")
    func rapidOverlap() async {
        let stub = StubBackend(kind: .universal)
        let model = await model(stub)
        let gate = ResyncOutcomeGate()
        stub.resyncOperation = { await gate.wait() }
        let first = Task { await model.resyncAudioVideo(locale: english) }
        await waitFor(1, in: gate)
        let second = Task { await model.resyncAudioVideo(locale: english) }
        await waitFor(2, in: gate)

        await gate.resolve(1, with: .succeeded)
        await second.value
        await gate.resolve(0, with: .failed(terminal: true))
        await first.value

        #expect(model.errorMessage == nil)
        #expect(model.canRetryResync == false)
        #expect(model.toastMessage == "Audio & video re-synced")
    }

    @Test("source replacement and player exit suppress late re-sync outcomes")
    func replacementAndExit() async {
        let stub = StubBackend(kind: .universal)
        let model = await model(stub)
        let gate = ResyncOutcomeGate()
        stub.resyncOperation = { await gate.wait() }
        let replaced = Task { await model.resyncAudioVideo(locale: english) }
        await waitFor(1, in: gate)
        await model.load(index: 0)
        await gate.resolve(0, with: .failed(terminal: true))
        await replaced.value
        #expect(model.errorMessage == nil)

        let leaving = Task { await model.resyncAudioVideo(locale: english) }
        await waitFor(2, in: gate)
        model.stop()
        await gate.resolve(1, with: .failed(terminal: true))
        await leaving.value
        #expect(model.errorMessage == nil)
        #expect(model.canRetryResync == false)
    }
}
