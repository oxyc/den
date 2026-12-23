import Foundation
import Testing
@testable import DenKit

@Suite("Profile directory projection")
struct ProfileDirectoryTests {
    @Test("a committed directory projects every persistent role and stable library identity")
    func readsAllPersistentProfiles() throws {
        let directory = try ProfileDirectory.read(document())

        #expect(directory.ownerID.rawValue == ownerID)
        #expect(directory.liveEntries.map(\.role) == [.owner, .kid, .adult])
        #expect(directory.entries.count == 3)
        #expect(directory.owner.display == .init(name: "Owner", avatar: "den"))
        #expect(directory.owner.library.keyVersion == 1)
        #expect(directory.owner.library.key.count == 32)

        let kid = try #require(directory.liveEntry(id: .init(rawValue: kidID)))
        #expect(kid.display.name == "Kid")
        #expect(kid.policy == .init(maximumAge: 12, unknownRatings: .block))

        let adult = try #require(directory.liveEntry(id: .init(rawValue: adultID)))
        #expect(adult.library.keyVersion == 3)
        #expect(adult.policy == .init(maximumAge: nil, unknownRatings: .allow))
        #expect(directory.canonicalDocument.object?["futureDirectoryFact"] == .string("kept"))
    }

    @Test("den-core changes a Kid's policy with a later stamp and refuses a profile the directory lacks")
    func appliesKidPolicy() throws {
        let stamp = WireStamp(t: 9_000_000_000_000, c: 0, d: "a1b2c3d4e5f60718")
        let next = try SyncCore.profilesSetPolicy(document(), profile: kidID, maximumAge: 8,
                                                  unknownRatings: .block, at: stamp)
        let kid = try #require(try ProfileDirectory.read(next).liveEntry(id: .init(rawValue: kidID)))
        #expect(kid.policy == .init(maximumAge: 8, unknownRatings: .block))
        let none = try SyncCore.profilesSetPolicy(next, profile: kidID, maximumAge: nil,
                                                  unknownRatings: .allow,
                                                  at: WireStamp(t: stamp.t + 1, c: 0, d: stamp.d))
        #expect(try ProfileDirectory.read(none).liveEntry(id: .init(rawValue: kidID))?.policy
                == .init(maximumAge: nil, unknownRatings: .allow))
        #expect(throws: (any Error).self) {
            try SyncCore.profilesSetPolicy(document(), profile: String(repeating: "f", count: 32), maximumAge: 8,
                                           unknownRatings: .block, at: stamp)
        }
    }

    @Test("a tombstone stays visible for retirement but cannot be selected as live")
    func preservesDeletedProfile() throws {
        var body = try object(document())
        var profiles = try object(body["profiles"])
        var kid = try object(profiles[kidID])
        kid["deleted"] = stamped(.bool(true), clock: 30)
        profiles[kidID] = .object(kid)
        body["profiles"] = .object(profiles)

        let directory = try ProfileDirectory.read(.object(body))

        #expect(directory.entries[.init(rawValue: kidID)]?.isDeleted == true)
        #expect(directory.liveEntry(id: .init(rawValue: kidID)) == nil)
        #expect(directory.liveEntries.map(\.role) == [.owner, .adult])
    }

    @Test("an uncommitted or malformed stored directory fails closed")
    func rejectsUnsafeStoredDocuments() throws {
        var uncommitted = try object(document())
        uncommitted.removeValue(forKey: "migration")
        #expect(throws: (any Error).self) { try ProfileDirectory.read(.object(uncommitted)) }

        var duplicate = try object(document())
        var profiles = try object(duplicate["profiles"])
        var adult = try object(profiles[adultID])
        var library = try object(adult["library"])
        var value = try object(library["value"])
        value["key"] = .string(ownerKey)
        library["value"] = .object(value)
        adult["library"] = .object(library)
        profiles[adultID] = .object(adult)
        duplicate["profiles"] = .object(profiles)
        #expect(throws: (any Error).self) { try ProfileDirectory.read(.object(duplicate)) }
    }

    private let ownerID = "00112233445566778899aabbccddeeff"
    private let kidID = "11112222333344445555666677778888"
    private let adultID = "22223333444455556666777788889999"
    private let ownerKey = "ERERERERERERERERERERERERERERERERERERERERERE="
    private let kidKey = "IiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiIiI="
    private let adultKey = "MzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzMzM="

    private func document() throws -> JSONValue {
        let json = """
        {
          "format":4,"kind":"profiles","schema":1,"owner":"\(ownerID)","futureDirectoryFact":"kept",
          "migration":{"version":1,"attempt":"0123456789abcdef0123456789abcdef",
            "source":{"generation":7,"head":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
            "backup":{"id":"backup-7","digest":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
            "ownerProfile":"\(ownerID)",
            "ownerHead":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},
          "profiles":{
            "\(ownerID)":\(entry(.init(id: ownerID, role: "owner", name: "Owner", avatar: ",\"avatar\":\"den\"",
                                           key: ownerKey, version: 1, age: "null", unknown: "allow", clock: 1))),
            "\(kidID)":\(entry(.init(id: kidID, role: "kid", name: "Kid", avatar: "", key: kidKey,
                                         version: 1, age: "12", unknown: "block", clock: 10))),
            "\(adultID)":\(entry(.init(id: adultID, role: "adult", name: "Adult", avatar: "", key: adultKey,
                                           version: 3, age: "null", unknown: "allow", clock: 20)))
          }
        }
        """
        return try JSONValue.parse(Data(json.utf8))
    }

    private struct FixtureEntry {
        let id: String
        let role: String
        let name: String
        let avatar: String
        let key: String
        let version: Int
        let age: String
        let unknown: String
        let clock: Int
    }

    private func entry(_ value: FixtureEntry) -> String {
        """
        {"id":"\(value.id)","role":"\(value.role)",
         "display":{"value":{"name":"\(value.name)"\(value.avatar)},"at":[\(value.clock),0,"a1b2c3d4e5f60718"]},
         "library":{"value":{"keyVersion":\(value.version),"key":"\(value.key)"},
                    "at":[\(value.clock),1,"a1b2c3d4e5f60718"]},
         "policy":{"value":{"maximumAge":\(value.age),"unknownRatings":"\(value.unknown)"},
                   "at":[\(value.clock),2,"a1b2c3d4e5f60718"]},
         "deleted":{"value":false,"at":[\(value.clock),3,"a1b2c3d4e5f60718"]}}
        """
    }

    private func object(_ value: JSONValue?) throws -> [String: JSONValue] {
        try #require(value?.object)
    }

    private func stamped(_ value: JSONValue, clock: Int) -> JSONValue {
        .object(["value": value, "at": .array([.number(Double(clock)), .number(0), .string("a1b2c3d4e5f60718")])])
    }
}
