import Foundation
import XCTest

/// Native half of #550's opt-in real-host rehearsal. A Node coordinator owns the isolated Edge/browser and sends
/// bounded UI actions; this target owns only the real app process and accessibility-tree observations.
@MainActor
final class MobileCrossHostQualificationUITests: XCTestCase {
    private struct Command: Decodable {
        let sequence: Int
        let action: String
        let target: String?
        let value: String?
        let timeoutSeconds: Double?
    }

    private struct Result: Encodable {
        let sequence: Int
        let status: String
        let detail: String?
    }

    // The coordinator protocol intentionally has one branch per bounded UI action; splitting the switch would hide
    // the authoritative command/result pairing without reducing the exercised behavior.
    // swiftlint:disable:next cyclomatic_complexity function_body_length
    func testRealNativeAndBrowserHostsConvergeAcrossProfilesAndRestart() async throws {
        guard let raw = ProcessInfo.processInfo.environment["DEN_CROSS_HOST_COORDINATOR"],
              let coordinator = URL(string: raw), Self.isLoopback(coordinator)
        else { throw XCTSkip("DEN_CROSS_HOST_COORDINATOR is required") }

        var app = try launch(coordinator)
        var sequence = 0
        try await report(.init(sequence: 0, status: "ready", detail: nil), to: coordinator)
        while true {
            guard let command = try await next(after: sequence, from: coordinator) else { continue }
            sequence = command.sequence
            do {
                switch command.action {
                case "finish":
                    try await report(.init(sequence: sequence, status: "passed", detail: nil), to: coordinator)
                    app.terminate()
                    return
                case "terminate":
                    app.terminate()
                case "relaunch":
                    app.terminate()
                    app = try launch(coordinator)
                case "cleanup":
                    app.terminate()
                    try await prepareCleanup(coordinator)
                    app = try launch(coordinator)
                    guard app.descendants(matching: .any)["cross_host_native_cleaned"]
                        .waitForExistence(timeout: command.timeoutSeconds ?? 30)
                    else { throw QualificationError.missing("cross_host_native_cleaned") }
                case "open-url":
                    guard let value = command.value, let url = URL(string: value) else {
                        throw QualificationError.protocolFailure
                    }
                    XCUIDevice.shared.system.open(url)
                case "wait":
                    guard element(command.target, in: app).waitForExistence(
                        timeout: command.timeoutSeconds ?? 20
                    ) else { throw QualificationError.missing(command.target ?? "") }
                case "wait-button":
                    guard app.buttons[command.target ?? ""].waitForExistence(
                        timeout: command.timeoutSeconds ?? 20
                    ) else { throw QualificationError.missing(command.target ?? "") }
                case "absent":
                    let found = element(command.target, in: app)
                    if found.exists {
                        let clock = ContinuousClock()
                        let deadline = clock.now.advanced(by: .seconds(command.timeoutSeconds ?? 5))
                        while found.exists, clock.now < deadline {
                            try await Task.sleep(for: .milliseconds(100), clock: clock)
                        }
                    }
                    guard !found.exists else { throw QualificationError.unexpected(command.target ?? "") }
                case "tap":
                    let found = element(command.target, in: app)
                    guard found.waitForExistence(timeout: command.timeoutSeconds ?? 20) else {
                        throw QualificationError.missing(command.target ?? "")
                    }
                    found.tap()
                case "tap-first":
                    let target = command.target ?? ""
                    let found = app.descendants(matching: .any).matching(identifier: target).firstMatch
                    guard found.waitForExistence(timeout: command.timeoutSeconds ?? 20) else {
                        throw QualificationError.missing(target)
                    }
                    found.tap()
                case "tap-button":
                    let found = app.buttons[command.target ?? ""]
                    guard found.waitForExistence(timeout: command.timeoutSeconds ?? 20) else {
                        throw QualificationError.missing(command.target ?? "")
                    }
                    found.tap()
                case "type":
                    let found = element(command.target, in: app)
                    guard found.waitForExistence(timeout: command.timeoutSeconds ?? 20) else {
                        throw QualificationError.missing(command.target ?? "")
                    }
                    found.tap()
                    found.typeText(command.value ?? "")
                case "switch-profile":
                    try await switchProfile(command.target, pin: command.value, in: app)
                case "snapshot":
                    let found = element(command.target, in: app)
                    guard found.waitForExistence(timeout: command.timeoutSeconds ?? 20) else {
                        throw QualificationError.missing(command.target ?? "")
                    }
                    try await report(
                        .init(sequence: sequence, status: "passed",
                              detail: "exists=1,selected=\(found.isSelected ? 1 : 0),"
                                  + "label=\(found.label),value=\(found.value as? String ?? "")"),
                        to: coordinator
                    )
                    continue
                default:
                    throw QualificationError.unknownAction(command.action)
                }
                try await report(.init(sequence: sequence, status: "passed", detail: nil), to: coordinator)
            } catch {
                let detail = String(describing: error)
                XCTFail("native command \(sequence) \(command.action) failed: \(detail)")
                try? await report(
                    .init(sequence: sequence, status: "failed", detail: detail),
                    to: coordinator
                )
                continue
            }
        }
    }

    private func launch(_ coordinator: URL) throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["DEN_MOBILE_UI_TESTING"] = "1"
        app.launchArguments += [
            "--uitesting", "--mobile-cross-host", coordinator.absoluteString,
            "-ApplePersistenceIgnoreState", "YES",
        ]
        app.launch()
        guard app.wait(for: .runningForeground, timeout: 30) else {
            throw QualificationError.missing("running native app")
        }
        return app
    }

    private func switchProfile(_ identifier: String?, pin: String?, in app: XCUIApplication) async throws {
        guard let identifier, let authority = profileAuthority(fromCardIdentifier: identifier) else {
            throw QualificationError.protocolFailure
        }
        let card = try await revealProfileCard(identifier, in: app)
        card.tap()
        let field = app.descendants(matching: .any)["profile_pin_field"]
        let pinSheet = app.sheets.firstMatch
        if field.waitForExistence(timeout: 1) {
            guard let pin else { throw QualificationError.missing("profile PIN") }
            field.tap()
            field.typeText(pin)
        }

        try await waitForProfileActivation(authority, field: field, pinSheet: pinSheet, in: app)
    }

    private func revealProfileCard(_ identifier: String, in app: XCUIApplication) async throws -> XCUIElement {
        let card = element(identifier, in: app)
        let trigger = element("active_profile_button", in: app)
        let settingsTab = element("mobile_tab_settings", in: app)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(20))
        while clock.now < deadline {
            if card.exists { return card }
            if trigger.exists {
                trigger.tap()
                guard card.waitForExistence(timeout: 20) else {
                    throw QualificationError.missing(identifier)
                }
                return card
            }
            if settingsTab.exists {
                try openProfileSwitcherFromSettings(in: app)
                guard card.waitForExistence(timeout: 20) else {
                    throw QualificationError.missing(identifier)
                }
                return card
            }
            try await Task.sleep(for: .milliseconds(100), clock: clock)
        }
        throw QualificationError.missing(identifier)
    }

    private func waitForProfileActivation(
        _ authority: String, field: XCUIElement, pinSheet: XCUIElement, in app: XCUIApplication
    ) async throws {
        let activeTarget = element("settings_active_profile_\(authority)", in: app)
        let settings = element("mobile_settings", in: app)
        let settingsTab = element("mobile_tab_settings", in: app)
        let pinError = app.descendants(matching: .any)["profile_pin_error"]
        let selectionError = app.descendants(matching: .any)["profile_selection_error"]
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        var requestedSettings = false
        while clock.now < deadline {
            if pinError.exists { throw QualificationError.profileSwitchRejected(pinError.label) }
            if selectionError.exists { throw QualificationError.profileSwitchRejected(selectionError.label) }
            if !field.exists, !pinSheet.exists {
                if settings.exists, activeTarget.exists { return }
                if !settings.exists, !requestedSettings, settingsTab.exists {
                    settingsTab.tap()
                    requestedSettings = true
                }
            }
            try await Task.sleep(for: .milliseconds(100), clock: clock)
        }
        throw QualificationError.profileSwitchTimedOut(
            expected: authority,
            actual: "settings=\(settings.exists),targetMatched=\(activeTarget.exists),"
                + "pinField=\(field.exists),pinSheet=\(pinSheet.exists)"
        )
    }

    private func openProfileSwitcherFromSettings(in app: XCUIApplication) throws {
        let settingsTab = element("mobile_tab_settings", in: app)
        guard settingsTab.waitForExistence(timeout: 20) else {
            throw QualificationError.missing("mobile_tab_settings")
        }
        settingsTab.tap()
        guard element("mobile_settings", in: app).waitForExistence(timeout: 20) else {
            throw QualificationError.missing("mobile_settings")
        }
        let switcher = element("settings_switch_profile", in: app)
        guard switcher.waitForExistence(timeout: 20) else {
            throw QualificationError.missing("settings_switch_profile")
        }
        switcher.tap()
        guard element("profile_switcher", in: app).waitForExistence(timeout: 20) else {
            throw QualificationError.missing("profile_switcher")
        }
    }

    private func profileAuthority(fromCardIdentifier identifier: String) -> String? {
        let prefix = "profile_card_"
        guard identifier.hasPrefix(prefix) else { return nil }
        let authority = String(identifier.dropFirst(prefix.count))
        return authority.isEmpty ? nil : authority
    }

    private func element(_ identifier: String?, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)[identifier ?? ""]
    }

    private func next(after sequence: Int, from coordinator: URL) async throws -> Command? {
        var components = URLComponents(url: coordinator.appending(path: "native/next"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "after", value: String(sequence))]
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 65
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw QualificationError.protocolFailure }
        if http.statusCode == 204 { return nil }
        guard http.statusCode == 200 else { throw QualificationError.protocolFailure }
        return try JSONDecoder().decode(Command.self, from: data)
    }

    private func report(_ result: Result, to coordinator: URL) async throws {
        var request = URLRequest(url: coordinator.appending(path: "native/result"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONEncoder().encode(result)
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 204 else {
            throw QualificationError.protocolFailure
        }
    }

    private func prepareCleanup(_ coordinator: URL) async throws {
        var request = URLRequest(url: coordinator.appending(path: "native/cleanup"))
        request.httpMethod = "POST"
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 204 else {
            throw QualificationError.protocolFailure
        }
    }

    private static func isLoopback(_ url: URL) -> Bool {
        guard url.scheme == "http", let host = url.host()?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    private enum QualificationError: Error {
        case missing(String)
        case profileSwitchRejected(String)
        case profileSwitchTimedOut(expected: String, actual: String)
        case unexpected(String)
        case unknownAction(String)
        case protocolFailure
    }
}
