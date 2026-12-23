@preconcurrency import AVFoundation
@testable import DenKit
import Foundation
import Testing

@MainActor
@Suite("AVPlayer retirement")
struct AVPlayerRetirementQueueTests {
    @Test("real item detach is asynchronous, owned and replacement-safe")
    func actualAVPlayerDetach() async {
        let old = AVPlayer()
        let replacement = AVPlayer()
        let oldItem = AVPlayerItem(url: URL(string: "https://media.example/old.mp4")!)
        let replacementItem = AVPlayerItem(url: URL(string: "https://media.example/new.mp4")!)
        old.replaceCurrentItem(with: oldItem)
        replacement.replaceCurrentItem(with: replacementItem)
        let queue = AVPlayerRetirementQueue(delay: 0)
        let id = UUID()
        var finalized = false

        queue.retire(id: id, player: old) {
            #expect(Thread.isMainThread)
            finalized = true
        }
        #expect(!finalized, "retirement must not run in the caller's dismissal transaction")
        for _ in 0..<100 where queue.isPending(id) { try? await Task.sleep(for: .milliseconds(2)) }

        #expect(!queue.isPending(id))
        #expect(finalized)
        #expect(old.currentItem == nil)
        #expect(replacement.currentItem === replacementItem)
    }
}
