import Foundation
import Testing
@testable import DenKit

/// A `426` a short-lived client on an older wire met, stored as if it had refused this build.
@Suite("A stored update requirement this build already meets")
struct LibraryUpdateRequirementTests: LibraryV4Testing {
    @Test("one the build already met is dropped at the next launch, and a real one is kept",
          arguments: [("5 5", false), ("5 4", false), ("5 6", true), ("5 -", true)])
    func storedRefusal(stored: String, blocks: Bool) async throws {
        try await withLibraryLogFixture(prefix: "update-requirement") { fixture in
            do {
                let table = try KeyValueTable(path: fixture.statePath, table: "library_log_\(keys.id)")
                try table.apply(put: [(key: "updateRequired", value: Data(stored.utf8))])
            }
            let tv = try fixture.log { try log(FakeLibraryEdge(missing: true), statePath: $0, wire: 5) }
            #expect(await tv.updateRequestBlocked == blocks)
            #expect(await tv.format.updateRequired == blocks)
        }
    }
}
