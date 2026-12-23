import DenKit
import Foundation

/// A billboard's trailer players: the visible slide's, and — once that one is playing — its two neighbours', loaded
/// paused so paging either way starts at once. Never more than three players: a slide leaving the window hands its
/// player to the slide entering it (`TrailerPlayerModel.load`) rather than a new one being built per slide.
@MainActor
final class FeaturedTrailers {
    /// Exact authority for one visible slide and its (at most two) warm neighbours. The generation makes an old
    /// resolver completion inert even when its provider ignores task cancellation and the same ids later return.
    struct Window: Equatable {
        fileprivate let generation: UInt64
        fileprivate let current: MediaIdentifier
        fileprivate let neighbours: [MediaIdentifier]

        fileprivate var ids: [MediaIdentifier] { [current] + neighbours }
    }

    /// The slide's trailer candidates, or nil when it has none or may not autoplay here.
    private let resolve: (MediaIdentifier) async -> [URL]?
    private let startAt: Double
    /// Each prepared slide's player: the visible slide and up to two neighbours.
    private(set) var prepared: [MediaIdentifier: TrailerPlayerModel] = [:]
    private var generation: UInt64 = 0
    /// The only window allowed to create, reload or reassign a player.
    private var activeWindow: Window?
    private var neighbourTask: Task<Void, Never>?

    init(startAt: Double = 10, resolve: @escaping (MediaIdentifier) async -> [URL]?) {
        self.startAt = startAt
        self.resolve = resolve
    }

    /// Replace the pool's visible window. Callers retain the returned value across every suspension; only that exact
    /// value may subsequently load or present a player. Replacing a window pauses its players and retires neighbour
    /// preparation before installing the new authority.
    func replaceWindow(current: MediaIdentifier, neighbours: [MediaIdentifier]) -> Window {
        invalidateWindow()
        var unique: [MediaIdentifier] = []
        for id in neighbours where id != current && !unique.contains(id) {
            if unique.count == 2 { break }
            unique.append(id)
        }
        let window = Window(generation: generation, current: current, neighbours: unique)
        activeWindow = window
        return window
    }

    /// Resolve `id`'s trailer into a paused player — one of the authoritative window's, or a new one while there are
    /// fewer than three. Any player outside the current window is the only kind eligible for reuse.
    func load(_ id: MediaIdentifier, in window: Window) async -> TrailerPlayerModel? {
        guard activeWindow == window, window.ids.contains(id), !Task.isCancelled else { return nil }
        if let ready = prepared[id] { return ready }
        guard let urls = await resolve(id), !urls.isEmpty else { return nil }
        guard activeWindow == window, window.ids.contains(id), !Task.isCancelled else { return nil }
        if let ready = prepared[id] { return ready }   // prepared as a neighbour while this resolved
        let keep = Set(window.ids)
        let model: TrailerPlayerModel
        if let spare = prepared.first(where: { !keep.contains($0.key) }) {
            prepared[spare.key] = nil
            model = spare.value
        } else {
            model = TrailerPlayerModel()
        }
        prepared[id] = model
        model.load(candidates: urls, startAt: startAt, play: false)
        return model
    }

    /// Show `id`'s prepared player: every other one pauses, and once this one plays its neighbours are prepared.
    func present(_ id: MediaIdentifier, in window: Window) {
        guard activeWindow == window, window.current == id, let model = prepared[id] else { return }
        neighbourTask?.cancel()
        neighbourTask = nil
        for (other, player) in prepared where other != id {
            player.onPlaying = nil
            player.pause()
        }
        model.onPlaying = { [weak self] in self?.started(window) }
        model.resume()
        // A trailer that already played through stays on the still artwork and never reports playing.
        if model.ambientEnded || model.player.timeControlStatus == .playing { started(window) }
    }

    /// The visible slide's trailer is playing: prepare the neighbours', one at a time, off the path of that first one.
    func started(_ id: MediaIdentifier) {
        guard let window = activeWindow, id == window.current else { return }
        started(window)
    }

    private func started(_ window: Window) {
        guard activeWindow == window, neighbourTask == nil else { return }
        neighbourTask = Task { [weak self] in
            for neighbour in window.neighbours {
                guard let self, !Task.isCancelled, self.activeWindow == window else { return }
                _ = await self.load(neighbour, in: window)
            }
        }
    }

    /// Wait for the neighbours being prepared.
    func neighboursPrepared() async { await neighbourTask?.value }

    /// Pause every player and stop preparing neighbours (the player cover rose, or the tab is going off screen).
    func pause() {
        invalidateWindow()
    }

    /// Advance authority before cancelling work. A resolver that ignores that cancellation can return, but it cannot
    /// mutate the pool because its captured window no longer matches `activeWindow`.
    private func invalidateWindow() {
        generation += 1
        activeWindow = nil
        neighbourTask?.cancel()
        neighbourTask = nil
        prepared.values.forEach {
            $0.onPlaying = nil
            $0.pause()
        }
    }

    /// Let every player go.
    func release() {
        pause()
        prepared.values.forEach { $0.teardown() }
        prepared = [:]
    }
}
