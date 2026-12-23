import Foundation

enum MobileSearchPresentation {
    #if DEBUG
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed
    }

    struct Snapshot: Equatable {
        let destination: MobileSearchModel.Destination
        let allowsRemoteSearch: Bool
        let showsDestinationMenu: Bool
        let showsLocalOnlyLanding: Bool
        let phase: Phase
    }
    #endif

    static let initialFocusDelay: Duration = .milliseconds(120)

    static func destinations(allowsRemoteSearch: Bool) -> [MobileSearchModel.Destination] {
        allowsRemoteSearch ? [.explore, .people] : [.explore]
    }

    static func destination(
        _ requested: MobileSearchModel.Destination, allowsRemoteSearch: Bool
    ) -> MobileSearchModel.Destination {
        allowsRemoteSearch ? requested : .explore
    }

}
