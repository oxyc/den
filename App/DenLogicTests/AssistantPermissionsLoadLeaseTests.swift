import Foundation
import Testing
@testable import Den

@Suite("Assistant permission load authority")
struct AssistantPermissionsLoadLeaseTests {
    private final class Authority {}

    @Test("same-authority reads coalesce and mutation readback supersedes a held read")
    func coalescingAndReadback() throws {
        let owner = Authority()
        let authority = ObjectIdentifier(owner)
        var lease = AssistantPermissionsLoadLease()
        let heldCandidate = lease.begin(authority: authority)
        let held = try #require(heldCandidate)

        let coalesced = lease.begin(authority: authority)
        #expect(coalesced == nil)
        let readbackCandidate = lease.begin(authority: authority, supersede: true)
        let readback = try #require(readbackCandidate)
        #expect(!lease.owns(held, authority: authority))
        #expect(lease.owns(readback, authority: authority))

        lease.finish(held)
        #expect(lease.owns(readback, authority: authority), "a stale finally cannot clear its successor")
        lease.finish(readback)
        #expect(!lease.isLoading)
        withExtendedLifetime(owner) {}
    }

    @Test("authority replacement rejects the old answer and retirement clears busy state")
    func replacement() throws {
        let oldOwner = Authority()
        let newOwner = Authority()
        let first = ObjectIdentifier(oldOwner)
        let replacement = ObjectIdentifier(newOwner)
        var lease = AssistantPermissionsLoadLease()
        let oldCandidate = lease.begin(authority: first)
        let old = try #require(oldCandidate)
        let currentCandidate = lease.begin(authority: replacement)
        let current = try #require(currentCandidate)

        #expect(!lease.owns(old, authority: first))
        #expect(lease.owns(current, authority: replacement))
        lease.retire()
        #expect(!lease.owns(current, authority: replacement))
        #expect(!lease.isLoading)
        withExtendedLifetime((oldOwner, newOwner)) {}
    }
}
