import Foundation

extension WireRow {
    /// How far ahead of this device's clock a stamp may be before it's not believed (den-spec §4).
    static let futureTolerance: Int64 = 24 * 60 * 60 * 1000

    /// The row with every stamp more than a day ahead of `now` read as the zero stamp. A wrong clock, or a key
    /// holder writing year 2100, would otherwise win every merge for good; this way the value wins nothing, and the
    /// next write of the row replaces it.
    public func demotingFutureStamps(now: Date = Date()) -> WireRow {
        let limit = TitleRow.milliseconds(now) + Self.futureTolerance
        func believe(_ stamp: WireStamp) -> WireStamp { stamp.t > limit ? .zero : stamp }
        switch self {
        case .title(var row):
            row.status.at = believe(row.status.at)
            row.resume.at = believe(row.resume.at)
            row.reaction.at = believe(row.reaction.at)
            row.deleted.at = believe(row.deleted.at)
            row.dismissed.at = believe(row.dismissed.at)
            row.episodesReset = row.episodesReset.map(believe)
            return .title(row)
        case .episode(var row):
            row.progress.at = believe(row.progress.at)
            return .episode(row)
        case .settings(var row):
            row.values = row.values.mapValues { WireStamped($0.value, at: believe($0.at)) }
            return .settings(row)
        case .document(let document):
            // A document den-core holds is believed as it is read (`LibraryDocument.body`).
            guard document.text == nil,
                  let believed = try? LibraryDocument(body: LibraryDocument.believed(document.body, now: now))
            else { return self }
            return .document(believed)
        case .watch, .receipt:
            // den-core applies the v3 register and settlement clock rules whenever these rows are used.
            return self
        }
    }
}
