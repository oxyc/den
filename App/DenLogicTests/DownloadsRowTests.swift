import Testing
@testable import Den

@MainActor
@Suite("Downloads shelf")
struct DownloadsRowTests {
    @Test("the shelf shows only activity and progress")
    func compactStatus() {
        let moving = DownloadQueue.Status(state: .fetching, progress: 0.423)
        #expect(DownloadsRow.statusSummary(moving) == "Downloading · 42%")
        #expect(DownloadsRow.statusSummary(moving, spoken: true) == "Downloading, 42 percent")
    }

    @Test("progress is clamped and absent figures make no claim")
    func progressBounds() {
        #expect(DownloadsRow.statusSummary(.init(state: .starting)) == "Queued")
        #expect(DownloadsRow.statusSummary(.init(state: .fetching, progress: 1.4))
                == "Downloading · 100%")
    }
}
