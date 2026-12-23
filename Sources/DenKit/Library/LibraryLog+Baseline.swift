import Foundation

extension LibraryLog {
    /// One row's upgrade/catch-up commands: additive-only, presence checked at the provider. Covers Seen and Like
    /// saved on the web before journals existed, without replaying historical removals. An axis an explicit event
    /// already speaks for is taken out by the caller (`baselinePushes(from:excluding:)`).
    static func baselinePushes(for row: WireRow) -> [PendingPush] {
        var pushes: [PendingPush] = []
        for intent in TrackerIntent.from(before: nil, after: row, localDevices: [],
                                          since: Date(timeIntervalSince1970: 0)) {
            var push: PendingPush
            switch intent {
            case .listed(let id, let at): push = PendingPush(kind: .list, id: id, at: at, enqueuedAt: Date())
            case .watched(let id, let season, let episode, let at):
                push = PendingPush(kind: .watched, id: id, season: season, episode: episode, at: at, enqueuedAt: Date())
            case .reacted(let id, let reaction, let at):
                let rating = reaction == .love ? 10 : reaction == .like ? 7 : 2
                push = PendingPush(kind: .rating, id: id, rating: rating, at: at, enqueuedAt: Date())
            }
            push.eventID = "baseline:\(row.name):\(push.kind.rawValue):\(Int64(push.at.timeIntervalSince1970 * 1000))"
            push.baseline = true
            pushes.append(push)
        }
        return pushes
    }
}
