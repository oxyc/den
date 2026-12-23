import Darwin
import Foundation

/// The crash-time primitive shared by iOS, iPadOS and tvOS. Its marker is deliberately classification-only:
/// symbolicated stacks remain in Apple's device-local crash report and cannot leak paths, filenames or user text
/// through Den's structured diagnostics on the next launch.
public final class StructuredCrashMarker: @unchecked Sendable {
    public enum Previous: Equatable, Sendable { case signal, exception }
    public let previous: Previous?

    public init(markerURL: URL) {
        if let marker = try? String(contentsOf: markerURL, encoding: .utf8), !marker.isEmpty {
            previous = Self.classify(marker)
        } else {
            previous = nil
        }
        Marker.install(path: markerURL.path)
    }

    /// Old builds wrote a full signal/backtrace marker. Treat it as a signal without parsing, retaining or
    /// forwarding any of that legacy free text; only the new `uncaught:` prefix distinguishes exceptions.
    static func classify(_ marker: String) -> Previous {
        marker.hasPrefix("uncaught:") ? .exception : .signal
    }
}

private enum Marker {
    static let signals: [Int32] = [SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP]
    nonisolated(unsafe) static var fd: Int32 = -1
    nonisolated(unsafe) static let lines = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: 32)
    nonisolated(unsafe) static let previous = UnsafeMutablePointer<sigaction>.allocate(capacity: 32)

    static func install(path: String) {
        fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { return }
        lines.initialize(repeating: nil, count: 32)
        for signal in signals {
            lines[Int(signal)] = strdup("signal:\(signal)\n")
            var action = sigaction()
            action.__sigaction_u.__sa_handler = handleStructuredFatalSignal
            sigemptyset(&action.sa_mask)
            action.sa_flags = 0
            sigaction(signal, &action, previous + Int(signal))
        }
        NSSetUncaughtExceptionHandler { exception in
            // Exception names are framework-extensible; reasons/stacks can contain arbitrary text and paths.
            let known: Set<NSExceptionName> = [.rangeException, .invalidArgumentException,
                                               .internalInconsistencyException, .genericException]
            let text = known.contains(exception.name) ? "uncaught:known\n" : "uncaught:other\n"
            if Marker.fd >= 0 {
                text.withCString { _ = write(Marker.fd, $0, strlen($0)) }
                fsync(Marker.fd)
            }
        }
    }
}

private func handleStructuredFatalSignal(_ signal: Int32) {
    let fd = Marker.fd
    if fd >= 0, signal >= 0, signal < 32, let line = Marker.lines[Int(signal)] {
        _ = write(fd, line, strlen(line))
        fsync(fd)
    }
    sigaction(signal, Marker.previous + Int(signal), nil)
    raise(signal)
}
