import Foundation

/// Shared validation and transport errors for persistent profile operations such as compound key reset.
enum ProfilesRuntime {
    static let maximumSafeInteger = 9_007_199_254_740_991

    enum ClientError: Error, Equatable, Sendable {
        case invalidRequest(String)
        case invalidResponse
        case unreachable(String)
        case refused(status: Int, code: String?)
    }

    struct Source: Codable, Equatable, Sendable {
        let generation: Int
        let head: String

        func validate() throws {
            guard (0...ProfilesRuntime.maximumSafeInteger).contains(generation),
                  ProfilesRuntime.validDigest(head) else {
                throw ClientError.invalidResponse
            }
        }
    }

    static func validAttempt(_ value: String) -> Bool {
        value.count == 32 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }

    static func validDigest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }
}
