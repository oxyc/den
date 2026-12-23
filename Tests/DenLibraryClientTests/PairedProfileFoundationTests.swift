@testable import DenKit
@testable import DenLibraryClient
import Foundation
import Testing

@MainActor
@Suite("Paired profile foundation")
struct PairedProfileFoundationTests {
    private let ownerID = ProfileDirectory.ProfileID(rawValue: "00112233445566778899aabbccddeeff")
    private let kidID = ProfileDirectory.ProfileID(rawValue: "11112222333344445555666677778888")
    private let adultID = ProfileDirectory.ProfileID(rawValue: "22223333444455556666777788889999")
    private let deletedID = ProfileDirectory.ProfileID(rawValue: "3333444455556666777788889999aaaa")

    @Test("choices expose display and policy but no library capability")
    func displaySafeChoices() {
        let choices = PairedProfileChoice.choices(in: directory())

        #expect(choices.map(\.id) == [ownerID, kidID])
        #expect(choices.map(\.role) == [.owner, .kid])
        #expect(choices.map(\.name) == ["Alex", "Kids"])
        #expect(choices[1].avatar == "fox")
        #expect(choices[1].policy.maximumAge == 9)
        #expect(choices[1].policy.unknownRatings == .block)
        let labels = Mirror(reflecting: choices[0]).children.compactMap(\.label)
        #expect(!labels.contains("library"))
        #expect(!labels.contains("key"))
        #expect(!labels.contains("keyVersion"))
    }

    @Test("a valid sticky marker resolves only through the current directory")
    func validSelection() throws {
        let fixture = try selectionFixture()
        try fixture.store.save(kidID, in: directory())

        #expect(fixture.store.selection(in: directory()) == .selected(
            PairedProfileChoice.choices(in: directory())[1]
        ))
        try fixture.store.clear()
        #expect(fixture.store.selection(in: directory()) == .missing)
    }

    @Test("selection persists inside only the supplied household namespace")
    func durableSelection() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "paired-selection-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var store: PairedProfileSelectionStore? = try PairedProfileSelectionStore(stateDirectory: root)
        try store?.save(ownerID, in: directory())
        store = nil
        let reopened = try PairedProfileSelectionStore(stateDirectory: root)

        #expect(reopened.selection(in: directory()) == .selected(
            PairedProfileChoice.choices(in: directory())[0]
        ))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("profile-selection.sqlite").path))
    }

    @Test("Visitor marker is exact, durable, and never aliases a persistent profile")
    func durableVisitorSelection() throws {
        let fixture = try selectionFixture()
        let visit = UUID(uuidString: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee")!

        try fixture.store.saveVisitor(visit)

        #expect(fixture.store.selection(in: directory()) == .visitor(visit))
        let rows = try fixture.table.readAll()
        let marker = try #require(rows["active"])
        #expect(String(decoding: marker, as: UTF8.self).contains(#""mode":"visitor""#))
        #expect(!String(decoding: marker, as: UTF8.self).contains("profileId"))
    }

    @Test("Visitor retirement receipt is atomic with target selection")
    func visitorRetirementReceipt() throws {
        let fixture = try selectionFixture()
        let visit = UUID()
        let receipt = UUID()
        try fixture.store.saveVisitor(visit)
        try fixture.store.beginRetiringVisitor(visit, target: kidID, receipt: receipt)

        #expect(fixture.store.retirement() == .pending(.init(
            version: 1, visitorNamespace: visit, targetProfileId: kidID.rawValue, receipt: receipt
        )))
        #expect(fixture.store.selection(in: directory()) == .visitor(visit))

        try fixture.store.saveRetirementTarget(kidID, in: directory())
        guard case .pending = fixture.store.retirement() else {
            Issue.record("retirement receipt was not retained with the replacement marker")
            return
        }
        #expect(fixture.store.selection(in: directory()) == .selected(
            PairedProfileChoice.choices(in: directory())[1]
        ))

        try fixture.store.clearRetirement()
        #expect(fixture.store.retirement() == .missing)
        #expect(fixture.store.selection(in: directory()) == .selected(
            PairedProfileChoice.choices(in: directory())[1]
        ))
    }

    @Test("corrupt Visitor retirement receipts fail closed")
    func corruptVisitorRetirementReceipt() throws {
        let fixture = try selectionFixture()
        try fixture.table.apply(put: [("visitor-retirement", Data("{".utf8))])

        #expect(fixture.store.retirement() == .invalid)
    }

    @Test("missing, corrupt, and non-canonical markers never select a profile",
          arguments: [
              Data("{".utf8),
              Data(#"{"version":2,"mode":"persistent","profileId":"11112222333344445555666677778888"}"#.utf8),
              Data(#"{"version":1,"mode":"visitor","profileId":"11112222333344445555666677778888"}"#.utf8),
              Data(#"{"version":1,"mode":"visitor","visitorNamespace":"NOT-A-UUID"}"#.utf8),
              Data(#"{"version":1,"mode":"persistent","profileId":"11112222333344445555666677778888","future":true}"#.utf8),
              Data(#"{"version":1,"mode":"persistent","profileId":"1111222233334444555566667777888A"}"#.utf8),
              Data(#"{"version":1,"mode":"persistent","profileId":"short"}"#.utf8),
          ])
    func invalidMarker(data: Data) throws {
        let fixture = try selectionFixture()
        try fixture.table.apply(put: [("active", data)])
        #expect(fixture.store.selection(in: directory()) == .invalid)
    }

    @Test("unknown, deleted, and unsupported Adult ids never restore",
          arguments: [
              "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
              "3333444455556666777788889999aaaa",
              "22223333444455556666777788889999",
          ])
    func unusableSelection(id: String) throws {
        let fixture = try selectionFixture()
        let marker = Data(#"{"version":1,"mode":"persistent","profileId":"\#(id)"}"#.utf8)
        try fixture.table.apply(put: [("active", marker)])
        #expect(fixture.store.selection(in: directory()) == .invalid)
    }

    @Test("saving refuses deleted and unsupported profiles")
    func refusesUnsupportedSave() throws {
        let fixture = try selectionFixture()
        #expect(throws: PairedProfileSelectionStore.SaveError.unsupportedProfile) {
            try fixture.store.save(adultID, in: directory())
        }
        #expect(throws: PairedProfileSelectionStore.SaveError.unsupportedProfile) {
            try fixture.store.save(deletedID, in: directory())
        }
        #expect(fixture.store.selection(in: directory()) == .missing)
    }

    private func selectionFixture() throws -> (store: PairedProfileSelectionStore, table: KeyValueTable) {
        let table = try KeyValueTable(path: ":memory:", table: "profile_selection")
        return (PairedProfileSelectionStore(table: table), table)
    }

    private func directory() -> ProfileDirectory {
        let entries = [
            entry(ownerID, role: .owner, name: "Alex", maximumAge: nil, unknown: .allow),
            entry(kidID, role: .kid, name: "Kids", avatar: "fox", maximumAge: 9, unknown: .block),
            entry(adultID, role: .adult, name: "Adult", maximumAge: nil, unknown: .allow),
            entry(deletedID, role: .kid, name: "Old", maximumAge: 7, unknown: .block, deleted: true),
        ]
        return ProfileDirectory(
            ownerID: ownerID,
            entries: Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) }),
            canonicalDocument: .object([:])
        )
    }

    private func entry(_ id: ProfileDirectory.ProfileID, role: ProfileDirectory.Role, name: String,
                       avatar: String? = nil, maximumAge: Int?, unknown: ProfileDirectory.UnknownRatings,
                       deleted: Bool = false) -> ProfileDirectory.Entry {
        ProfileDirectory.Entry(
            id: id, role: role, display: .init(name: name, avatar: avatar),
            library: .init(keyVersion: 1, key: Data(repeating: UInt8(id.rawValue.first!.asciiValue!), count: 32)),
            policy: .init(maximumAge: maximumAge, unknownRatings: unknown), isDeleted: deleted
        )
    }
}

@Suite("Paired household settings")
struct PairedHouseholdSettingsTests {
    private let id = "0011223344556677"
    private let television = "8899aabbccddeeff"

    @Test("the Owner PIN is observed but never published")
    func pinDoesNotLeak() async {
        let settings = makeSettings()
        let stored = ParentalPINCredential.hashPIN("1234", salt: Data(repeating: 4, count: 16))

        #expect(settings.pinState == .unknown)
        await settings.hydrateSettings(["keys": ["parentalPIN": .string(stored)]])
        #expect(settings.pinState == .unknown, "restored settings are not authenticated control authority")
        settings.acceptPINObservation(.value(.string(stored)))
        #expect(settings.pinState == .stored)
        #expect(settings.verifyOwnerPIN("1234") == .matches)
        #expect(settings.verifyOwnerPIN("9999") == .incorrect)
        let published = await settings.settings()
        #expect(Set(published.keys) == ["devices"])
        #expect(published["keys"] == nil)
        #expect(published["devices"]?["\(id).name"] == .some(.string("Pocket Den")))
    }

    @Test("plain legacy, absent, malformed, and wrong-typed PIN states stay distinct")
    func pinStates() async {
        let settings = makeSettings()

        settings.acceptPINObservation(.value(.string("1234")))
        #expect(settings.verifyOwnerPIN("1234") == .matches)

        settings.acceptPINObservation(.absent)
        #expect(settings.pinState == .absent)
        #expect(settings.verifyOwnerPIN("1234") == .absent)

        settings.acceptPINObservation(.unavailable)
        #expect(settings.pinState == .unavailable)
        #expect(settings.verifyOwnerPIN("1234") == .unavailable)

        settings.acceptPINObservation(.value(.string("hunter2")))
        #expect(settings.pinState == .invalid)
        #expect(settings.verifyOwnerPIN("hunter2") == .invalid)

        settings.acceptPINObservation(.value(.int(1234)))
        #expect(settings.pinState == .invalid)

        settings.invalidatePINObservation()
        #expect(settings.pinState == .unavailable)
        #expect(settings.verifyOwnerPIN("1234") == .unavailable)
    }

    @Test("ordinary apply cannot inject or publish a PIN")
    func applyCannotInjectPIN() async {
        let settings = makeSettings()
        await settings.apply(["keys": ["parentalPIN": .string("1234")]])

        #expect(settings.pinState == .unknown)
        #expect(settings.verifyOwnerPIN("1234") == .unknown)
        #expect((await settings.settings())["keys"] == nil)
    }

    @Test("device updates and mutations still delegate through the composition")
    func devicesDelegate() async {
        let settings = makeSettings()
        let snapshot: [String: [String: ConfigValue?]] = ["devices": [
            "\(television).name": .string("Living room"),
            "\(television).kind": .string("tv"),
        ]]
        await settings.apply(snapshot)
        var devices = await settings.deviceSnapshot()
        #expect(devices.map(\.id).contains(television))
        #expect(await settings.renameDevice("Travel Den"))
        devices = await settings.deviceSnapshot()
        #expect(devices.first { $0.id == id }?.name == "Travel Den")
        #expect(await settings.removeDevice(television))
        devices = await settings.deviceSnapshot()
        #expect(!devices.map(\.id).contains(television))
    }

    private func makeSettings() -> PairedHouseholdSettings {
        PairedHouseholdSettings(devices: LibraryDeviceSettings(identity: .init(id: id), name: "Pocket Den"))
    }
}
