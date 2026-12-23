/// The last value worked out from an input, worked out again only when the input changes. Held in `@State` by a
/// view whose `body` derives a list from one that is usually the same: an unchanged input returns the very same
/// output array, which `FocusMemoryRow` then recognises by identity and skips, and which a SwiftUI child holding it
/// compares equal, so its `body` is skipped. An array input handed back with its storage unchanged compares in O(1).
@MainActor
final class Derived<Input: Equatable, Output> {
    private var last: (input: Input, output: Output)?

    func callAsFunction(_ input: Input, _ derive: (Input) -> Output) -> Output {
        if let last, last.input == input { return last.output }
        let output = derive(input)
        last = (input, output)
        return output
    }
}
