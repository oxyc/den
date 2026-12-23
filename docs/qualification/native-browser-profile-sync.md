# Native ↔ browser profile-sync qualification

This is the opt-in real-host gate for #550. It runs the built browser app (Wasm Worker, IndexedDB and den-core
crypto), a Debug DenMobile process (UniFFI, Keychain and SQLite), and one isolated persistent loopback den-edge
store. Only external TMDB/Atlas/artwork responses are fixtures. The coordinator supplies the real browser-created
household key to the native process as recovered access; it does not invent a TV pairing, write
library/profile/activity rows or bypass either host's readers. Configuration and commands are reachable only at an
unguessable per-run path on the loopback listener; the household key never enters a command line, environment value,
log, assertion or test result.

## Prerequisites

- Matching `den` and `den-edge` worktrees containing this gate; set `DEN_NATIVE_ROOT` when they are not siblings.
- Xcode with an installed iOS Simulator runtime and one bootable destination. Set `DEN_IOS_DESTINATION` to an exact
  destination containing `id=<UDID>` and accepted by `xcodebuild` (for example
  `platform=iOS Simulator,id=<UDID>`). If a personal xcconfig changes the app identifier from `fi.oxy.den`, set
  `DEN_MOBILE_BUNDLE_IDENTIFIER` to that exact identifier so the rehearsal can isolate the app's store container.
- Node 24, the repository's locked web dependencies and Playwright Chromium (or
  `PLAYWRIGHT_CHROMIUM_EXECUTABLE_PATH`), plus a built `web/dist`.
- A locally built Debug den-edge binary (`cargo build --locked`) or `DEN_EDGE_BIN` pointing at one.
- Den's resolved Swift package cache at `~/.cache/den/SourcePackages/c3401eef9198`, or
  `DEN_SOURCE_PACKAGES` pointing at the matching cache. The rehearsal disables package resolution and updates.
- Exclusive ownership of the repository's heavyweight validation lane. The command builds and launches a Simulator;
  it must not overlap another Swift test, app build, package/build measurement, simulator or device run.

From `den-edge/web`, run:

```sh
DEN_CROSS_HOST=1 \
DEN_NATIVE_ROOT=/absolute/path/to/den \
DEN_IOS_DESTINATION='platform=iOS Simulator,id=<UDID>' \
npm run rehearse:cross-host
```

Run the command twice, as two fresh serial invocations under the same exclusive lane:

1. Set `REHEARSE_KEEP=1` for the retained-evidence pass. Preserve the exact evidence directory printed by the
   rehearsal, then run
   `xcrun xcresulttool get test-results tests --path <evidence>/NativeCrossHost.xcresult` independently and require
   both a successful export and the focused XCUITest to be recorded as passed. Keep that directory intact until all
   evidence and bundle work that depends on it is finished. KEEP retains only that host evidence: the mounted native
   cleanup gate still verifies removal of this run's exact Keychain, Application Support and defaults state.
2. Run again without `REHEARSE_KEEP`. This fresh run repeats the semantic journey and mounted native cleanup proof,
   then also proves the ordinary non-KEEP path removes its own host temporary roots, including the shared native
   qualification container once no retained or failed run remains inside it.

The retained pass proves native cleanup while deliberately preserving its result bundle; the non-KEEP pass separately
proves ordinary host self-removal, so neither substitutes for the other. Manually remove only the first pass's exact
printed evidence directory after its review is complete. A failed run retains its evidence and prints the exact path.
Neither pass contacts production or deploys.

## Required proof

Both successful runs must show browser→native and native→browser Watchlist mutations through persisted readback and
rendered host state; Owner/Kid isolation; a held Owner write remains scoped to its exact Owner across profile
replacement and its durable outcome renders identically after returning to Owner; a committed write
whose response is lost and recovered by readback; an Edge outage during which the offline-first native write remains
locally durable and then synchronizes after service restart without inventing a failure; a real native SQLite commit
refusal that retains the safe rendered state and recovers in-process through the title action's mounted Retry; an
actual protected native SQLite directory made unavailable at open and recovered through the mounted session Retry;
native, browser and Edge process restarts using the same Keychain/SQLite/IndexedDB/service stores; and
wire-generation 5 enforcement. The native app uses a unique Keychain service and Application Support namespace per
run. Relaunches must load that exact secure session rather than reseeding it.

This gate does not qualify production deployment, physical-device performance, VoiceOver, Apple TV, paid signing,
or external metadata/media services. Those remain separate gates.
