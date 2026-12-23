import Foundation
import Testing
@testable import Den

@Suite("Now Playing primary-session activation")
@MainActor
struct PlaybackMediaSessionActivationTests {
    @Test("closing while audio settlement is held cannot activate retired content")
    func closeBeforeAudioSettlement() async {
        let audio = ActivationGate()
        let requests = ActivationRequests()
        let model = PlayerModel(candidates: [])
        let session = makeSession(model: model, audio: audio, requests: requests)

        session.begin(item: item("A"), model: model, nextEpisode: nil, presentationActive: true)
        #expect(session.primaryActivationState == .activating)
        session.end(for: model)
        audio.open()
        await settleTasks()

        #expect(requests.isEmpty)
        #expect(session.primaryActivationState == .idle)
        #expect(session.item == nil)
    }

    @Test("replacement owns the result even when the retired request completes last")
    func replacementReverseCompletion() async {
        let audio = ActivationGate(open: true)
        let requests = ActivationRequests()
        let first = PlayerModel(candidates: [])
        let second = PlayerModel(candidates: [])
        let session = makeSession(model: first, audio: audio, requests: requests)

        session.begin(item: item("A"), model: first, nextEpisode: nil, presentationActive: true)
        await requests.waitForCount(1)
        session.begin(item: item("B"), model: second, nextEpisode: nil, presentationActive: true)
        await requests.waitForCount(2)

        requests.finish(1, with: .success(()))
        await waitUntil { session.primaryActivationState == .ready }
        requests.finish(0, with: .failure(ActivationError.refused))
        await settleTasks()

        #expect(session.primaryActivationState == .ready)
        #expect(session.item?.id == "B")
        #expect(requests.count == 2)
    }

    @Test("a current failure retries once and success retires the notice")
    func failureRetrySuccessAndNoDuplicateActivation() async {
        let audio = ActivationGate(open: true)
        let requests = ActivationRequests()
        let model = PlayerModel(candidates: [])
        let session = makeSession(model: model, audio: audio, requests: requests)

        session.begin(item: item("A"), model: model, nextEpisode: nil, presentationActive: true)
        session.retryPrimaryActivation()
        await requests.waitForCount(1)
        #expect(requests.count == 1, "an activating play must coalesce duplicate Retry input")
        requests.finish(0, with: .failure(ActivationError.refused))
        await waitUntil { session.primaryActivationState == .failed }
        #expect(session.presentsPrimaryActivationFailure)

        session.retryPrimaryActivation()
        session.retryPrimaryActivation()
        await requests.waitForCount(2)
        #expect(session.primaryActivationState == .activating)
        #expect(requests.count == 2)
        requests.finish(1, with: .success(()))
        await waitUntil { session.primaryActivationState == .ready }

        #expect(!session.presentsPrimaryActivationFailure)
        #expect(requests.count == 2)
    }

    @Test("a successful current activation publishes ready without changing playback content")
    func currentSuccess() async {
        let audio = ActivationGate(open: true)
        let requests = ActivationRequests()
        let model = PlayerModel(candidates: [])
        let session = makeSession(model: model, audio: audio, requests: requests)

        session.begin(item: item("A"), model: model, nextEpisode: nil, presentationActive: true)
        await requests.waitForCount(1)
        requests.finish(0, with: .success(()))
        await waitUntil { session.primaryActivationState == .ready }

        #expect(session.item?.id == "A")
        #expect(!session.presentsPrimaryActivationFailure)
        #expect(requests.count == 1)
    }

    @Test("repeated failure remains retryable and dismissal hides but does not invent recovery")
    func repeatedFailureAndDismissal() async {
        let audio = ActivationGate(open: true)
        let requests = ActivationRequests()
        let model = PlayerModel(candidates: [])
        let session = makeSession(model: model, audio: audio, requests: requests)

        session.begin(item: item("A"), model: model, nextEpisode: nil, presentationActive: true)
        await requests.waitForCount(1)
        requests.finish(0, with: .failure(ActivationError.refused))
        await waitUntil { session.primaryActivationState == .failed }
        session.retryPrimaryActivation()
        await requests.waitForCount(2)
        requests.finish(1, with: .failure(ActivationError.refused))
        await waitUntil { session.primaryActivationState == .failed }

        #expect(session.presentsPrimaryActivationFailure)
        session.dismissPrimaryActivationFailure()
        #expect(session.primaryActivationState == .failed)
        #expect(!session.presentsPrimaryActivationFailure)
        session.retryPrimaryActivation()
        await requests.waitForCount(3)
        #expect(session.primaryActivationState == .activating)
        requests.finish(2, with: .success(()))
        await waitUntil { session.primaryActivationState == .ready }
    }

    @Test("background hides a failure and foreground restores the same current recovery")
    func backgroundForegroundPresentation() async {
        let audio = ActivationGate(open: true)
        let requests = ActivationRequests()
        let model = PlayerModel(candidates: [])
        let session = makeSession(model: model, audio: audio, requests: requests)

        session.begin(item: item("A"), model: model, nextEpisode: nil, presentationActive: true)
        await requests.waitForCount(1)
        requests.finish(0, with: .failure(ActivationError.refused))
        await waitUntil { session.primaryActivationState == .failed }

        session.setPrimaryActivationPresentationActive(false)
        session.setPrimaryActivationFailurePresented(false)
        #expect(session.primaryActivationState == .failed)
        #expect(!session.presentsPrimaryActivationFailure)
        session.setPrimaryActivationPresentationActive(true)
        #expect(session.presentsPrimaryActivationFailure)

        session.dismissPrimaryActivationFailure()
        session.setPrimaryActivationPresentationActive(false)
        session.setPrimaryActivationPresentationActive(true)
        #expect(!session.presentsPrimaryActivationFailure, "foreground must respect an explicit dismissal")
    }

    @Test("an inactive retired play cannot hide an active replacement's failure and recovery")
    func inactiveCloseThenActiveReplacement() async {
        let audio = ActivationGate(open: true)
        let requests = ActivationRequests()
        let retired = PlayerModel(candidates: [])
        let current = PlayerModel(candidates: [])
        let session = makeSession(model: retired, audio: audio, requests: requests)

        session.begin(item: item("A"), model: retired, nextEpisode: nil, presentationActive: false)
        await requests.waitForCount(1)
        session.end(for: retired)
        session.begin(item: item("B"), model: current, nextEpisode: nil, presentationActive: true)
        await requests.waitForCount(2)

        requests.finish(1, with: .failure(ActivationError.refused))
        await waitUntil { session.primaryActivationState == .failed }
        #expect(session.presentsPrimaryActivationFailure)
        #expect(session.item?.id == "B")

        requests.finish(0, with: .failure(ActivationError.refused))
        await settleTasks()
        #expect(session.primaryActivationState == .failed)
        #expect(session.presentsPrimaryActivationFailure,
                "the cancelled retired callback must not dismiss the current generation's notice")

        session.dismissPrimaryActivationFailure()
        #expect(!session.presentsPrimaryActivationFailure)
        session.retryPrimaryActivation()
        session.retryPrimaryActivation()
        await requests.waitForCount(3)
        #expect(requests.count == 3, "Retry must remain one event-driven request")
        requests.finish(2, with: .success(()))
        await waitUntil { session.primaryActivationState == .ready }
        #expect(!session.presentsPrimaryActivationFailure)
    }

    @Test("a failure completed after close cannot publish or retry")
    func staleFailureAfterClose() async {
        let audio = ActivationGate(open: true)
        let requests = ActivationRequests()
        let model = PlayerModel(candidates: [])
        let session = makeSession(model: model, audio: audio, requests: requests)

        session.begin(item: item("A"), model: model, nextEpisode: nil, presentationActive: true)
        await requests.waitForCount(1)
        session.end(for: model)
        requests.finish(0, with: .failure(ActivationError.refused))
        await settleTasks()
        session.retryPrimaryActivation()

        #expect(session.primaryActivationState == .idle)
        #expect(!session.presentsPrimaryActivationFailure)
        #expect(requests.count == 1)
    }

    @Test("notice copy follows the active locale without exposing an activation error")
    func localizedAccessibleCopy() {
        let spanish = Locale(identifier: "es")
        let swedish = Locale(identifier: "sv")
        #expect(PlaybackMediaSession.primaryActivationTitle(locale: spanish) == "Now Playing no disponible")
        #expect(PlaybackMediaSession.primaryActivationMessage(locale: swedish)
                == "Uppspelningen fortsätter, men Now Playing, Siri och systemreglagen kanske inte är tillgängliga.")
        #expect(PlaybackMediaSession.localizedAction("Retry", locale: spanish) == "Reintentar")
        #expect(PlaybackMediaSession.localizedAction("Dismiss", locale: swedish) == "Stäng")
    }

    private func makeSession(model: PlayerModel, audio: ActivationGate,
                             requests: ActivationRequests) -> PlaybackMediaSession {
        PlaybackMediaSession(
            item: item("seed"), model: model, nextEpisode: nil,
            audioSettled: { await audio.wait() },
            activation: { try await requests.activate() }
        )
    }

    private func item(_ id: String) -> PlaybackMediaSession.Item {
        .init(id: id, showTitle: "Private title", episodeTitle: "Private episode", artworkURL: nil)
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async {
        for _ in 0..<200 where !condition() { await Task.yield() }
        #expect(condition())
    }

    private func settleTasks() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

@MainActor
private final class ActivationGate {
    private var isOpen: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(open: Bool = false) { isOpen = open }

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let waiting = waiters
        waiters.removeAll()
        waiting.forEach { $0.resume() }
    }
}

@MainActor
private final class ActivationRequests {
    private var requests: [CheckedContinuation<Void, any Error>?] = []
    var count: Int { requests.count }
    var isEmpty: Bool { requests.isEmpty }

    func activate() async throws {
        try await withCheckedThrowingContinuation { continuation in requests.append(continuation) }
    }

    func finish(_ index: Int, with result: Result<Void, ActivationError>) {
        guard requests.indices.contains(index), let continuation = requests[index] else {
            Issue.record("Activation request \(index) was not pending")
            return
        }
        requests[index] = nil
        switch result {
        case .success:
            continuation.resume(returning: ())
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }

    func waitForCount(_ expected: Int) async {
        for _ in 0..<200 where count < expected { await Task.yield() }
        #expect(count == expected)
    }
}

private enum ActivationError: Error {
    case refused
}
