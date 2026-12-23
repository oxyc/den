import DenKit
import Testing
@testable import Den

/// What the TV says about the shared library's format (den-spec wire/library-v4.md §10, §13): one value in Settings ›
/// About and one standing notice when the library can't be used as it is.
@Suite("Library format status")
struct LibraryFormatStatusTests {
    @Test("About shows the library's format once it is known, and nothing before")
    func aboutValue() {
        #expect(LibraryFormatStatus().aboutValue == nil)
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 4)).aboutValue == "v4")
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 3,
            switchFailure: LibraryLog.preV4BackupError)).aboutValue == "v3")
    }

    @Test("a usable library shows no notice")
    func silentWhenUsable() {
        #expect(LibraryFormatStatus().notice == nil)
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 3)).notice == nil)
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 4)).notice == nil)
    }

    @Test("a newer format asks for an update, before anything else")
    func updateRequired() {
        let status = LibraryFormatStatus(format: LibraryFormat(version: 5, updateRequired: true, switchFailure: "derived"))
        #expect(status.notice == "Library update required")
        #expect(status.blocksContent, "a fenced-out build must not leave library/profile content reachable")
    }

    @Test("only a newer format replaces the app content")
    func contentGate() {
        #expect(!LibraryFormatStatus().blocksContent, "an unknown format must retain the offline-first launch")
        #expect(!LibraryFormatStatus(format: LibraryFormat(version: 4)).blocksContent)
        #expect(!LibraryFormatStatus(format: LibraryFormat(version: 3, switchFailure: "derived")).blocksContent,
                "the existing failed-migration banner is recoverable and must not become a terminal screen")
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 5, updateRequired: true)).blocksContent)
    }

    @Test("rows the compaction guard won't remove pause delivery, and the TV says so")
    func deliveryPaused() {
        let status = LibraryFormatStatus(format: LibraryFormat(version: 4, deliveryPaused: true))
        #expect(status.notice == "Delivery paused: library rows can’t be read")
    }

    @Test("exclusive profile setup is visible but leaves read/playback content available")
    func profileSetupInProgress() {
        let status = LibraryFormatStatus(format: LibraryFormat(version: 4, profileSetupInProgress: true))
        #expect(status.notice == "Profile setup is in progress")
        #expect(!status.blocksContent)
        #expect(status.joinBlocked != nil)
        #expect(status.resetBlocked != nil)
    }

    @Test("the SIMKL row says how many watchlist removals wait for approval")
    func heldRemovalsStatus() {
        #expect(SimklConnectView.status(heldRemovals: 0) == "Connected")
        #expect(SimklConnectView.status(heldRemovals: 1) == "1 removal held")
        #expect(SimklConnectView.status(heldRemovals: 21) == "21 removals held")
    }

    @Test("a pre-v4 backup is refused with recovery instructions")
    func predatesV4() {
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 3,
            switchFailure: LibraryLog.preV4BackupError)).notice == LibraryLog.preV4BackupError)
    }

    @Test("key reset and joining are offered on v4, wait for the update below it or past it, and a moved TV joins")
    func libraryMoves() {
        #expect(LibraryFormatStatus().joinBlocked == nil)
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 4)).joinBlocked == nil)
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 4)).resetBlocked == nil)
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 3)).resetBlocked != nil)
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 4, updateRequired: true)).joinBlocked != nil)
        let moved = LibraryFormatStatus(format: LibraryFormat(version: 4, moved: true))
        #expect(moved.joinBlocked == nil && moved.resetBlocked != nil)
        #expect(moved.notice == LibraryFormatStatus.movedNotice)
    }

    @Test("a library den-edge won't start says so, and joining the household's stays open")
    func startRefused() {
        let refused = LibraryFormatStatus(format: LibraryFormat(version: 4, startRefused: true))
        #expect(refused.notice == LibraryFormatStatus.startRefusedNotice)
        #expect(refused.joinBlocked == nil)
    }

    @Test("legacy key reset is unavailable once profile topology exists or cannot be authenticated")
    func profileAwareReset() {
        let message = "Profile libraries need to rotate together. Key reset will be available after Den finishes that update."
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 4), profileTopologyPresent: true).resetBlocked
                == message)
        #expect(LibraryFormatStatus(format: LibraryFormat(version: 4), profileTopologyPresent: false).resetBlocked == nil)
    }

    @Test("the compound reset lifts the profile refusal only when the gate offers it, and nothing else")
    func compoundResetFollowsTheGate() {
        let profiles = LibraryFormatStatus(format: LibraryFormat(version: 4), profileTopologyPresent: true)
        #expect(profiles.resetBlocked(compoundResetAvailable: false) == profiles.resetBlocked)
        #expect(profiles.resetBlocked(compoundResetAvailable: true) == nil)
        let moved = LibraryFormatStatus(format: LibraryFormat(version: 4, moved: true), profileTopologyPresent: true)
        #expect(moved.resetBlocked(compoundResetAvailable: true) != nil)
        let converting = LibraryFormatStatus(format: LibraryFormat(version: 3), profileTopologyPresent: true)
        #expect(converting.resetBlocked(compoundResetAvailable: true) != nil)
        let locked = LibraryFormatStatus(format: LibraryFormat(version: 4, profileSetupInProgress: true),
                                         profileTopologyPresent: true)
        #expect(locked.resetBlocked(compoundResetAvailable: true) != nil, "a held lock waits for its owner or a recovery")
    }
}
