import Foundation

#if DEBUG
/// Deterministic refusal injection without replacing den-core's successful answer. Task-local scope keeps
/// parallel tests and unrelated policy calls isolated from one another.
enum SyncCoreTesting {
    @TaskLocal static var refusal: (@Sendable ([String: JSONValue]) throws -> Void)?
}
#endif
