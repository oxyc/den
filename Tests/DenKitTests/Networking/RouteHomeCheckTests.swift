import CryptoKit
import Foundation
import Testing
@testable import DenKit

@Suite("RouteHomeCheck")
struct RouteHomeCheckTests {
    private static let keys = LibraryWire.Keys(libraryKey: SymmetricKey(data: Data(repeating: 0x41, count: 32)))
    private static let candidate = URL(string: "https://edge.invalid")!

    private actor UpgradeRequired: HTTPClient {
        private(set) var requests = 0
        func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            requests += 1
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 426, httpVersion: nil,
                                            headerFields: nil)!)
        }
    }

    private actor Observed {
        private(set) var value: (String, Int?)?
        func set(_ libraryID: String, _ minimum: Int?) { value = (libraryID, minimum) }
    }

    @Test("the probe speaks the household wire")
    func householdWire() {
        #expect(RouteHomeCheck.householdWireVersion == 5)
    }

    @Test("an upgrade-required answer is remembered, told to the observer, and ends later probes")
    func terminalRefusal() async {
        let http = UpgradeRequired()
        let check = RouteHomeCheck(http: http, keys: { Self.keys })
        let observed = Observed()
        check.observeUpdateRequired { libraryID, minimum in await observed.set(libraryID, minimum) }

        #expect(!(await check.holdsLibrary(Self.candidate)))
        #expect(!(await check.holdsLibrary(Self.candidate)))
        #expect(await http.requests == 1)
        let value = await observed.value
        #expect(value?.0 == Self.keys.id && value?.1 == nil)
        #expect(check.requirement(for: Self.keys.id) != nil)
    }

    @Test("a requirement remembered before an observer arrives is replayed to it")
    func replay() async {
        let check = RouteHomeCheck(http: UpgradeRequired(), keys: { Self.keys })
        _ = await check.holdsLibrary(Self.candidate)
        let observed = Observed()
        let seen = AsyncStream<Void>.makeStream()
        check.observeUpdateRequired { libraryID, minimum in
            await observed.set(libraryID, minimum)
            seen.continuation.yield()
        }
        for await _ in seen.stream { break }
        #expect(await observed.value?.0 == Self.keys.id)
    }

    @Test("an unknown library has no requirement, and no key fails the check without a request")
    func absent() async {
        let http = UpgradeRequired()
        let check = RouteHomeCheck(http: http, keys: { nil })
        #expect(check.requirement(for: "library") == nil)
        #expect(!(await check.holdsLibrary(Self.candidate)))
        #expect(await http.requests == 0)
    }
}
