import Foundation
import Testing

/// Loads recorded upstream JSON from the shared `Fixtures/` tree (copied into the
/// test bundle via `.copy("Fixtures")`). The wire is the single source of truth
/// (TESTING §5): the same bytes feed Swift Codable here and den-edge Zod.
enum Fixtures {
    /// Raw bytes for `Fixtures/<relativePath>` (e.g. `"tmdb/movie_550.json"`).
    static func data(_ relativePath: String) throws -> Data {
        let components = relativePath.split(separator: "/").map(String.init)
        let name = components.last ?? relativePath
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let subdir = components.dropLast().joined(separator: "/")

        guard let url = Bundle.module.url(
            forResource: base,
            withExtension: ext.isEmpty ? nil : ext,
            subdirectory: subdir.isEmpty ? "Fixtures" : "Fixtures/\(subdir)"
        ) else {
            throw FixtureError.notFound(relativePath)
        }
        return try Data(contentsOf: url)
    }

    /// File URL for a fixture (e.g. media files for player integration tests).
    static func url(_ relativePath: String) throws -> URL {
        let components = relativePath.split(separator: "/").map(String.init)
        let name = components.last ?? relativePath
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let subdir = components.dropLast().joined(separator: "/")
        guard let url = Bundle.module.url(
            forResource: base,
            withExtension: ext.isEmpty ? nil : ext,
            subdirectory: subdir.isEmpty ? "Fixtures" : "Fixtures/\(subdir)"
        ) else {
            throw FixtureError.notFound(relativePath)
        }
        return url
    }

    /// Decode a fixture into `T` with the supplied decoder (defaults to a plain one).
    static func decode<T: Decodable>(
        _ type: T.Type = T.self,
        from relativePath: String,
        using decoder: JSONDecoder = JSONDecoder()
    ) throws -> T {
        try decoder.decode(T.self, from: data(relativePath))
    }

    enum FixtureError: Error, CustomStringConvertible {
        case notFound(String)
        var description: String {
            switch self {
            case .notFound(let path):
                return "fixture not found: Fixtures/\(path) (is it added under Tests/DenKitTests/Fixtures and copied?)"
            }
        }
    }
}
