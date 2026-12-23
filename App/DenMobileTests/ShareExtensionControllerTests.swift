import DenKit
import Foundation
import Testing
import UIKit
@testable import Den

@MainActor
private final class ShareOpenProbe {
    struct Attempt: Sendable {
        let url: URL
        let reply: @Sendable (Bool) -> Void
    }

    private(set) var attempts: [Attempt] = []
    private(set) var completionCount = 0
    private(set) var cancellations: [NSError] = []
    private var attemptWaiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var completionWaiter: CheckedContinuation<Void, Never>?

    func open(_ url: URL, reply: @escaping @Sendable (Bool) -> Void) {
        let attempt = Attempt(url: url, reply: reply)
        attempts.append(attempt)
        attemptWaiters.removeValue(forKey: attempts.count - 1)?.resume()
    }

    func attempt(at index: Int) async -> Attempt {
        if attempts.indices.contains(index) { return attempts[index] }
        await withCheckedContinuation { attemptWaiters[index] = $0 }
        return attempts[index]
    }

    func complete() {
        completionCount += 1
        completionWaiter?.resume()
        completionWaiter = nil
    }

    func waitForCompletion() async {
        if completionCount > 0 { return }
        await withCheckedContinuation { completionWaiter = $0 }
    }

    func cancel(_ error: Error) {
        cancellations.append(error as NSError)
    }
}

@MainActor
@Suite("Share extension handoff")
struct ShareExtensionControllerTests {
    @Test("URL open failure stays recoverable and one successful retry completes once")
    func urlFailureThenSuccessfulRetry() async throws {
        let query = "A/B & C=Å?"
        var source = try #require(URLComponents(string: "https://example.com/watch"))
        source.queryItems = [URLQueryItem(name: "title", value: query)]
        let url = try #require(source.url)
        let probe = ShareOpenProbe()
        var loadCount = 0
        let controller = controller(loadItem: {
            loadCount += 1
            return .url(url)
        }, probe: probe)

        controller.loadViewIfNeeded()
        let first = await probe.attempt(at: 0)
        #expect(DenContentLink.parse(first.url) == .search(query))

        first.reply(false)
        await Task.yield()
        let failure = try #require(view(in: controller.view, identifier: "share_open_failure"))
        #expect(!failure.isHidden)
        let title = try #require(label(in: controller.view, identifier: "share_open_failure_title"))
        let message = try #require(label(in: controller.view, identifier: "share_open_failure_message"))
        #expect(title.text == "Den Couldn’t Open")
        #expect(message.text?.contains("shared item") == true)
        #expect(message.text?.contains("Try again") == true)
        #expect(message.text?.contains("cancel") == true)
        #expect(probe.completionCount == 0)
        #expect(probe.cancellations.isEmpty)

        let retry = try #require(button(in: controller.view, identifier: "share_open_retry"))
        retry.sendActions(for: .touchUpInside)
        let second = await probe.attempt(at: 1)
        #expect(second.url == first.url, "retry must reuse the retained item instead of loading a replacement")
        #expect(loadCount == 1, "retry must not reload the provider")

        first.reply(true)
        await Task.yield()
        #expect(probe.completionCount == 0, "a late callback from the failed attempt must not win the retry race")

        second.reply(true)
        await probe.waitForCompletion()
        second.reply(true)
        await Task.yield()
        #expect(probe.completionCount == 1, "a duplicate system callback must not complete twice")
        #expect(probe.cancellations.isEmpty)
    }

    @Test("plain text failure can be cancelled without a late success completing")
    func plainTextFailureThenCancel() async throws {
        let query = "L'été / 東京 & one=two?"
        let probe = ShareOpenProbe()
        let controller = controller(loadItem: { .plainText(query) }, probe: probe)

        controller.loadViewIfNeeded()
        let attempt = await probe.attempt(at: 0)
        #expect(DenContentLink.parse(attempt.url) == .search(query))

        attempt.reply(false)
        await Task.yield()
        let cancel = try #require(button(in: controller.view, identifier: "share_open_cancel"))
        cancel.sendActions(for: .touchUpInside)

        #expect(probe.completionCount == 0)
        #expect(probe.cancellations.count == 1)
        #expect(probe.cancellations.first?.domain == NSCocoaErrorDomain)
        #expect(probe.cancellations.first?.code == NSUserCancelledError)

        attempt.reply(true)
        cancel.sendActions(for: .touchUpInside)
        await Task.yield()
        #expect(probe.completionCount == 0, "dismissed work must ignore a late open result")
        #expect(probe.cancellations.count == 1, "cancel is also a single terminal transition")
    }

    private func controller(
        loadItem: @escaping @MainActor () async -> ShareViewController.SharedItem?,
        probe: ShareOpenProbe
    ) -> ShareViewController {
        ShareViewController(
            loadItem: loadItem,
            open: { probe.open($0, reply: $1) },
            complete: { probe.complete() },
            cancel: { probe.cancel($0) }
        )
    }

    private func button(in root: UIView, identifier: String) -> UIButton? {
        view(in: root, identifier: identifier) as? UIButton
    }

    private func label(in root: UIView, identifier: String) -> UILabel? {
        view(in: root, identifier: identifier) as? UILabel
    }

    private func view(in root: UIView, identifier: String) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for child in root.subviews {
            if let match = view(in: child, identifier: identifier) { return match }
        }
        return nil
    }
}
