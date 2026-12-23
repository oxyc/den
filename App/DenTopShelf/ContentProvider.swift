import Foundation
@preconcurrency import TVServices

final class ContentProvider: TVTopShelfContentProvider {
    override func loadTopShelfContent(
        completionHandler: @escaping @Sendable ((any TVTopShelfContent)?) -> Void
    ) {
        guard let snapshot = SnapshotStore.load(), !snapshot.sections.isEmpty else {
            completionHandler(nil)
            return
        }

        let sections = snapshot.sections.compactMap { source -> TVTopShelfItemCollection<TVTopShelfSectionedItem>? in
            let items = source.items.map { source in
                let item = TVTopShelfSectionedItem(identifier: source.id)
                item.title = source.title
                item.imageShape = source.shape == .hdtv ? .hdtv : .poster
                item.playbackProgress = min(max(source.progress ?? 0, 0), 1)
                item.setImageURL(source.imageURL, for: .screenScale1x)
                item.setImageURL(source.imageURL, for: .screenScale2x)
                item.displayAction = TVTopShelfAction(url: source.displayURL)
                return item
            }
            guard !items.isEmpty else { return nil }
            let section = TVTopShelfItemCollection(items: items)
            section.title = source.title
            return section
        }
        guard !sections.isEmpty else {
            completionHandler(nil)
            return
        }
        completionHandler(TVTopShelfSectionedContent(sections: sections))
    }
}

private enum SnapshotStore {
    static func load() -> TopShelfSnapshot? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "DenAppGroup") as? String,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
        else { return nil }
        return TopShelfSnapshotReader.load(from: container)
    }
}
