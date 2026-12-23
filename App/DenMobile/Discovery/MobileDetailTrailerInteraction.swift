import DenKit

enum MobileDetailTrailerPolicy {
    static func allowsAmbient(autoplay: Bool, reduceMotion: Bool) -> Bool {
        autoplay && !reduceMotion
    }
}

enum MobileDetailTrailerInteraction {
    enum Action: Equatable { case fullscreen, prepareFullscreen, openYouTube(String), none }

    static func doubleTapAction(resolved: ResolvedTrailer, hasInlinePlayer: Bool) -> Action {
        switch resolved {
        case .inline where hasInlinePlayer: .fullscreen
        case .inline: .prepareFullscreen
        case .youtube(let key): .openYouTube(key)
        case .none, .unreachable: .none
        }
    }
}
