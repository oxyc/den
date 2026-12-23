import Foundation

/// One resolution tier's worth of streams, `Identifiable` by its tier so SwiftUI `ForEach` can iterate
/// the groups directly (a bare tuple crashes the type-checker inside a ViewBuilder).
public struct StreamTier<Item>: Identifiable {
    public let tier: Resolution
    public let items: [Item]
    public var id: Resolution { tier }

    public init(tier: Resolution, items: [Item]) {
        self.tier = tier
        self.items = items
    }
}

/// Two-tier source-picker grouping (VX-06): arrange ranked streams under resolution-tier headers
/// (4K → 1080p → 720p → SD → Other) so a manual override is a scannable drill-down on a TV remote,
/// instead of one long flat list. Pure + tested; the app renders the groups with the shared `StreamRow`
/// and keeps rank order (the addon's ranking) inside each tier — Den never re-ranks on-device.
public enum StreamGrouping {
    /// The resolution tiers in display order — highest first; `.unknown` is last and collects the "Other"
    /// bucket (streams an addon didn't tag with a resolution).
    public static let tierOrder: [Resolution] = [.uhd4k, .fullHD1080, .hd720, .sd, .unknown]

    /// A tier header label for the picker.
    public static func tierLabel(_ resolution: Resolution) -> String {
        switch resolution {
        case .uhd4k: return "4K"
        case .fullHD1080: return "1080p"
        case .hd720: return "720p"
        case .sd: return "SD"
        case .unknown: return "Other"
        }
    }

    /// Group items into resolution tiers in `tierOrder`, preserving each item's incoming (rank) order
    /// within its tier. Empty tiers are dropped; unknown-resolution items collect under `.unknown` last.
    /// Generic over the caller's stream type (the app's `RankedStream` on the Sources screen, the player's
    /// `PlayerHost.Stream` in the in-player picker) via a `resolution` accessor.
    public static func byTier<T>(_ items: [T], resolution: (T) -> Resolution) -> [StreamTier<T>] {
        tierOrder.compactMap { tier in
            let group = items.filter { resolution($0) == tier }
            return group.isEmpty ? nil : StreamTier(tier: tier, items: group)
        }
    }
}
