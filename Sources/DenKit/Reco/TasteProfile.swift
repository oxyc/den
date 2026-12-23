import Foundation

/// The user's taste, assembled from their library (M5-02). Fed to the AI rerank +
/// the exclude-set. `love`/`like` → liked; `dislike` → excluded (V2-14); `seen`/
/// watched → seen. Plus an editable natural-language profile (the anti-black-box moat).
public struct TasteProfile: Sendable, Equatable {
    public let liked: [MediaIdentifier]
    public let disliked: [MediaIdentifier]
    public let seen: [MediaIdentifier]
    public let editableText: String?

    public init(liked: [MediaIdentifier], disliked: [MediaIdentifier],
                seen: [MediaIdentifier], editableText: String? = nil) {
        self.liked = liked
        self.disliked = disliked
        self.seen = seen
        self.editableText = editableText
    }

    public static let empty = TasteProfile(liked: [], disliked: [], seen: [])

    /// Everything to exclude from recommendations (disliked + already seen).
    public var excludeSet: Set<MediaIdentifier> { Set(disliked).union(seen) }
}

public enum TasteProfileBuilder {
    public static func build(from records: [LibraryRecord], editableText: String? = nil) -> TasteProfile {
        var liked: [MediaIdentifier] = []
        var disliked: [MediaIdentifier] = []
        var seen: [MediaIdentifier] = []
        for record in records where record.isActive {
            switch record.reaction.value {
            case .love, .like: liked.append(record.id)
            case .dislike: disliked.append(record.id)
            case .seen: seen.append(record.id)
            case nil: break
            }
            if record.status.value == .watched { seen.append(record.id) }
        }
        return TasteProfile(liked: liked, disliked: disliked,
                            seen: Array(Set(seen)), editableText: editableText)
    }
}
