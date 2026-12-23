import DenKit
import Foundation

/// The local values needed to reopen exactly the same persistent profile or Visitor visit after process death.
/// They are separate from every legacy Owner key and are never read or written while the profiles gate is off.
struct ProfileSelectionStore {
    struct Selection: Equatable {
        let mode: ProfileMode
        /// Stable directory identity for Owner/Kid after the household split. nil is retained only for the
        /// pre-migration Owner and the DEBUG Kid preview; a directory-backed resolver never guesses one from role.
        let profileID: ProfileDirectory.ProfileID?
        let visitorID: UUID?

        init(mode: ProfileMode, profileID: ProfileDirectory.ProfileID? = nil, visitorID: UUID? = nil) {
            self.mode = mode
            self.profileID = profileID
            self.visitorID = visitorID
        }
    }

    enum LoadResult: Equatable {
        case missing
        case valid(Selection)
        case invalid
    }

    private let defaults: UserDefaults
    private let onSave: ((Selection) -> Void)?
    private let modeKey = "den.profiles.activeMode.v1"
    private let visitorKey = "den.profiles.visitorVisit.v1"
    private let profileKey = "den.profiles.activeProfileID.v1"
    private let retiredVisitorKey = "den.profiles.retiredVisitor.v1"
    private let awareKey = "den.profiles.everAware.v1"

    init(defaults: UserDefaults = .standard, onSave: ((Selection) -> Void)? = nil) {
        self.defaults = defaults
        self.onSave = onSave
    }

    func loadResult() -> LoadResult {
        guard defaults.object(forKey: modeKey) != nil else {
            return defaults.object(forKey: visitorKey) == nil && defaults.object(forKey: profileKey) == nil
                ? .missing : .invalid
        }
        guard let raw = defaults.string(forKey: modeKey), let mode = ProfileMode(rawValue: raw) else {
            return .invalid
        }
        switch mode {
        case .owner, .kid:
            if let visitor = defaults.string(forKey: visitorKey) {
                // Compatibility with builds that committed Kid before Visitor cleanup. New transitions delete the
                // Visitor namespace first and never create this state, but an upgraded device must still quarantine
                // its old receipt rather than reopen the retired visit or infer Owner.
                guard mode == .kid, visitor == defaults.string(forKey: retiredVisitorKey) else { return .invalid }
            }
            let profileID = defaults.string(forKey: profileKey)
                .flatMap { $0.isEmpty ? nil : ProfileDirectory.ProfileID(rawValue: $0) }
            if defaults.object(forKey: profileKey) != nil, profileID == nil { return .invalid }
            return .valid(Selection(mode: mode, profileID: profileID))
        case .visitor:
            guard defaults.object(forKey: profileKey) == nil else { return .invalid }
            guard let rawID = defaults.string(forKey: visitorKey), let id = UUID(uuidString: rawID) else {
                return .invalid
            }
            return .valid(Selection(mode: .visitor, visitorID: id))
        }
    }

    func load() -> Selection? {
        guard case let .valid(selection) = loadResult() else { return nil }
        return selection
    }

    /// A device that has ever run the profile-aware shell must not infer "fresh Owner" from a lost/corrupt key or
    /// an unavailable config response. This sentinel is never cleared by an ordinary feature rollback.
    var wasProfileAware: Bool { defaults.bool(forKey: awareKey) }

    var hasRestrictedMarker: Bool {
        if defaults.object(forKey: visitorKey) != nil || defaults.object(forKey: profileKey) != nil { return true }
        switch loadResult() {
        case .valid(let saved): return saved.mode != .owner
        case .invalid: return true
        case .missing: return false
        }
    }

    var requiresConfigResolution: Bool { wasProfileAware || hasRestrictedMarker }

    func markProfileAware() {
        defaults.set(true, forKey: awareKey)
        defaults.synchronize()
    }

    func saveVisitor(_ id: UUID) {
        markProfileAware()
        defaults.set(ProfileMode.visitor.rawValue, forKey: modeKey)
        defaults.set(id.uuidString.lowercased(), forKey: visitorKey)
        defaults.removeObject(forKey: profileKey)
        defaults.synchronize()
        onSave?(Selection(mode: .visitor, visitorID: id))
    }

    func saveKid(retiring visitorID: UUID? = nil) {
        markProfileAware()
        if let visitorID {
            defaults.set(visitorID.uuidString.lowercased(), forKey: retiredVisitorKey)
            defaults.synchronize()
        }
        defaults.set(ProfileMode.kid.rawValue, forKey: modeKey)
        defaults.synchronize()
        defaults.removeObject(forKey: visitorKey)
        defaults.removeObject(forKey: profileKey)
        defaults.synchronize()
        onSave?(Selection(mode: .kid))
    }

    func saveOwner(retiring visitorID: UUID?) {
        defaults.set(ProfileMode.owner.rawValue, forKey: modeKey)
        defaults.removeObject(forKey: visitorKey)
        defaults.removeObject(forKey: profileKey)
        if let visitorID { defaults.set(visitorID.uuidString.lowercased(), forKey: retiredVisitorKey) }
        defaults.synchronize()
        onSave?(Selection(mode: .owner))
    }

    func savePersistent(_ id: ProfileDirectory.ProfileID, mode: ProfileMode, retiring visitorID: UUID? = nil) {
        precondition(mode != .visitor)
        markProfileAware()
        if let visitorID {
            defaults.set(visitorID.uuidString.lowercased(), forKey: retiredVisitorKey)
            defaults.synchronize()
        }
        defaults.set(id.rawValue, forKey: profileKey)
        defaults.set(mode.rawValue, forKey: modeKey)
        defaults.removeObject(forKey: visitorKey)
        defaults.synchronize()
        onSave?(Selection(mode: mode, profileID: id))
    }

    var retiredVisitorID: UUID? {
        defaults.string(forKey: retiredVisitorKey).flatMap(UUID.init(uuidString:))
    }
    var storedVisitorID: UUID? { defaults.string(forKey: visitorKey).flatMap(UUID.init(uuidString:)) }

    func clearedRetiredVisitor() {
        defaults.removeObject(forKey: retiredVisitorKey)
        defaults.synchronize()
    }

    func resetForUITesting() {
        for key in [modeKey, profileKey, visitorKey, retiredVisitorKey, awareKey] {
            defaults.removeObject(forKey: key)
        }
    }
}
