import Foundation
@testable import DenKit

struct ReadFailingSecureStore: SecureStore {
    func string(for key: SecretKey) -> String? { nil }
    func read(_ key: SecretKey) -> SecureRead { .failed }
    func set(_ value: String?, for key: SecretKey) -> Bool { false }
    func insertIfMissing(_ value: String, for key: SecretKey) -> SecureInsert { .failed }
    func replace(_ value: String, replacing expected: String, for key: SecretKey) -> SecureReplace { .failed }
    func remove(replacing expected: String, for key: SecretKey) -> SecureRemove { .failed }
    func removeAll() {}
}
