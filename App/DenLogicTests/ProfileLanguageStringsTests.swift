import Foundation
import Testing
@testable import Den

/// `String(localized:locale:)` only formats with the locale; it resolves the language from the process, so a
/// profile whose interface language differs from the device's stayed English. Runtime strings read the
/// profile's bundle through `AppLocalization` instead.
@Suite("Profile language strings")
struct ProfileLanguageStringsTests {
    @Test("a plain string resolves in the profile's language, not the device's",
          arguments: [("es", "Finalizada"), ("sv", "Avslutad")])
    func plainString(language: String, expected: String) {
        #expect(AppLocalization.string("Ended", locale: Locale(identifier: language)) == expected)
        #expect(AppLocalization.string("Ended", locale: Locale(identifier: "en")) == "Ended")
    }

    @Test("a formatted string resolves in the profile's language and keeps its arguments")
    func formattedString() {
        let sv = AppLocalization.format(
            "No sources for episode %lld", locale: Locale(identifier: "sv"), arguments: [Int64(7)]
        )
        #expect(sv.contains("7"))
        #expect(sv != "No sources for episode 7")
    }

    @Test("no source file calls String(localized:locale:)")
    func noLocaleOnlyLookups() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let call = try Regex(#"String\(localized:.*locale:"#)
        var offenders: [String] = []
        for folder in ["Den", "DenMobile", "Shared"] {
            let root = app.appending(path: folder, directoryHint: .isDirectory)
            let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            for case let file as URL in files {
                guard file.pathExtension == "swift" else { continue }
                let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
                for (index, line) in lines.enumerated()
                where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") && line.contains(call) {
                    offenders.append("\(folder)/\(file.lastPathComponent):\(index + 1)")
                }
            }
        }
        #expect(offenders.isEmpty, "use AppLocalization.string/format: \(offenders)")
    }
}
