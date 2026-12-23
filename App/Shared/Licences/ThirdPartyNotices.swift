import Foundation

/// One third-party component the app ships, with its licence text bundled beside this file
/// (`App/Shared/Licences/<file>.txt`, copied verbatim from the component's source). Read by the Licences screen on
/// tvOS and iOS. TMDB's attribution is not here: it stays with the source credits in Settings › About.
struct ThirdPartyNotice: Identifiable, Hashable {
    let name: String
    let licence: String
    let file: String
    var id: String { file }

    /// The bundled text, or nil when the resource is missing from the build.
    var text: String? {
        Bundle.main.url(forResource: file, withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    /// The text split at blank lines, so a long licence renders as a lazy list of paragraphs.
    var paragraphs: [String] {
        (text ?? "").components(separatedBy: "\n\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    static let all: [ThirdPartyNotice] = [
        ThirdPartyNotice(name: "FFmpeg", licence: "LGPL-2.1-or-later", file: "ffmpeg"),
        ThirdPartyNotice(name: "AetherEngine", licence: "LGPL-3.0 with App Store exception", file: "aetherengine"),
        ThirdPartyNotice(name: "dav1d", licence: "BSD-2-Clause", file: "dav1d"),
        ThirdPartyNotice(name: "zimg", licence: "WTFPL", file: "zimg"),
        ThirdPartyNotice(name: "libzvbi", licence: "LGPL-2.0-or-later", file: "libzvbi"),
        ThirdPartyNotice(name: "LibDovi", licence: "MIT", file: "libdovi"),
        ThirdPartyNotice(name: "Nuke", licence: "MIT", file: "nuke"),
        ThirdPartyNotice(name: "SMBClient", licence: "MIT", file: "smbclient"),
        ThirdPartyNotice(name: "swift-sodium and libsodium", licence: "ISC", file: "swift-sodium"),
        ThirdPartyNotice(name: "den-core", licence: "MIT", file: "den-core"),
        ThirdPartyNotice(name: "Rust crates in den-core", licence: "MIT, Apache-2.0, BSD-3-Clause, MPL-2.0",
                         file: "den-core-crates"),
    ]
}
