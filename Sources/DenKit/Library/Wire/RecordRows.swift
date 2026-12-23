import Foundation

/// The TV's library records as wire v2 title rows, and back. Records stamp with `Date`s; rows with `[t, c, d]`
/// stamps in whole milliseconds.
extension TitleRow {
    /// The wire schema this build writes. A row with a higher one came from a newer client and isn't rewritten.
    public static let currentSchema = 2

    /// A local record as a row. `known` is the row as this TV last read or wrote it: a field whose value and
    /// millisecond are unchanged keeps the stamp it has there, so an echo of a remote edit isn't re-stamped as
    /// this device's, and fields from newer clients come from it. `extras` is what the TV keeps outside the
    /// record — the dismissal and the series-wide episode reset — and without it those come from `known` too.
    public init(record: LibraryRecord, device: String, known: TitleRow?, extras: TitleExtras? = nil) {
        func stamped<V>(_ value: V, _ date: Date, _ known: WireStamped<V>?) -> WireStamped<V> {
            let t = Self.milliseconds(date)
            if let known, known.value == value, known.at.t == t { return known }
            return WireStamped(value, at: WireStamp(t: t, c: 0, d: device))
        }
        let dismissed = extras?.dismissedAt.map { stamped(true, $0, known?.dismissed) }
        let reset = extras?.episodesResetAt.map { date -> WireStamp in
            let t = Self.milliseconds(date)
            return known?.episodesReset?.t == t ? (known?.episodesReset ?? .zero) : WireStamp(t: t, c: 0, d: device)
        }
        let viewing = record.viewing ?? 0
        let resume: WireProgress
        if let knownResume = known?.resume, knownResume.value == record.progress.value, knownResume.viewing == viewing,
           knownResume.seconds == record.timeSeconds, knownResume.playing == record.playing,
           knownResume.at.t == Self.milliseconds(record.progress.at) {
            resume = knownResume
        } else {
            resume = WireProgress(value: record.progress.value,
                                  at: WireStamp(t: Self.milliseconds(record.progress.at), c: 0, d: device),
                                  viewing: viewing, seconds: record.timeSeconds, playing: record.playing)
        }
        self.init(schema: known?.schema ?? Self.currentSchema,
                  title: WireTitle(type: record.id.mediaType, id: record.id.id.rawValue),
                  status: stamped(record.status.value, record.status.at, known?.status),
                  resume: resume,
                  reaction: stamped(record.reaction.value, record.reaction.at, known?.reaction),
                  deleted: stamped(record.isDeleted.value, record.isDeleted.at, known?.deleted),
                  dismissed: dismissed ?? known?.dismissed ?? WireStamped(false, at: .zero),
                  episodesReset: reset ?? known?.episodesReset,
                  addedAt: Self.milliseconds(record.addedAt),
                  watchedAt: record.watchedAt.map(Self.milliseconds),
                  unknown: known?.unknown ?? [:])
    }

    /// Public because a store that keeps its own copy of a stamped value has to hold it at the precision
    /// the wire carries. One that keeps a full-precision `Date` can never compare equal to the same value
    /// projected back out of a row, so every merge reports a change that isn't one.
    public static func milliseconds(_ date: Date) -> Int64 {
        let value = (date.timeIntervalSince1970 * 1000).rounded(.down)
        // `Date` stores a Double. Int64.max rounds up to 2^63 when converted to and back from a Date, and the
        // direct Int64 initializer traps for that value (as well as infinities and NaN). Wire stamps are bounded
        // integers, so keep the projection total and saturating at those bounds. NaN has no chronological meaning;
        // zero is the wire's existing "no stamp" value and therefore the only safe projection for it.
        guard !value.isNaN else { return 0 }
        guard value < Double(Int64.max) else { return .max }
        guard value > Double(Int64.min) else { return .min }
        return Int64(value)
    }

    public static func date(_ milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }
}

extension LibraryRecord {
    /// A remote row as a record to reconcile into the local store: the synced state from the row, the display
    /// cache from `local` (a title new to this TV gets its display hydrated from TMDB). nil for a row this TV
    /// can't hold.
    public static func from(_ row: TitleRow, local: LibraryRecord?) -> LibraryRecord? {
        guard row.title.type != .person else { return nil }
        let id = MediaIdentifier(row.title.id, row.title.type)
        guard local == nil || local?.id == id else { return nil }
        let date = { (stamp: WireStamp) in TitleRow.date(stamp.t) }
        var record = local ?? LibraryRecord(id: id, addedAt: TitleRow.date(row.addedAt), at: .distantPast)
        record.status = Stamped(row.status.value, at: date(row.status.at))
        record.progress = Stamped(row.resume.value, at: date(row.resume.at))
        // An explicit first viewing and a missing one mean the same; keep the local spelling so nothing changes.
        record.viewing = row.resume.viewing == 0 && (local?.viewing ?? 0) == 0 ? local?.viewing : row.resume.viewing
        record.timeSeconds = row.resume.seconds
        record.playing = row.resume.playing
        record.reaction = Stamped(row.reaction.value, at: date(row.reaction.at))
        record.isDeleted = Stamped(row.deleted.value, at: date(row.deleted.at))
        record.addedAt = TitleRow.date(row.addedAt)
        record.watchedAt = row.watchedAt.map(TitleRow.date)
        return record
    }
}
