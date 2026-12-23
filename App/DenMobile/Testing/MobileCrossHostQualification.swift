#if DEBUG
import DenKit
import DenLibraryClient
import Foundation
import Observation
import SwiftUI

/// Opt-in bridge for #550's real-host qualification. The coordinator supplies only the real browser-created
/// household's access key and loopback Edge address; the app then uses its production recovered session, Keychain,
/// SQLite and presentation graph.
/// Release builds contain none of this entry point.
enum MobileCrossHostQualification {
    static func requested(process: ProcessInfo = .processInfo) -> URL? {
        guard process.environment["DEN_MOBILE_UI_TESTING"] == "1",
              let marker = process.arguments.firstIndex(of: "--mobile-cross-host"),
              process.arguments.indices.contains(marker + 1),
              let url = URL(string: process.arguments[marker + 1]),
              url.scheme == "http", Self.isLoopback(url.host())
        else { return nil }
        return url
    }

    static func isLoopback(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }
}

private struct MobileCrossHostConfiguration: Decodable {
    let runID: String
    let edgeURL: URL
    let seedSession: Bool
    let cleanup: Bool
    let household: HouseholdSession

    var isValid: Bool {
        !runID.isEmpty && runID.count <= 48
            && runID.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" }
            && edgeURL.scheme == "http" && MobileCrossHostQualification.isLoopback(edgeURL.host())
    }
}

@MainActor
@Observable
private final class MobileCrossHostQualificationModel {
    enum Phase { case loading, ready(MobileAppState), cleaned, failed }

    private(set) var phase: Phase = .loading
    private(set) var failure = ""
    private let coordinator: URL

    init(coordinator: URL) { self.coordinator = coordinator }

    func start() async {
        guard case .loading = phase else { return }
        do {
            let transport = TestRunHTTPClient()
            let request = URLRequest(url: coordinator.appending(path: "configuration"))
            let (data, response) = try await transport.data(for: request)
            guard response.statusCode == 200 else { throw QualificationError.configuration }
            let config = try JSONDecoder().decode(MobileCrossHostConfiguration.self, from: data)
            guard config.isValid else { throw QualificationError.configuration }

            let storageRoot = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            ).appending(path: "CrossHostQualification", directoryHint: .isDirectory)
            let support = storageRoot.appending(path: config.runID, directoryHint: .isDirectory)
            let secure = KeychainSecureStore(
                service: "\(DenBuildIdentity.mobileKeychainService).cross-host.\(config.runID)"
            )
            let store = HouseholdSessionStore(secure: secure)
            if config.cleanup {
                try Self.cleanup(store: store, support: support, storageRoot: storageRoot)
                phase = .cleaned
                return
            }
            if config.seedSession {
                Self.clearHostedDefaults()
                guard store.save(config.household) else { throw QualificationError.secureStore }
            } else {
                guard store.load() == .session(config.household) else { throw QualificationError.secureStore }
            }

            try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            let state = MobileAppState(
                secure: secure, http: transport, edgeURL: config.edgeURL,
                localLibraryDirectory: support.appending(path: "Local", directoryHint: .isDirectory),
                pairedLibraryRootDirectory: support.appending(path: "Paired", directoryHint: .isDirectory),
                retiredDiagnosticsDirectory: support.appending(path: "Diagnostics", directoryHint: .isDirectory)
            )
            await state.start()
            phase = .ready(state)
        } catch {
            failure = "Configuration or isolated storage is unavailable."
            phase = .failed
        }
    }

    private static func clearHostedDefaults() {
        UserDefaults.standard.removePersistentDomain(forName: "fi.oxy.den.mobile.hosted-tests")
    }

    private static func cleanup(store: HouseholdSessionStore, support: URL, storageRoot: URL) throws {
        guard store.remove(), store.load() == .missing else { throw QualificationError.secureStore }
        try FileManager.default.removeItem(at: support)
        clearHostedDefaults()
        do {
            _ = try FileManager.default.attributesOfItem(atPath: support.path)
            throw QualificationError.cleanup
        } catch let error as CocoaError where
            error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {}
        guard UserDefaults.standard.persistentDomain(
            forName: "fi.oxy.den.mobile.hosted-tests"
        )?.isEmpty != false else { throw QualificationError.cleanup }
        // Preserve another or failed run's evidence. A successful final run owns the now-empty container too;
        // otherwise every two-pass rehearsal leaves one deterministic Application Support directory behind.
        let remaining = try FileManager.default.contentsOfDirectory(
            at: storageRoot, includingPropertiesForKeys: nil
        )
        if remaining.isEmpty {
            try FileManager.default.removeItem(at: storageRoot)
            guard !FileManager.default.fileExists(atPath: storageRoot.path) else {
                throw QualificationError.cleanup
            }
        }
    }

    private enum QualificationError: Error {
        case configuration
        case secureStore
        case cleanup
    }
}

struct MobileCrossHostQualificationRoot: View {
    @State private var model: MobileCrossHostQualificationModel

    init(coordinator: URL) {
        _model = State(initialValue: MobileCrossHostQualificationModel(coordinator: coordinator))
    }

    var body: some View {
        Group {
            switch model.phase {
            case .loading:
                ProgressView("Opening isolated household…")
                    .accessibilityIdentifier("cross_host_native_loading")
            case .ready(let state):
                MobileRootView(state: state)
            case .cleaned:
                Text("Cross-host qualification artifacts removed")
                    .accessibilityIdentifier("cross_host_native_cleaned")
            case .failed:
                ContentUnavailableView(
                    "Cross-host qualification unavailable", systemImage: "exclamationmark.triangle",
                    description: Text(model.failure)
                )
                .accessibilityIdentifier("cross_host_native_failure")
            }
        }
        .preferredColorScheme(.dark)
        .task { await model.start() }
    }
}
#endif
