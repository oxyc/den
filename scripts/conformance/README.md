# Stream-host fault conformance (`make conformance`)

Den plays remote CDN links through AetherEngine, and the ways those links misbehave (429 bursts,
a connection reset mid-range, a long silence while the edge fetches an uncached chunk, a 400 on
a cold link, a 403 once the signed link expires, an origin that ignores `Range`) used to show up
only on the Apple TV. This harness replays each of them on the Mac, against the engine revision the
app pins, and grades what a host can observe: did playback carry on, and if not, what did
`AetherEngine.errorInfo` call it.

It is opt-in and not part of `make verify`. It needs ffmpeg and a macOS build of AetherEngine
(about 5 minutes cold, seconds after that), and one full run takes about 10 minutes.

```bash
make conformance                         # every case
make conformance CASES="ratelimit silence"
scripts/conformance/run.sh list          # case names
scripts/conformance/run.sh mutants       # prove the checks can fail (re-grades the last run's logs)
```

| Exit | Meaning |
|---|---|
| `0` | every case passed, or still matches its recorded known bug (`known-bug`), or its known bug is gone (`fixed`: promote that case's expectation) |
| `1` | a case regressed: the engine matched neither the expectation nor the recorded known bug |
| `3` | infra (no ffmpeg, no engine checkout, build failed), or a case whose fault never fired, so there was nothing to grade. **Never a verdict on the engine.** |

Scratch (fixture, probe build, per-case logs, `last-run.txt`) lives in `$CONFORMANCE_DIR`, default
`$TMPDIR/den-conformance`. Nothing in it is committed; the fixture is generated with ffmpeg.

## How it works

- **`range-server.py`**: stdlib Python. It serves one file with real `206`/`Content-Range`/`416`
  handling over HTTP/1.1 keep-alive, paced at a byte rate, and injects one fault per run. It logs
  one line per request, and that line records the fault decision.
- **`probe/`**: `conformance-probe`, a headless AetherEngine host. It links the checkout Xcode
  resolved for the app (`.build/dd/SourcePackages/checkouts/AetherEngine`, or
  `AETHER_ENGINE_PATH`), and `run.sh` warns if that checkout isn't the revision
  `Package.resolved` pins. The probe calls `load(url:)` the way the app does and prints `PROBE`
  lines: every `state`/`playbackPhase` change, `errorInfo` (kind, underlying code) when the state
  becomes `.error`, a 1 Hz playhead tick, and one `PROBE result` summary line.
- **`run.sh`**: generates the fixture if it's missing (60 s, H.264 720p24 + AAC, Matroska), builds
  the probe, runs each case against its own server, and grades the two logs.

### Why a probe instead of `aetherctl`

AetherEngine ships `aetherctl`, and `aetherctl play` does build and play on macOS. But it prints
only the `.error` state's *message* (`VERDICT: session ended in error: …`) or `LOAD FAILED:
<error>`. It never prints `errorInfo.kind`. The kind is the contract: `sourceRateLimited` means
"wait, the same request will work later", and `sourceRefused` with its HTTP status means "this
link is gone, re-resolve". Grading the message would couple the harness to prose the engine
rewords freely, and which on the native path is AVFoundation's localized text. The probe is small
and reads the typed field directly.

### Why the delivery is paced

From loopback the engine would otherwise have the whole 23 MB file within a second, so no fault
after the first second could ever meet a reader that still needs bytes. The server paces bodies at
`CONFORMANCE_PACE` (default 2) times the fixture's own bitrate, derived from its size and duration.
That keeps the reader fetching for the first ~30 s of a run, like a debrid link does.

### "Unobserved" is checked, not assumed

Every faulted case first checks the server log for the line that proves its fault fired (a `429`,
a `dropped after`, …). If the line is missing, the case is `unobserved` (exit 3), because nothing
was graded. `run.sh mutants` proves each check can fail. It injects each check's forbidden outcome
into that case's recorded result line and expects `regression`. It also strips each fault's marker
from the server log and expects `unobserved`. Every mutant must be caught. A case with a recorded
known bug is graded against that bug too, so its mutant (an outcome that is neither the expectation
nor the recorded bug) must still come out as `regression`.

## The cases

| Case | Server behaviour | Real-world shape it models | Expectation |
|---|---|---|---|
| `ok` | no fault | control | plays to 20 s |
| `ratelimit` | `429` + `Retry-After: 1` for the first 3 GETs | a debrid host metering the burst of parallel range probes an open fires | recovers, or fails as `sourceRateLimited`; never `sourceRefused` (a host would hand off to a second player the same origin also meters) |
| `first-400` | `400` for the first 2 GETs (the tail prefetch is issued first, so one refusal would never reach the data connection) | a cold link: the CDN hasn't warmed the file on first hit | recovers |
| `drop-mid-range` | 3 times, close the socket 4 MiB into a body | the CDN edge resetting a long-lived range connection | recovers, longest playhead freeze ≤ 10 s |
| `silence` | once, stop sending for 45 s 4 MiB into a body; other connections are served normally | the edge going quiet on one socket while it pulls an uncached chunk from the swarm | the reader's own stall reconnect brings it back: longest freeze ≤ 25 s. 45 s outlasts the reader's 20 s stall threshold, so the silent socket resuming can't be what passes the case |
| `ignore-range` | always `200` + the whole body, no `Accept-Ranges` | an origin that doesn't honour `Range` | plays. **Known bug today**: `load()` never returns (see below) |
| `expire-403` | from 10 s after the first request, cut any body in flight and `403` every request | a signed direct link reaching its expiry (the session is revoked, so the transfer dies and the reconnect meets the refusal), with nothing to re-resolve | fails typed as `sourceRefused` with `underlyingCode` 403, not rate-limited, not a hang. **Known bug today**: `vodSourceFailed` / `-1` after ~85 s (see below) |
| `expire-403-redirect` | `/fixture.mkv` 302s to a freshly minted `/edge/<n>/fixture.mkv`; each edge link `403`s 10 s after it was minted | a debrid resolve URL handing out signed CDN links that expire mid-play | re-resolves through the source URL and keeps playing |

## Observed baseline

AetherEngine 6.57.1 (`dd99bf4`, the app's pin), macOS, fixture at 2x its bitrate, 2026-09-10.
Times are seconds from `load()`. "Rolling" is `playbackPhase` reaching `.playing` (the transport
moved), not the `state` flag. On another Mac expect timings to move by a second or so; the
verdicts shouldn't change. Each run writes its own table to `$CONFORMANCE_DIR/last-run.txt`.

| Case | Verdict | What the engine did |
|---|---|---|
| `ok` | pass | rolling at 2.5 s, reached 20.8 s, no freeze |
| `ratelimit` | pass | 429 on the tail prefetch, the data connection and the next `bytes=0-`; the reader fell back to its bounded-range and HEAD size probes and reopened. `state` `.playing` at 1.2 s, rolling at 3.5 s, no error, no freeze |
| `first-400` | pass | 400 on the tail prefetch and the data connection. 400 is not an expiry status, so the reader re-probed the size (`File size … (Range probe)`) and reopened; rolling at 2.7 s, no freeze |
| `drop-mid-range` | pass | three drops, 4 MiB into each body; every one reconnected at the exact byte frontier (4194304, 8388608, 12582912) with first data in 1–7 ms. No freeze |
| `silence` | pass | the socket went quiet at 5.4 s and the player was rebuffering from 10.5 s. The reader's stall reconnect fired at 25.3 s (its 20 s threshold) and was served at once, well before the silent socket would have resumed at 50 s. Longest freeze 14 s |
| `ignore-range` | known-bug | hung: `load()` never returned (probe watchdog at 61.5 s). The reader retried `bytes=23551001-` and then `bytes=756-` on a paced ladder (~8.5 s apart), rejecting every `200` body. No `.error`, no `errorInfo` |
| `expire-403` | known-bug | the body was cut at 10 s and every reconnect met 403. The reader walked 13 reconnects on its backoff ladder, then the pump died with a bare `-1`, the 2-attempt revive gate spent itself in under a second, and the session ended at 94 s as `vodSourceFailed`, `underlyingCode -1`. The playhead was frozen for the last 73 s. Expected `sourceRefused` / 403 |
| `expire-403-redirect` | pass | on each edge link's first 403 the reader dropped the pinned redirect target (`expiry status`), re-resolved through `/fixture.mkv` to a fresh link, and was rolling again about 1.1 s later. Twice, no freeze |

## Engine behaviour worth an upstream issue

**A `200` to `Range: bytes=0-` hangs `load()` (`ignore-range`).** `AVIOReader.sizeFromResponse`
takes the Content-Length of a from-0 2xx as the file size. Its own doc comment names the case as
"origins that answer 200 ignoring Range", and the tail prefetch has already been told `200` to a
suffix range as well. Even so, the source is treated as seekable. When Matroska then seeks to its
cues, every nonzero-offset request is rejected (`server ignored Range … rejecting body`) and
retried on a paced ladder, roughly every 8 s. `load()` never returns and the session sits in
`.loading`, with no `.error` and no `errorInfo`. The forward-only streaming path (#126) exists for
this origin; nothing routes it there once the size has come from a 200.

**A mid-session 403 loses its status (`expire-403`).** At open, a refusal is typed
(`AVIOReaderError.httpStatus` → `sourceRefused` + status). Mid-session the reader retries the 403
through its full reconnect ladder, because the source has delivered bytes: 13 attempts, about
85 s of frozen picture. It then returns a bare `-1`. `HLSVideoEngine.handleVODReadErrorExit` only
recovers the classification for *rate-limit* refusals (`OriginRequestBudget.refusedRecently`),
so the session ends as `vodSourceFailed` / `underlyingCode -1` with the 403 gone. A host can't
tell "this signed link expired, re-resolve it" from "this source is gone". When a redirect *is* in
play (`expire-403-redirect`), the pin is dropped on the first 403 and playback recovers in about
1 s, so the gap is the direct-link case and the classification.

**A silent socket freezes playback for the whole stall threshold (`silence`).** The reader
reconnects only after `connStallTimeoutDefault` = 20 s with no bytes, whatever the consumer's
state. At a debrid-like 2x delivery rate the player has run dry well before that, so the viewer sees
roughly 20 s minus the buffered media as a frozen picture. AVPlayer's #65 nudge at +6 s can't help,
because the source is what's silent. A threshold that shortens while the consumer is starved would
turn that into a few seconds.

## Den-side note

`App/Den/Player/AetherBackend.swift` maps `.error(let message)` to `.failed(message)` and never
reads `errorInfo`. Even where the engine classifies correctly (a metered origin surfacing as
`sourceRateLimited`), Den can't act on the kind: it can't wait-then-retry a rate limit, or
re-resolve a refused link through den-scout.
