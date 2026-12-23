import DenKit
import Foundation

/// Cross-platform recovery-code orchestration. Library keys remain capability-confined: SwiftUI receives only
/// display-safe status, the deliberately one-time code, and opaque redemption/draft handles.
@MainActor
public final class RecoveryCodeService {
    public struct Status: Equatable, Sendable {
        public struct Live: Equatable, Sendable {
            public let createdAt: Date
            public let deviceName: String
            public let opens: Int
            public let lastOpenedAt: Date?
            public let reposted: Bool
        }

        public let live: Live?
        public let broken: Bool
        public let notices: [String]

        init(_ status: RecoveryKeeper.Status) {
            live = status.live.map {
                Live(createdAt: $0.createdAt, deviceName: $0.byName, opens: $0.opens,
                     lastOpenedAt: $0.lastOpenedAt, reposted: $0.reposted)
            }
            broken = status.broken
            notices = status.notices
        }
    }

    public enum MakeResult {
        case ready(Draft)
        case full
        case collision
        case waits
        case unavailable(String)
    }

    public enum ConfirmResult: Equatable, Sendable {
        case confirmed
        case incorrectGroup
        case authorityLost
        case revocationFailed
        case lost(String)
        case failed
    }

    /// Owns one presentation's in-flight creation. Cancellation advances a private generation as well as cancelling
    /// the task because derivation and network clients can still finish normally while unwinding cancellation. A late
    /// draft is abandoned here, before its one-time code can cross back into a dismissed or replaced presentation.
    @MainActor public final class Creation {
        private let service: RecoveryCodeService
        private var generation: UInt64 = 0
        private var task: Task<Void, Never>?

        fileprivate init(service: RecoveryCodeService) {
            self.service = service
        }

        public var isRunning: Bool { task != nil }

        @discardableResult
        public func start(receive: @escaping @MainActor (MakeResult) -> Void) -> Bool {
            guard task == nil else { return false }
            generation &+= 1
            let expected = generation
            task = Task { @MainActor [service, weak self] in
                let result = await service.make()
                guard let self, self.generation == expected, !Task.isCancelled else {
                    if case .ready(let draft) = result { await draft.cancel() }
                    return
                }
                self.task = nil
                receive(result)
            }
            return true
        }

        public func invalidate() {
            generation &+= 1
            task?.cancel()
            task = nil
        }
    }

    /// A one-time code ceremony. The locator, sealed key and prior-live set never cross this capability boundary.
    @MainActor public final class Draft {
        public let code: String
        private let keeper: RecoveryKeeper
        private let prepared: RecoveryKeeper.Prepared
        private let baseLive: Set<String>
        private let isAuthorized: @MainActor () -> Bool
        private enum State { case active, confirming(cancelRequested: Bool), ended }
        private var state = State.active

        fileprivate init(keeper: RecoveryKeeper, prepared: RecoveryKeeper.Prepared, baseLive: Set<String>,
                         isAuthorized: @escaping @MainActor () -> Bool) {
            self.keeper = keeper
            self.prepared = prepared
            self.baseLive = baseLive
            self.isAuthorized = isAuthorized
            code = prepared.code
        }

        public func confirm(lastGroup: String) async -> ConfirmResult {
            guard case .active = state else { return .failed }
            let normalized = RecoveryCodeService.normalizedGroup(lastGroup)
            guard normalized == prepared.lastGroup else { return .incorrectGroup }
            guard isAuthorized() else {
                state = .ended
                await keeper.abandon(prepared.locator)
                return .authorityLost
            }
            // `keeper.confirm` suspends while the compare-and-set is in flight. Mark that boundary before awaiting
            // so background/disappearance cancellation cannot run the pending-only abandon path after promotion.
            state = .confirming(cancelRequested: false)
            let result = await keeper.confirm(prepared, baseLive: baseLive)
            let cancellationRequested = if case .confirming(let requested) = state { requested } else { true }
            let stillAuthorized = isAuthorized()
            if cancellationRequested || !stillAuthorized {
                state = .ended
                // Cancellation or authority loss can arrive while the compare-and-set is in flight. Remove this
                // exact ceremony whether still pending or newly live; `cancel` must not race it with `abandon`.
                guard await keeper.discard(prepared) else { return .revocationFailed }
                return stillAuthorized ? .failed : .authorityLost
            }
            switch result {
            case .ok:
                state = .ended
                return .confirmed
            case .lost(let message):
                state = .ended
                return .lost(message)
            case .failed:
                state = .active
                return .failed
            }
        }

        public func cancel() async {
            switch state {
            case .active:
                state = .ended
                await keeper.abandon(prepared.locator)
            case .confirming:
                // Confirmation owns cleanup from this point: after its in-flight write settles it discards the
                // exact prepared entry, which is safe for both pending and live states.
                state = .confirming(cancelRequested: true)
            case .ended:
                return
            }
        }
    }

    /// An opened library key that UI can approve or discard but cannot inspect.
    public final class Redemption: @unchecked Sendable {
        private let key: Data

        init(key: Data) { self.key = key }

        public func adopt<Result: Sendable>(using action: @Sendable (Data) async -> Result) async -> Result {
            await action(key)
        }
    }

    private let keeper: @MainActor () async -> RecoveryKeeper?
    private let libraryKey: @MainActor () async -> Data?
    private let authority: @MainActor () -> String?

    public init(keeper: @escaping @MainActor () async -> RecoveryKeeper?,
                libraryKey: @escaping @MainActor () async -> Data?,
                authority: @escaping @MainActor () -> String?) {
        self.keeper = keeper
        self.libraryKey = libraryKey
        self.authority = authority
    }

    /// A view-scoped creation owner. Each recovery-code presentation should keep one for its lifetime.
    public func creation() -> Creation { Creation(service: self) }

    public func status() async -> Status? {
        guard let expectedAuthority = authority(), let keeper = await keeper(),
              authority() == expectedAuthority, let status = await keeper.reconcile(),
              authority() == expectedAuthority else { return nil }
        return Status(status)
    }

    public func makingWaits() async -> Bool { await keeper()?.makingWaits() ?? false }

    public func make() async -> MakeResult {
        guard let expectedAuthority = authority(), let keeper = await keeper(),
              let key = await libraryKey(), key.count == 32 else {
            return .unavailable("This device’s library isn’t ready yet. Try again in a moment.")
        }
        do {
            let prepared = try await keeper.prepare(libraryKey: key)
            switch await keeper.begin(prepared) {
            case .ok(let baseLive):
                guard authority() == expectedAuthority else {
                    await keeper.abandon(prepared.locator)
                    return .unavailable("Your profile changed. Make a new recovery code as the Owner.")
                }
                return .ready(Draft(
                    keeper: keeper,
                    prepared: prepared,
                    baseLive: baseLive,
                    isAuthorized: { [weak self] in self?.authority() == expectedAuthority }
                ))
            case .full: return .full
            case .taken: return .collision
            case .waits: return .waits
            case .failed: return .unavailable("Couldn’t save the code. Check that this device is online.")
            }
        } catch is RecoveryKeeper.DeriveTimedOut {
            return .unavailable(RecoveryKeeper.deviceCouldNot.make)
        } catch {
            DenLog.shared.error(.library, "recovery: a code couldn't be made: \(DenLog.errorClass(error))")
            return .unavailable("Couldn’t make a code. Try again in a moment.")
        }
    }

    public func turnOff() async -> Bool {
        guard let expectedAuthority = authority(), let keeper = await keeper(),
              authority() == expectedAuthority else { return false }
        let turnedOff = await keeper.turnOff()
        return turnedOff && authority() == expectedAuthority
    }

    public nonisolated static func redeem(_ text: String, http: any HTTPClient, edgeURL: URL)
        async -> Result<Redemption, RecoveryKeeper.RedeemError> {
        switch await RecoveryKeeper.redeem(text, http: http, baseURL: edgeURL) {
        case .success(let key): .success(Redemption(key: key))
        case .failure(let error): .failure(error)
        }
    }

    nonisolated static func normalizedGroup(_ value: String) -> String {
        value.filter { !$0.isWhitespace && $0 != "-" }.uppercased()
    }
}
