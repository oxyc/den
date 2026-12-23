import Foundation

/// den-core's one rule for what a profile-aware household may hold (profiles-v1 §2), as Den Web applies it.
extension SyncCore {
    /// What a profile-aware household may take of one row: all of it, none of it, or only `values`.
    enum HouseholdWrite: Equatable {
        case allow
        case refuse
        case restrict([String: JSONValue])
    }

    /// den-core's `profile_household_write`. `values` is a settings row's values; only `set:prefs` and `set:keys` are
    /// judged by them, every other row by its name alone.
    static func profileHouseholdWrite(name: String, values: JSONValue? = nil) throws -> HouseholdWrite {
        struct Answer: Decodable {
            let effect: String
            let values: [String: JSONValue]?
        }
        var row: [String: JSONValue] = ["name": .string(name)]
        if let values { row["values"] = values }
        let answer: Answer = try call(["op": .string("profile_household_write"), "row": .object(row)])
        switch (answer.effect, answer.values) {
        case ("allow", nil): return .allow
        case ("refuse", nil): return .refuse
        case ("restrict", let values?): return .restrict(values)
        default: throw Failure.protocolMismatch
        }
    }

    /// den-core's `profile_household_audit`: of rows a household already holds, the names that belong to no
    /// household at all, and the settings rows that hold only part of theirs.
    struct HouseholdAudit: Decodable, Equatable {
        struct Rewrite: Decodable, Equatable {
            let name: String
            let values: [String: JSONValue]
        }
        let remove: [String]
        let rewrite: [Rewrite]
    }

    static func profileHouseholdAudit(_ rows: [JSONValue]) throws -> HouseholdAudit {
        try call(["op": .string("profile_household_audit"), "rows": .array(rows)])
    }
}
