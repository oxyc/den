import DenKit

extension AtlasAccessPolicy {
    /// The policy den-atlas is asked under for this session: its owner-managed numeric policy, plus the Kid
    /// audience gate when - and only when - the session is Kid. Owner with no policy is unrestricted; a Visitor
    /// carries Owner's policy and so inherits it, without the Kid catalogue gate.
    ///
    /// `child` for a Kid under 12, `child-or-teen` for 12 and over (den-spec#46). A Kid with no ceiling is not a
    /// child: it gets the wider band.
    @MainActor
    init(profile: ProfileSession) {
        guard let policy = profile.contentPolicy else {
            self = .unrestricted
            return
        }
        let audience: KidAudience? = profile.mode == .kid
            ? ((policy.maximumAge ?? 18) < 12 ? .child : .childOrTeen)
            : nil
        self.init(maximumAge: policy.maximumAge,
                  unknownRatings: policy.unknownRatings == .block ? .block : .allow,
                  kidAudience: audience)
    }
}

extension AtlasPolicyScope {
    /// Keep this scope on the household's active profile. Registering publishes the current profile at once, and
    /// each later activation publishes in the same turn it takes effect, before the new session's work can run.
    @MainActor
    func follow(_ household: HouseholdModel) {
        household.observeProfileActivation { [self] profile in
            set(AtlasAccessPolicy(profile: profile))
        }
    }
}
