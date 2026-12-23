import Foundation

/// The doesthedogdie.com content-warning category taxonomy (CW-01), grouped by super-category for the
/// sensitivity-profile settings screen. Names match DTDD's `TopicCategory.name` exactly (as of 2026-07,
/// verified via the API) — a warning's `category` is matched against these by name.
public enum ContentWarningCatalog {
    public struct Group: Sendable, Identifiable, Hashable {
        public let id: String
        public let name: String
        public let categories: [String]
    }

    public static let groups: [Group] = [
        Group(id: "violence", name: "Violence", categories:
            ["Violence", "Large-scale Violence", "Assault", "Abuse", "Natural Disasters", "Vehicular"]),
        Group(id: "sex", name: "Sex", categories: ["Sex", "Sexual Assault"]),
        Group(id: "death", name: "Death & Loss", categories: ["Death", "Loss", "Family", "Abandonment"]),
        Group(id: "children", name: "Children", categories: ["Children", "Pregnancy"]),
        Group(id: "animals", name: "Animals", categories: ["Animal Death", "Animal Distress", "Animal Phobia"]),
        Group(id: "mind", name: "Mental Health & Addiction", categories:
            ["Mental Health", "Self Harm", "Addiction", "Drugs/Alcohol", "Paranoia", "Relationships"]),
        Group(id: "identity", name: "Identity & Society", categories:
            ["LGBTQ+", "Race", "Religious", "Sexism", "Prejudice", "Disability", "Law Enforcement", "Social"]),
        Group(id: "medical", name: "Medical", categories: ["Medical", "Sickness"]),
        Group(id: "fear", name: "Fear & Disgust", categories: ["Fear", "Gross", "Noxious", "Creepy Crawly", "Spoiler"]),
        Group(id: "body", name: "Body", categories: ["Whole Body", "Head", "Neck", "Appendages"]),
    ]

    /// Every category name, in group order.
    public static let allCategories: [String] = groups.flatMap(\.categories)
}
