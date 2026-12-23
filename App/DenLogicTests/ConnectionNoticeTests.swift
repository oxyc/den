import DenKit
import Testing
@testable import Den

/// A rejected key produces no error where it's used: content warnings simply never appear, a watchlist
/// simply never syncs. Both of today's dead credentials were found hours later by noticing an absence —
/// so the notice exists to say it once, at launch, by name.
@Suite("Connection notice")
struct ConnectionNoticeTests {
    @Test("silent when everything works")
    func test_silentWhenHealthy() {
        #expect(ConnectionNotice.message(simkl: .ok, tmdb: .ok, omdb: .ok,
                                         contentWarnings: .ok) == nil)
    }

    @Test("names the broken one, and points somewhere")
    func test_namesOne() {
        let msg = ConnectionNotice.message(simkl: .failing("403"), tmdb: .ok, omdb: .ok,
                                           contentWarnings: .ok)
        #expect(msg == "SIMKL isn't working — check Settings › Connections.")
    }

    @Test("names all of them rather than just the first")
    func test_namesSeveral() throws {
        let msg = try #require(ConnectionNotice.message(simkl: .failing("403"), tmdb: .ok,
                                                        omdb: .ok, contentWarnings: .failing("bad key")))
        #expect(msg.contains("SIMKL"))
        #expect(msg.contains("content warnings"))
        #expect(msg.hasSuffix("aren't working — check Settings › Connections."))
    }

    @Test("says nothing about a connection nobody has set up, or one still being checked")
    func test_ignoresAbsentAndChecking() {
        #expect(ConnectionNotice.message(simkl: .checking, tmdb: .ok, omdb: .absent,
                                         contentWarnings: .checking) == nil)
    }

    @Test("a failing connection's reason survives for its own screen")
    func test_reasonStillAvailable() {
        #expect(ConnectionHealth.failing("SIMKL rejected the token.").reason == "SIMKL rejected the token.")
        #expect(ConnectionHealth.ok.reason == nil)
        #expect(ConnectionHealth.absent.reason == nil)
    }
}
