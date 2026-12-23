@testable import Den
import DenKit
import DenLibraryClient
import Foundation
import Observation
import SwiftUI
import Testing

@MainActor
@Observable
final class MobileRouteShellHarness {
    var scenePhase = ScenePhase.active
}

struct MobileRouteShellHarnessView: View {
    let state: MobileAppState
    let library: LibraryModel
    let router: MobileRouter
    let harness: MobileRouteShellHarness

    var body: some View {
        MobileShell(state: state, library: library, router: router)
            .environment(\.scenePhase, harness.scenePhase)
    }
}

actor HeldMobilePersonHTTP: HTTPClient {
    private var held: [CheckedContinuation<Void, Never>] = []
    private(set) var requestCount = 0

    func releaseCurrent() {
        let current = held
        held.removeAll()
        current.forEach { $0.resume() }
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        let body: Data
        if url.path.hasSuffix("/person/287/combined_credits") {
            body = Data(#"""
            {"id":287,"cast":[{"id":550,"media_type":"movie","title":"Held credit",
             "overview":"","poster_path":"/held-credit.jpg","vote_average":8.4,
             "release_date":"1999-10-15","character":"Lead"}],"crew":[]}
            """#.utf8)
        } else if url.path.hasSuffix("/person/287") {
            body = Data(#"""
            {"id":287,"name":"Held Person","biography":"Held biography",
             "profile_path":"/held-person.jpg","known_for_department":"Acting",
             "birthday":"1963-12-18","place_of_birth":"Test City"}
            """#.utf8)
        } else {
            let response = HTTPURLResponse(
                url: url, statusCode: 404, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
            )!
            return (Data(#"{"status_message":"Not found"}"#.utf8), response)
        }
        requestCount += 1
        await withCheckedContinuation { held.append($0) }
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json", "Cache-Control": "no-store"]
        )!
        return (body, response)
    }
}

@MainActor
@Observable
final class MobilePersonRouteHarness {
    var path: [Int] = []
}

struct MobilePersonRouteHarnessView: View {
    let state: MobileAppState
    let library: LibraryModel
    let harness: MobilePersonRouteHarness

    var body: some View {
        @Bindable var harness = harness
        NavigationStack(path: $harness.path) {
            MobilePersonView(
                personID: TMDBID(rawValue: 287), state: state, library: library,
                context: MobileContentContext(state: state, library: library)
            )
            .navigationDestination(for: Int.self) { _ in
                Text(verbatim: "Covering route").mobilePresentationRoute()
            }
            .mobilePresentationRoute()
        }
        .mobilePresentationNavigation()
        .environment(\.mobilePresentationContext, MobilePresentationContext(
            destinationSelected: true, sceneActive: true, playerCovered: state.nativePlayback.player != nil
        ))
    }
}

@MainActor
final class MobilePersonCoverBackend: @preconcurrency MobilePlayerBackendSeam, @unchecked Sendable {
    let kind = EngineKind.avPlayer
    private(set) var state = MobilePlaybackState.idle
    let audioTracks: [MediaTrack] = []
    let subtitleTracks: [MediaTrack] = []

    func progress() -> AsyncStream<MobilePlaybackProgress> { AsyncStream { _ in } }
    func load(url: URL, headers: [String: String]?, startAt: TimeInterval) async -> Bool {
        state = .loading
        return true
    }
    func play() { state = .playing }
    func pause() { if state != .idle { state = .paused } }
    func stop() { state = .idle }
    func seek(to time: TimeInterval) async {}
    func selectTrack(_ track: MediaTrack) {}
}

@MainActor
final class HeldMobileBoundary {
    private let target: String
    private var continuations: [CheckedContinuation<Void, Never>] = []
    var isWaiting: Bool { !continuations.isEmpty }
    private var holds = true

    init(target: String) { self.target = target }

    func wait(surface: String) async {
        guard surface == target, holds else { return }
        await withCheckedContinuation { continuations.append($0) }
    }

    func release() {
        holds = false
        let waiting = continuations
        continuations.removeAll()
        for continuation in waiting { continuation.resume() }
    }
}

@MainActor
@Observable
final class MobileRouteOwnershipHarness {
    var path: [Int] = []
    var activity: [Int: Bool] = [:]
}

private struct MobileRouteOwnershipProbe: View {
    let depth: Int
    let harness: MobileRouteOwnershipHarness
    @Environment(\.mobilePresentationActivity) private var presentationActivity

    var body: some View {
        Text(verbatim: "Route \(depth)")
            .task(id: presentationActivity.allowsWork) {
                harness.activity[depth] = presentationActivity.allowsWork
            }
            .onDisappear { harness.activity[depth] = false }
    }
}

struct MobileRouteOwnershipHarnessView: View {
    let harness: MobileRouteOwnershipHarness

    var body: some View {
        @Bindable var harness = harness
        NavigationStack(path: $harness.path) {
            MobileRouteOwnershipProbe(depth: 0, harness: harness)
                .mobilePresentationRoute()
                .navigationDestination(for: Int.self) { depth in
                    MobileRouteOwnershipProbe(depth: depth, harness: harness)
                        .mobilePresentationRoute()
                }
        }
        .mobilePresentationNavigation()
        .environment(\.mobilePresentationContext, .active)
    }
}
