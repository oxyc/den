import Observation
import Testing
@testable import Den

/// A library change re-filters only the tab on screen; one off screen catches up when shown, one under the player
/// when the player closes.
@MainActor
@Suite("Library revision gate")
struct LibraryRevisionGateTests {
    @Observable
    @MainActor
    final class Player {
        var shown = false
    }

    @MainActor
    private final class Counter {
        var refilters = 0
    }

    @Test("a tab not on screen does no refilter until it is shown, and then re-filters on appearing")
    func offScreen() {
        let gate = LibraryRevisionGate()
        let player = Player()
        let counter = Counter()
        gate.appeared()
        gate.disappeared()
        for _ in 0..<5 {
            gate.libraryChanged(playerShown: { player.shown }, refilter: { counter.refilters += 1 })
        }
        #expect(counter.refilters == 0, "five library changes while another tab is shown")
        gate.appeared()
        #expect(counter.refilters == 0, "the appearance's own refilter covers them")
    }

    @Test("the tab on screen re-filters at once")
    func onScreen() {
        let gate = LibraryRevisionGate()
        let counter = Counter()
        gate.appeared()
        gate.libraryChanged(playerShown: { false }, refilter: { counter.refilters += 1 })
        #expect(counter.refilters == 1)
    }

    @Observable
    @MainActor
    final class Revision {
        var value = 0
    }

    @Test("following the revision re-filters the tab on screen when it changes, without the tab reading it")
    func follows() async {
        let gate = LibraryRevisionGate()
        let revision = Revision()
        let counter = Counter()
        gate.appeared()
        await withCheckedContinuation { (changed: CheckedContinuation<Void, Never>) in
            gate.follow(revision: { revision.value }, playerShown: { false }, refilter: {
                counter.refilters += 1
                // Re-armed before the first was applied: a second change is seen too.
                if counter.refilters == 1 { revision.value += 1 } else { changed.resume() }
            })
            revision.value += 1
        }
        #expect(counter.refilters == 2)
    }

    @Test("under the player, changes wait for it to close and are applied once")
    func underThePlayer() async {
        let gate = LibraryRevisionGate()
        let player = Player()
        let counter = Counter()
        gate.appeared()
        player.shown = true
        // Resumed by the gate's own refilter, once the player has closed.
        await withCheckedContinuation { (closed: CheckedContinuation<Void, Never>) in
            for _ in 0..<10 {
                gate.libraryChanged(playerShown: { player.shown }, refilter: {
                    counter.refilters += 1
                    if counter.refilters == 1 { closed.resume() }
                })
            }
            #expect(counter.refilters == 0, "ten progress saves under the player")
            player.shown = false
        }
        #expect(counter.refilters == 1)
    }
}
