@testable import DenKit
import Foundation
import Testing

/// The push's "staged rows differed" line names the field that disagrees, so an idle device re-writing a row can be
/// told from a real edit.
@Suite struct LibraryLogDiagnosticsTests {
    private func film(resume: Double) throws -> WireRow {
        .document(try LibraryDocument(body: [
            "format": .number(4), "kind": .string("title"),
            "title": .object(["type": .string("movie"), "id": .number(65057)]),
            "resume": .object(["value": .number(resume), "at": .array([.number(1_790_000_000_000), .number(0),
                                                                        .string("tv")])]),
        ]))
    }

    @Test func aDocumentNamesItsDifferingField() throws {
        // Two versions of one film's document: a v4 library's every row. Neither is a change of kind.
        #expect(LibraryLog.difference(try film(resume: 0.6), try film(resume: 0.67)) == "doc.resume")
    }

    @Test func aRealChangeOfKindIsStillSaidSo() throws {
        let settings = WireRow.settings(SettingsRow(name: "prefs", managed: [:], device: "tv", known: nil))
        #expect(LibraryLog.difference(settings, try film(resume: 0.6)) == "row kind changed")
    }
}
