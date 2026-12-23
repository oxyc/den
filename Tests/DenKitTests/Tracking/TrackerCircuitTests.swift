import Foundation
import Testing
@testable import DenKit

/// A refused credential answers every call identically and instantly, so each retry is a request that
/// cannot succeed — one device logged 436 failed reads and 58 failed writes in a day against a revoked key.
/// The breaker has to stop that WITHOUT muting a service that is merely having a bad minute.
@Suite("TrackerCircuit — pause a refused credential, not a bad minute")
struct TrackerCircuitTests {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    @Test("only a refusal of the credential opens it")
    func test_onlyTerminalOpens() async {
        let circuit = TrackerCircuit()
        for transient in [429, 500, 502, 503] {
            await circuit.refused(.other, status: transient, now: t0)
            #expect(await circuit.isOpen(.other, now: t0) == false)
        }
        await circuit.refused(.other, status: 403, now: t0)
        #expect(await circuit.isOpen(.other, now: t0))
    }

    @Test("401 counts too — a token the service won't take")
    func test_unauthorizedOpens() async {
        let circuit = TrackerCircuit()
        await circuit.refused(.other, status: 401, now: t0)
        #expect(await circuit.isOpen(.other, now: t0))
    }

    @Test("it reopens on its own, because a key fixed on the website can't tell Den")
    func test_reopensAfterCooldown() async {
        let circuit = TrackerCircuit()
        await circuit.refused(.other, status: 403, now: t0)
        #expect(await circuit.isOpen(.other, now: t0.addingTimeInterval(TrackerCircuit.cooldown - 1)))
        #expect(await circuit.isOpen(.other, now: t0.addingTimeInterval(TrackerCircuit.cooldown + 1)) == false)
    }

    @Test("a success clears it immediately")
    func test_successCloses() async {
        let circuit = TrackerCircuit()
        await circuit.refused(.other, status: 403, now: t0)
        await circuit.succeeded(.other)
        #expect(await circuit.isOpen(.other, now: t0) == false)
    }

    @Test("one tracker's refusal never silences another")
    func test_perTracker() async {
        let circuit = TrackerCircuit()
        await circuit.refused(.other, status: 403, now: t0)
        #expect(await circuit.isOpen(.simkl, now: t0) == false)
    }
}
