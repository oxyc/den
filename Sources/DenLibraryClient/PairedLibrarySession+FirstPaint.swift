import Foundation

extension PairedLibrarySession {
    /// Signals that the cached profile's initial UI frame has painted, allowing `start()` to begin control
    /// reconciliation immediately instead of waiting out `firstPaintFallbackDelay`.
    public func notePresentationPainted() {
        paintedGeneration = generation
        resumeFirstPaintWaiters()
    }

    func resumeFirstPaintWaiters() {
        guard !firstPaintWaiters.isEmpty else { return }
        let waiters = firstPaintWaiters
        firstPaintWaiters.removeAll(keepingCapacity: true)
        for waiter in waiters { waiter.resume() }
    }

    func waitForFirstPaintOrFallback(generation started: UInt64) async {
        guard paintedGeneration != started, current(started), !Task.isCancelled else { return }
        let fallbackDelay = firstPaintFallbackDelay
        let fallback = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: fallbackDelay) } catch { return }
            self?.resumeFirstPaintWaiters()
        }
        defer { fallback.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard paintedGeneration != started, current(started), !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                firstPaintWaiters.append(continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeFirstPaintWaiters() }
        }
    }
}
