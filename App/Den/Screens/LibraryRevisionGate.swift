import Observation

/// When a tab re-derives rows it copies (Home, Movies, Series and Watchlist's Continue Watching): at once if it is
/// on screen, when it is next shown if not, and once the player closes if the change landed under it. Every mounted
/// tab used to re-filter its rows and ask for Continue Watching on each library change, under the player too. Not
/// observed, so tracking visibility redraws nothing, and the tab's `body` never reads the player's state — nor the
/// revision, which `follow` watches from outside it: read in `body`, every write redrew the tab, on screen or not.
@MainActor
final class LibraryRevisionGate {
    private var onScreen = false
    private var stale = false
    private var waitingForPlayer = false
    private var following = false

    /// Watch `revision` from now on and pass each change to `libraryChanged`. Idempotent; the closures are read when
    /// a change lands, so they may reach state that is replaced later (a rebuilt model).
    func follow(revision: @escaping @MainActor () -> Int, playerShown: @escaping @MainActor () -> Bool,
                refilter: @escaping @MainActor () -> Void) {
        guard !following else { return }
        following = true
        arm(revision, playerShown, refilter)
    }

    private func arm(_ revision: @escaping @MainActor () -> Int, _ playerShown: @escaping @MainActor () -> Bool,
                     _ refilter: @escaping @MainActor () -> Void) {
        withObservationTracking { _ = revision() } onChange: { [weak self] in
            // Fires before the change lands; act on it, and re-arm, once it has.
            Task { @MainActor [weak self] in
                guard let self else { return }
                arm(revision, playerShown, refilter)
                libraryChanged(playerShown: playerShown, refilter: refilter)
            }
        }
    }

    /// The tab appeared. It re-filters on appearance anyway, so no change is owed.
    func appeared() {
        onScreen = true
        stale = false
    }

    func disappeared() { onScreen = false }

    /// The library changed. `playerShown` is read inside an observation, so a change owed under the player is
    /// applied as soon as it closes.
    func libraryChanged(playerShown: @escaping @MainActor () -> Bool, refilter: @escaping @MainActor () -> Void) {
        guard onScreen else {
            stale = true
            return
        }
        guard playerShown() else { return refilter() }
        stale = true
        awaitPlayerClosing(playerShown, refilter)
    }

    private func awaitPlayerClosing(_ playerShown: @escaping @MainActor () -> Bool,
                                    _ refilter: @escaping @MainActor () -> Void) {
        guard !waitingForPlayer else { return }
        waitingForPlayer = true
        let shown = withObservationTracking { playerShown() } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                waitingForPlayer = false
                if playerShown() { return awaitPlayerClosing(playerShown, refilter) }
                guard onScreen, stale else { return }
                stale = false
                refilter()
            }
        }
        // Closed between the check and the observation: nothing will report it.
        if !shown {
            waitingForPlayer = false
            if onScreen, stale {
                stale = false
                refilter()
            }
        }
    }
}
