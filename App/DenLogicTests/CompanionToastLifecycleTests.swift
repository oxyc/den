import DenKit
import Foundation
import Testing
@testable import Den

private struct CompanionToastHTTP: HTTPClient {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw URLError(.notConnectedToInternet)
    }
}

@MainActor
private final class CompanionToastBarrier {
    private var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<Void, Never>?

    func hold() async {
        entered = true
        waiter?.resume()
        waiter = nil
        await withCheckedContinuation { release = $0 }
    }

    func started() async {
        if !entered { await withCheckedContinuation { waiter = $0 } }
    }

    func open() {
        release?.resume()
        release = nil
    }
}

@MainActor
@Suite("Companion toast lifecycle")
struct CompanionToastLifecycleTests {
    private func inbox() -> CompanionInbox {
        CompanionInbox(
            client: InboxClient(http: CompanionToastHTTP(), baseURL: URL(string: "https://edge.example")!),
            replay: InboxReplayGuard(defaults: UserDefaults(suiteName: "companion-toast-\(UUID())")!)
        )
    }

    @Test("a cancelled old timer cannot clear or announce over its replacement")
    func replacementOwnsItsAnnouncementAndExpiry() async throws {
        let inbox = inbox()
        var announcements: [String] = []
        inbox.announce("Added from your phone")
        let old = try #require(inbox.confirmation)
        let barrier = CompanionToastBarrier()
        let oldTask = Task {
            await CompanionToastLifecycle.present(
                old, in: inbox, settle: {}, sleep: { await barrier.hold() },
                post: { announcements.append($0) }
            )
        }
        await barrier.started()
        inbox.announce("No playable source")
        let replacement = try #require(inbox.confirmation)
        oldTask.cancel()
        barrier.open()
        await oldTask.value

        #expect(inbox.confirmation == replacement,
                "the cancelled first `.task(id:)` must not erase the failure that replaced it")
        #expect(announcements == ["Added from your phone"])

        await CompanionToastLifecycle.present(
            replacement, in: inbox, settle: {}, sleep: {}, post: { announcements.append($0) }
        )
        #expect(announcements == ["Added from your phone", "No playable source"])
        #expect(inbox.confirmation == nil, "the replacement clears only after its own display period")

        inbox.announce("Superseded failure")
        let superseded = try #require(inbox.confirmation)
        await CompanionToastLifecycle.present(
            superseded, in: inbox,
            settle: { inbox.announce("Current success") }, sleep: {},
            post: { announcements.append($0) }
        )
        let current = try #require(inbox.confirmation)
        #expect(current.message == "Current success")
        #expect(announcements == ["Added from your phone", "No playable source"],
                "a task superseded before its accessibility post must remain silent")

        await CompanionToastLifecycle.present(
            current, in: inbox, settle: {}, sleep: {}, post: { announcements.append($0) }
        )
        #expect(announcements.last == "Current success")
        #expect(inbox.confirmation == nil)
    }

    @Test("repeated identical notices receive distinct accessible display periods")
    func repeatedTextGetsFreshOwnership() async throws {
        let inbox = inbox()
        var announcements: [String] = []
        inbox.announce("Keys synced from your phone")
        let first = try #require(inbox.confirmation)
        let barrier = CompanionToastBarrier()
        let firstTask = Task {
            await CompanionToastLifecycle.present(
                first, in: inbox, settle: {}, sleep: { await barrier.hold() },
                post: { announcements.append($0) }
            )
        }
        await barrier.started()
        inbox.announce("Keys synced from your phone")
        let repeated = try #require(inbox.confirmation)
        #expect(repeated.id != first.id, "equal text still represents a newly received result")
        firstTask.cancel()
        barrier.open()
        await firstTask.value
        #expect(inbox.confirmation == repeated)

        var repeatedSlept = false
        await CompanionToastLifecycle.present(
            repeated, in: inbox, settle: {},
            sleep: { repeatedSlept = true }, post: { announcements.append($0) }
        )
        #expect(repeatedSlept, "the repeated notice receives its own full timer")
        #expect(announcements == ["Keys synced from your phone", "Keys synced from your phone"])
        #expect(inbox.confirmation == nil)
    }
}
