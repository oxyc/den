import Foundation

public enum SharePlayActivationOutcome: Equatable, Sendable {
    case started
    case cancelled
    case unavailable
    case failed
}

public enum SharePlayActivationNotice: Equatable, Sendable {
    case unavailable
    case failed

    public init?(_ outcome: SharePlayActivationOutcome) {
        switch outcome {
        case .unavailable: self = .unavailable
        case .failed: self = .failed
        case .started, .cancelled: return nil
        }
    }
}

public enum SharePlayAvailability {
    public static func isEnabled(in bundle: Bundle = .main) -> Bool {
        guard let value = bundle.object(forInfoDictionaryKey: "DenSharePlayEnabled") else { return false }
        if let flag = value as? Bool { return flag }
        return (value as? NSString)?.boolValue ?? false
    }
}

/// Owns one activation through its result. The generation fence matters because GroupActivity activation can finish
/// normally while a cancelled player is being replaced, and that result must not publish into the replacement UI.
@MainActor
public final class SharePlayActivationRequest {
    private var generation: UInt64 = 0
    private var task: Task<Void, Never>?

    public init() {}

    public var isRunning: Bool { task != nil }

    @discardableResult
    public func start(
        activate: @escaping @MainActor () async -> SharePlayActivationOutcome,
        stillOwnsPlayer: @escaping @MainActor () -> Bool,
        receive: @escaping @MainActor (SharePlayActivationOutcome) -> Void
    ) -> Bool {
        guard task == nil else { return false }
        generation &+= 1
        let expected = generation
        task = Task { @MainActor [weak self] in
            let outcome = await activate()
            guard let self, self.generation == expected, !Task.isCancelled else { return }
            self.task = nil
            guard stillOwnsPlayer() else { return }
            receive(outcome)
        }
        return true
    }

    public func cancel() {
        generation &+= 1
        task?.cancel()
        task = nil
    }
}
