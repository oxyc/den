import DenKit
import Foundation

/// Den on the web: the build's `DEN_EDGE_WEB_HOST`. Every handoff to a page there is built from it, and a build that
/// names none has no handoff links at all — the views that show one hide it.
enum DenWeb {
    static var origin: URL? { DenServerConfiguration.current.web }

    /// `<origin>/settings#<section>`, or nil without an origin.
    static func settings(_ section: String, origin: URL? = DenWeb.origin) -> URL? {
        guard let origin, var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.path = "/settings"
        components.fragment = section
        return components.url
    }

    /// `<origin>/<path>`, or nil without an origin.
    static func page(_ path: String, origin: URL? = DenWeb.origin) -> URL? {
        guard let origin, var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.path = "/" + path
        return components.url
    }
}
