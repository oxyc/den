import DenKit

enum ServiceChannelDirectoryPresentation: Equatable {
    case loading
    case content
    case failed
    case absent

    static func resolve(service: WatchService?, state: ServiceDirectoryLoadState) -> Self {
        if service != nil { return .content }
        switch state {
        case .failed: return .failed
        case .loaded: return .absent
        case .idle, .loading, .refreshing: return .loading
        }
    }
}

/// Includes the resolved directory object, not just its id: an ID-only deep link and its later resolution
/// must be different SwiftUI task identities so the mounted channel builds its billboard and rows.
struct ServiceChannelLoadKey: Hashable {
    let service: WatchService?
    let serviceID: Int
    let country: String
    let filter: MediaTypeFilter
}
