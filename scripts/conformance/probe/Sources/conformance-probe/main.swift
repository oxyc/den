// conformance-probe: load one URL through AetherEngine the way Den does, let it play, and print
// what a host can observe, as grep-able `PROBE` lines:
//
//   PROBE t=<s> state=<PlaybackState>             every state change
//   PROBE t=<s> phase=<PlaybackPhase>             every playbackPhase change
//   PROBE t=<s> errorInfo kind=<k> code=<c> ...   when state becomes .error (errorInfo is set first)
//   PROBE t=<s> tick state=.. cur=<s>             once a second
//   PROBE result key=value ...                    one summary line, always last
//
// aetherctl's `play` prints the state's message but never `errorInfo`, and the typed kind is the
// thing a host branches on (retry later vs re-resolve vs give up), so this probe exists to read it.
// Engine log lines are passed through unprefixed.
//
//   usage: conformance-probe [--seconds N] [--until S] <url>
//     --seconds N  wall-clock budget (default 40)
//     --until S    stop early once the playhead reaches S seconds

import AetherEngine
import Combine
import Foundation

setbuf(stdout, nil)

func takeValue(_ flag: String, from arguments: inout [String]) -> String? {
    guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...(index + 1))
    return value
}

var arguments = Array(CommandLine.arguments.dropFirst())
let budget = takeValue("--seconds", from: &arguments).flatMap(Double.init) ?? 40
let until = takeValue("--until", from: &arguments).flatMap(Double.init)
guard let raw = arguments.first, let url = URL(string: raw) else {
    print("usage: conformance-probe [--seconds N] [--until S] <url>")
    exit(64)
}

let started = Date()
@Sendable func elapsed() -> String { String(format: "%.2f", Date().timeIntervalSince(started)) }

// The budget loop only starts once load() returns, so a load that never returns would hang the
// harness. That is a finding in its own right: report it and leave.
DispatchQueue.global().asyncAfter(deadline: .now() + budget + 20) {
    print("PROBE result outcome=hung kind=none code=none errorAt=none loadThrew=unknown maxCur=-1 "
          + "firstPlayingAt=unknown maxFreeze=-1 wall=\(elapsed()) endState=unknown")
    exit(0)
}

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

@MainActor
func run() async -> Int32 {
    EngineLog.handler = { print($0) }
    let engine: AetherEngine
    do {
        engine = try AetherEngine()
    } catch {
        print("PROBE result outcome=engineInitFailed error=\(error)")
        return 3
    }

    var cancellables = Set<AnyCancellable>()
    var firstRolledAt: String?
    var kind = "none"
    var code = "none"
    var errorAt = "none"

    engine.$state.removeDuplicates().sink { state in
        print("PROBE t=\(elapsed()) state=\(state)")
        // errorInfo is assigned before state, so it is already the one this .error belongs to.
        if case .error = state, let info = engine.errorInfo {
            kind = info.kind.rawValue
            code = info.underlyingCode.map(String.init) ?? "none"
            errorAt = elapsed()
            print("PROBE t=\(errorAt) errorInfo kind=\(kind) code=\(code) "
                  + "domain=\(info.underlyingDomain ?? "none") message=\(info.message)")
        }
    }.store(in: &cancellables)

    engine.$playbackPhase.removeDuplicates().sink { phase in
        print("PROBE t=\(elapsed()) phase=\(phase)")
        if firstRolledAt == nil, "\(phase)" == "playing" { firstRolledAt = elapsed() }
    }.store(in: &cancellables)

    var loadThrew = "no"
    do {
        _ = try await engine.load(url: url, options: LoadOptions(suppressDisplayCriteria: true))
    } catch {
        loadThrew = "yes"
        print("PROBE t=\(elapsed()) load threw: \(error)")
    }

    // Longest wall-clock run of ticks in which the playhead did not move while the session was still
    // meant to be playing: the rebuffer a viewer would have sat through.
    var maxCur = engine.currentTime
    var lastCur = engine.currentTime
    var frozenFor = 0
    var maxFrozen = 0
    var everMoved = false
    while loadThrew == "no", Date().timeIntervalSince(started) < budget {
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let cur = engine.currentTime
        print(String(format: "PROBE t=%@ tick state=%@ phase=%@ cur=%.2f", elapsed(),
                     "\(engine.state)", "\(engine.playbackPhase)", cur))
        if cur > lastCur + 0.05 {
            everMoved = true
            frozenFor = 0
        } else if everMoved {
            frozenFor += 1
            maxFrozen = max(maxFrozen, frozenFor)
        }
        lastCur = cur
        maxCur = max(maxCur, cur)
        if case .error = engine.state { break }
        if let until, cur >= until { break }
    }

    let endState = "\(engine.state)".replacingOccurrences(of: " ", with: "_")
    let outcome: String
    if case .error = engine.state {
        outcome = "error"
    } else if loadThrew == "yes" {
        outcome = "loadThrewWithoutError"
    } else if maxCur >= (until ?? 1) {
        outcome = "played"
    } else {
        outcome = "stalled"
    }
    print(String(format: "PROBE result outcome=%@ kind=%@ code=%@ errorAt=%@ loadThrew=%@ maxCur=%.2f "
                 + "firstPlayingAt=%@ maxFreeze=%d wall=%@ endState=%@",
                 outcome, kind, code, errorAt, loadThrew, maxCur, firstRolledAt ?? "never",
                 maxFrozen, elapsed(), String(endState.prefix(80))))
    engine.stop()
    return 0
}

let exitCode = Box<Int32>(0)
Task { @MainActor in
    exitCode.value = await run()
    CFRunLoopStop(CFRunLoopGetMain())
}
CFRunLoopRun()
exit(exitCode.value)
