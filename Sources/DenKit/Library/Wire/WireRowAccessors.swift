import Foundation

/// Reading one case out of a `WireRow` without a `switch` at every call site.
extension WireRow {
    public var title: TitleRow? {
        if case .title(let row) = self { return row }
        return nil
    }

    public var episode: EpisodeRow? {
        if case .episode(let row) = self { return row }
        return nil
    }

    public var settings: SettingsRow? {
        if case .settings(let row) = self { return row }
        return nil
    }

    public var watch: WatchRow? {
        if case .watch(let row) = self { return row }
        return nil
    }

    public var receipt: ReceiptRow? {
        if case .receipt(let row) = self { return row }
        return nil
    }

    public var document: LibraryDocument? {
        if case .document(let document) = self { return document }
        return nil
    }
}

extension Array {
    func chunked(_ size: Int) -> [ArraySlice<Element>] {
        stride(from: 0, to: count, by: size).map { self[$0..<Swift.min($0 + size, count)] }
    }
}
