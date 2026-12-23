import Foundation
import Testing
@testable import DenKit

@Suite("Encrypted library device directory")
struct LibraryDeviceDirectoryTests {
    private let local = "0011223344556677"
    private let remote = "8899aabbccddeeff"

    @Test("known fields are projected, unknown fields survive, and malformed values are refused")
    func applyAndProject() throws {
        var directory = LibraryDeviceDirectory()
        let oversized = String(repeating: "x", count: 129) + ".name"
        let result = directory.apply([
            "\(remote).name": .string("Samsung TV"),
            "\(remote).kind": .string("tv"),
            "\(remote).seen": .int(2_000),
            "\(remote).pending": .stringArray(["https://addon.example/manifest.json"]),
            "\(remote).format": .int(4),
            "\(remote).control": .int(1),
            "\(remote).played": .int(1_000),
            "\(remote).colour": .string("blue"),
            "wrong.name": .int(3),
            "nodot": .bool(true),
            oversized: .string("not a device"),
        ], identity: .init(id: local))

        #expect(result.changed)
        #expect(result.rejected == ["wrong.name", "nodot", oversized])
        let device = try #require(directory.devices().first)
        #expect(device.name == "Samsung TV")
        #expect(device.kind == "tv")
        #expect(device.seen == Date(timeIntervalSince1970: 2))
        #expect(device.pendingCount == 1)
        #expect(device.format == 4)
        #expect(device.controlVersion == 1)
        #expect(device.played == Date(timeIntervalSince1970: 1))
        #expect(directory.managedValues["\(remote).colour"] == .some(.string("blue")))
        #expect(directory.managedValues["wrong.name"] == nil)
    }

    @Test("display projection is deterministic and never contains the household play capability")
    func orderingAndPlayTarget() throws {
        let key = Pairing.newPlayKey()
        var directory = LibraryDeviceDirectory(entries: [
            "\(remote).name": .string("LG TV"),
            "\(remote).kind": .string("tv"),
            "\(remote).seen": .int(3_000),
            "\(remote).play": .string(key),
            "\(remote).control": .int(1),
            "\(local).name": .string("iPhone"),
            "\(local).kind": .string("browser"),
            "\(local).seen": .int(1_000),
            "aabbccddeeff0011.name": .string("Web"),
            "aabbccddeeff0011.kind": .string("browser"),
            "aabbccddeeff0011.seen": .int(2_000),
        ])

        #expect(directory.devices(localID: local).map(\.id) == [local, remote, "aabbccddeeff0011"])
        let target = try #require(directory.playTarget(for: remote))
        #expect(target.name == "LG TV")
        #expect(target.key.count == 32)
        #expect(target.controlVersion == 1)

        _ = directory.set("play", for: remote, to: .string("not-a-key"))
        #expect(directory.playTarget(for: remote) == nil)
        _ = directory.set("play", for: remote, to: .string(key))
        _ = directory.set("kind", for: remote, to: .string("browser"))
        #expect(directory.playTarget(for: remote) == nil, "only a TV is a household play/control target")
    }

    @Test("legacy TV ids remain visible but cannot become playback capabilities")
    func legacyDeviceProjection() throws {
        let legacy = "livingroomtv7"
        let key = Pairing.newPlayKey()
        var directory = LibraryDeviceDirectory()
        let result = directory.apply([
            "\(legacy).name": .string("LG TV"),
            "\(legacy).kind": .string("tv"),
            "\(legacy).play": .string(key),
        ], identity: .init(id: local))

        #expect(result.rejected.isEmpty)
        #expect(try #require(directory.devices().first { $0.id == legacy }).name == "LG TV")
        #expect(directory.playTarget(for: legacy) == nil)
        let removed = directory.remove(legacy)
        #expect(removed)
        #expect(!directory.devices().contains { $0.id == legacy })
    }

    @Test("clears remain tombstones and removal covers uncached capabilities")
    func tombstonesAndRemoval() {
        var directory = LibraryDeviceDirectory(entries: [
            "\(remote).name": .string("TV"),
            "\(remote).colour": .string("blue"),
            "aabbccddeeff0011.name": .string("Web"),
        ])
        let applied = directory.apply(["\(remote).colour": nil], identity: .init(id: local))
        #expect(applied.removedDeviceIDs == [remote])
        #expect(directory.managedValues["\(remote).colour"] == .some(nil))

        _ = directory.remove(remote)
        for field in ["name", "kind", "seen", "pending", "format", "play", "control", "played", "colour"] {
            #expect(directory.managedValues["\(remote).\(field)"] == .some(nil))
        }
        #expect(directory.managedValues["aabbccddeeff0011.name"] == .some(.string("Web")))
        let removedDotted = directory.remove("dotted.id")
        let setDotted = directory.set("name", for: "dotted.id", to: .string("ambiguous"))
        let clearedDotted = directory.clear("name", for: "dotted.id")
        #expect(!removedDotted)
        #expect(!setDotted)
        #expect(!clearedDotted)
    }

    @Test("legacy aliases collapse into the installation row and current values win")
    func aliasMigration() {
        let legacy = "legacy-profile-uuid"
        var directory = LibraryDeviceDirectory(entries: [
            "\(legacy).name": .string("Old name"),
            "\(legacy).kind": .string("tv"),
            "\(local).name": .string("Current name"),
        ])
        let migrated = directory.migrateAliases(.init(id: local, aliases: [legacy]))
        #expect(migrated)
        #expect(directory.value("name", for: local) == .string("Current name"))
        #expect(directory.value("kind", for: local) == .string("tv"))
        #expect(directory.managedValues["\(legacy).name"] == .some(nil))
        #expect(directory.managedValues["\(legacy).kind"] == .some(nil))

        let result = directory.apply([
            "\(legacy).name": .string("Stale name"),
            "\(legacy).played": .int(8_000),
        ], identity: .init(id: local, aliases: [legacy]))
        #expect(result.changed)
        #expect(directory.value("name", for: local) == .string("Current name"))
        #expect(directory.value("played", for: local) == .int(8_000))
        #expect(directory.managedValues["\(legacy).played"] == .some(nil))
    }

    @Test("control preserves every compatible v1-or-newer version and rejects invalid values")
    func controlValidation() throws {
        let key = Pairing.newPlayKey()
        var directory = LibraryDeviceDirectory()
        let wrong = directory.apply(["\(remote).control": .string("1")], identity: .init(id: local))
        #expect(wrong.rejected == ["\(remote).control"])

        let invalidZero = directory.apply([
            "\(remote).kind": .string("tv"),
            "\(remote).play": .string(key),
            "\(remote).control": .int(0),
        ], identity: .init(id: local))
        #expect(invalidZero.rejected == ["\(remote).control"])
        #expect(directory.devices().first?.controlVersion == nil)
        #expect(directory.playTarget(for: remote)?.controlVersion == nil)

        let compatible = directory.apply(["\(remote).control": .int(2)], identity: .init(id: local))
        #expect(compatible.rejected.isEmpty)
        #expect(directory.playTarget(for: remote)?.controlVersion == 2)
    }
}
