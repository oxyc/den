import Foundation

/// A billed cast member (actor → role). Drives the detail page cast row and the
/// person → filmography navigation.
public struct CastMember: Identifiable, Hashable, Sendable {
    public let id: TMDBID
    public let name: String
    public let character: String
    public let profilePath: String?
    public let order: Int

    public init(id: TMDBID, name: String, character: String, profilePath: String?, order: Int) {
        self.id = id
        self.name = name
        self.character = character
        self.profilePath = profilePath
        self.order = order
    }
}

/// A crew member (director, writer, creator …).
public struct CrewMember: Identifiable, Hashable, Sendable {
    public let id: TMDBID
    public let name: String
    public let job: String
    public let department: String
    public let profilePath: String?

    public init(id: TMDBID, name: String, job: String, department: String, profilePath: String?) {
        self.id = id
        self.name = name
        self.job = job
        self.department = department
        self.profilePath = profilePath
    }
}

/// Cast + crew for a title, plus the convenience lookups the detail page needs.
public struct Credits: Hashable, Sendable {
    public let cast: [CastMember]
    public let crew: [CrewMember]

    public init(cast: [CastMember], crew: [CrewMember]) {
        self.cast = cast
        self.crew = crew
    }

    /// The director (movies) — first crew member with job "Director".
    public var director: CrewMember? {
        crew.first { $0.job == "Director" }
    }

    /// Crew jobs that credit a person with writing the title.
    static let writingJobs: Set<String> = ["Screenplay", "Writer", "Story"]

    /// The writers, in TMDB's crew order: one entry per person, however many writing jobs they hold, and
    /// none without a name.
    public var writers: [CrewMember] {
        crew.filter { Self.writingJobs.contains($0.job) && !$0.name.isEmpty }.uniqued(by: \.id)
    }

    /// Top-billed cast, capped, in billing order.
    public func topCast(_ limit: Int = 12) -> [CastMember] {
        cast.sorted { $0.order < $1.order }.prefix(limit).map { $0 }
    }
}
