import AppIntents
import Foundation
import Observation

/// A foreground App Intent launches Den before `perform()` runs. The app's SwiftUI shell and the intent are
/// nevertheless created independently, so this small mailbox is the hand-off point between the system and the
/// existing Router. Keeping navigation here (rather than teaching the intents about views) also preserves the
/// profile and parental gates already enforced by RootView and AppModel.
@MainActor
@Observable
final class DenSystemIntentCenter {
    struct Request: Equatable, Identifiable {
        enum Action: Equatable {
            case search(String)
            case play(String)
        }

        let id = UUID()
        let action: Action
    }

    static let shared = DenSystemIntentCenter()
    private(set) var pending: Request?

    func submit(_ action: Request.Action) {
        pending = Request(action: action)
    }

    func take(_ id: UUID) -> Request.Action? {
        guard pending?.id == id else { return nil }
        defer { pending = nil }
        return pending?.action
    }
}

/// Lets Siri route “search Den for …” into the app's real search screen. This is a system intent rather than
/// a custom App Shortcut: the latter has no tvOS UI, while the system search schema is supported on tvOS.
struct SearchDenIntent: ShowInAppSearchResultsIntent {
    static let title: LocalizedStringResource = "Search Den"
    static let description = IntentDescription("Find movies and TV shows in Den.")
    static let searchScopes: [StringSearchScope] = [.movies, .tv]
    static let openAppWhenRun = true

    @Parameter(title: "Search")
    var criteria: StringSearchCriteria

    func perform() async throws -> some IntentResult {
        let term = criteria.term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return .result() }
        await DenSystemIntentCenter.shared.submit(.search(term))
        return .result()
    }
}

/// The video-domain system intent used by Siri for “play … in Den”. Den resolves the spoken term after the app
/// is foregrounded because source selection, profile policy, and playback all belong to the active TV session.
struct PlayDenVideoIntent: PlayVideoIntent {
    static let title: LocalizedStringResource = "Play in Den"
    static let description = IntentDescription("Find and play a movie or TV show in Den.")
    static let supportedCategories: [VideoCategory] = [.movies, .tv]
    static let openAppWhenRun = true

    @Parameter(title: "Title")
    var term: String

    func perform() async throws -> some IntentResult {
        let requested = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requested.isEmpty else { return .result() }
        await DenSystemIntentCenter.shared.submit(.play(requested))
        return .result()
    }
}
