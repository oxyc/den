import Foundation

/// Remembers what the link has proven able to deliver, so the next pick can avoid a source too heavy to
/// stream. Persisted in defaults because the useful comparison is across evenings, not within one session.
///
/// **Ready and prepared sources get separate estimates.** A ready source streams directly at full link speed;
/// a prepared source may arrive on a slower delivery path. Keeping them separate avoids capping ready sources.
///
/// **So are home and away.** An iPhone or iPad away from home measures that network, not the household link.
public enum DeliveryRateStore {
    public enum Mode: String, Sendable {
        case ready, prepared
        public init(needsPreparation: Bool) { self = needsPreparation ? .prepared : .ready }
    }

    public enum Network: String, Sendable {
        case home, away
        public init(reachesHome: Bool) { self = reachesHome ? .home : .away }
    }

    /// Home keeps the key it has always had, so an estimate recorded before networks were told apart still applies.
    private static func key(_ mode: Mode, _ network: Network) -> String {
        network == .home ? "den.deliveryRate.\(mode.rawValue)" : "den.deliveryRate.away.\(mode.rawValue)"
    }

    public static func estimate(_ mode: Mode, network: Network = .home,
                                defaults: UserDefaults = .standard) -> DeliveryRateEstimate? {
        guard let data = defaults.data(forKey: key(mode, network)) else { return nil }
        return try? JSONDecoder().decode(DeliveryRateEstimate.self, from: data)
    }

    /// Record a rate observed while playback was STARVING — the only moment that measures capacity.
    public static func record(_ mbps: Double, mode: Mode, network: Network = .home,
                              now: Date = Date(), defaults: UserDefaults = .standard) {
        let existing = estimate(mode, network: network, defaults: defaults)
        guard let updated = DeliveryRate.recording(mbps, into: existing, now: now), updated != existing,
              let data = try? JSONEncoder().encode(updated) else { return }
        defaults.set(data, forKey: key(mode, network))
        DenLog.shared.info(.player, "delivery rate (\(mode.rawValue), \(network.rawValue)) now "
                           + "\(String(format: "%.1f", updated.mbps)) Mbps")
    }

    public static func ceiling(_ mode: Mode, network: Network = .home, now: Date = Date(),
                               defaults: UserDefaults = .standard) -> Double? {
        DeliveryRate.ceiling(estimate(mode, network: network, defaults: defaults), now: now)
    }
}
