@testable import DenLibraryClient
import DenKit
import Foundation
import Testing

@Suite("Paired connection settings")
struct PairedConnectionSettingsTests {
    @Test("server projection never exposes credential-bearing URL components or tokens")
    func safeServerProjection() async throws {
        let settings = PairedServerSettings()
        await settings.hydrate([
            "servers": [
                "jellyfin": .string("https://Media.Example:8096/jellyfin"),
                "jellyfin.user": .string("private-user"),
            ],
            "keys": ["jellyfin": .string("private-token")],
        ])
        #expect(await settings.snapshot() == nil)
        await settings.authorize(reachedHead: true)
        let connection = try #require(await settings.snapshot()?.first)
        #expect(connection.name == "Jellyfin")
        #expect(connection.origin == "https://media.example:8096")
        #expect(!connection.origin.contains("private"))
        #expect(await settings.settings().isEmpty)
    }

    @Test("server edits publish atomically and a matching log snapshot acknowledges them")
    func serverEditAcknowledgement() async throws {
        let settings = PairedServerSettings()
        await settings.hydrate([:])
        await settings.authorize(reachedHead: true)
        let server = ConnectedServer(
            kind: .plex, url: try #require(URL(string: "https://plex.local:32400/library")),
            userID: nil, token: "secret"
        )
        _ = try #require(await settings.replace(server))
        let staged = await settings.settings()
        #expect(staged["servers"]?["plex"] == .string(server.url.absoluteString))
        #expect(staged["keys"]?["plex"] == .string("secret"))

        await settings.hydrate([
            "servers": ["plex": .string(server.url.absoluteString)],
            "keys": ["plex": .string("secret")],
        ])
        #expect(await settings.settings().isEmpty)
        #expect(await settings.snapshot()?.map(\.origin) == ["https://plex.local:32400"])
    }

    @Test("profile tracker projection and edits keep the SIMKL credential internal")
    func safeTrackerProjection() async throws {
        let settings = PairedPlaybackSettings()
        await settings.hydrateSettings(["keys": ["simkl": .string("secret-token")]])
        await settings.pulled(reachedHead: true, held: [:])
        #expect(settings.trackerSnapshot() == [PairedTrackerConnection(provider: .simkl)])
        let published = await settings.settings()
        #expect(published["keys"]?["simkl"] == .string("secret-token"))

        _ = try #require(settings.editSimklToken(nil))
        #expect(settings.trackerSnapshot()?.isEmpty == true)
        #expect(await settings.settings()["keys"]?["simkl"] == .some(nil))
    }
}
