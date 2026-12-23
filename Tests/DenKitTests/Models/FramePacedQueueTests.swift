import Testing
@testable import DenKit

@Suite("Frame-paced queue")
struct FramePacedQueueTests {
    @Test("work is unique, ordered, and limited per frame")
    func paced() {
        var queue = FramePacedQueue<Int>()
        queue.enqueue(contentsOf: [1, 2, 2, 3, 4, 5])
        #expect(queue.dequeue() == [1, 2])
        #expect(queue.dequeue() == [3, 4])
        #expect(queue.dequeue() == [5])
        #expect(queue.isEmpty)
    }

    @Test("visibility reconciliation can cancel pending work")
    func cancellation() {
        var queue = FramePacedQueue<Int>()
        queue.enqueue(contentsOf: [1, 2, 3])
        queue.remove(2)
        #expect(queue.dequeue(budget: 8) == [1, 3])
    }

    @Test("time-budgeted adapters can consume one item at a time")
    func oneAtATime() {
        var queue = FramePacedQueue<Int>()
        queue.enqueue(contentsOf: [3, 4])
        #expect(queue.dequeueOne() == 3)
        #expect(queue.dequeueOne() == 4)
        #expect(queue.dequeueOne() == nil)
    }
}
