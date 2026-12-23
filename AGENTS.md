# Den — conventions for contributors and coding agents

Setup, the `make` targets and the pull-request checklist are in [CONTRIBUTING.md](CONTRIBUTING.md); the
architecture is in [docs/architecture.md](docs/architecture.md). This file holds the conventions.

- Never open a pull request to someone else's repository unless the user explicitly asks.
- Builds, full test suites, simulators and performance recordings are heavy on RAM and disk. Do not run them
  concurrently across worktrees; run them one after another. Source work, review and light focused checks may
  run in parallel.

## Results should feel endless — paginate, don't cap

Any list of titles (search, facet/attribute search, browse, category rows, "more like this")
should return **plenty** and **keep loading on scroll** — never a small fixed slice. A hard cap
that leaves 20 results where hundreds exist reads as "broken/empty." Prefer the paginated source
(TMDB `discover`/list endpoints, addon catalogs) with load-more on scroll; use the on-device
index for *ranking/filtering*, not as the only source (it's a ~37 k subset). When you must bound
something, bound it high and wire infinite scroll, don't stop at a page.

## Reuse UI components — do NOT make new variations

**Before building any card, row, badge, or settings control, check `App/Den/Components/`
(and `App/Den/Library/`) for one that already exists, and use it.** Divergence (10 slightly
different poster cards / setting rows) is a recurring source of UI bugs (inconsistent focus
colours, sizes, fades). If an existing component is *almost* right, **extend it with an
optional parameter** rather than cloning it.

### The reusable views (use these — don't reinvent)

| Need | Use | Notes |
|---|---|---|
| A poster (grid/row/watchlist/related) | `PosterCard` | Rating badge, availability fade, focus, NavigationLink. `width:` + optional `progress:` (continue-watching bar). |
| A horizontal carousel of posters | `PosterRow` | Wraps `PosterCard`. |
| A person / cast member | `PersonCard` | Circular, bare focus (scale + ring). |
| **The focus cue on ANY artwork** | `.artworkFocus(focused, shape:)` | Ring + lift + shadow, one timing. **Every** focusable poster/still/tile/portrait uses it — never hand-roll a `scaleEffect`+`shadow` focus cue. Tokens (ring width/colour, `contentInset` for badges drawn on the artwork edge) live in `ArtworkFocus`. |
| A rating pill | `RatingBadge` | Solid dark capsule. |
| A poster image (placeholder) | `PosterImage` | |
| Loading / empty / failed states | `Loadable` / `LoadableView` | |
| Settings: screen scaffold + intro text | `SettingsScreen(title, description:)` | Pinned header; use `scrollsHeader: true` + `SettingsScrollingHeader` for long lists. |
| Settings: per-section note | Form `footer:` | Never a `Text` row in a `Section {}` body (reads as a tappable pill). |
| Settings: a scrolling title for long lists | `SettingsScrollingHeader(title, description:)` | Put in the first Section's `header:`. |
| Settings: "what's selected" summary | `SelectionSummaryHeader(names:)` | Top of hide/select lists. |
| Settings: text / secret input | `TextInputRow` / `SecureInputRow` | Never a bare `TextField`/`SecureField`. |
| Settings: primary action | `PrimaryActionButton` | Save/Connect/Back up — a standard `.borderedProminent` capsule (NOT glass; glass is for controls over media, not flat form CTAs). |
| Settings: destructive action | `DestructiveActionButton` | Disconnect/Restore — neutral `.bordered` capsule with red *text* (a solid red fill over-shouts); always paired with a confirm. |
| Settings: a connection's status | `ConnectionStatusRow` | SIMKL/TMDB — status is a quiet `.secondary` value ("Connected"/"Not connected") like every other row value, never a coloured chip (washes out / shouts). |
| Settings: confirm a delete | `.confirmDelete($pending, …)` | Every delete/remove/unlink; bind a `@State var pending: T?`. |
| Settings: hold focus (mostly-inert screen) | `.retainsFocus()` | So Menu pops to the parent instead of exiting the app. |
| Settings: hide/show toggle row | `HideRow` | Hide-lists (eye-slash "Hidden"). |
| Settings: single- or multi-select row | `SelectRow` | Checkmark (inverts on focus); pick/show-lists. |
| A count pill | `CountBadge(n)` | `.badge` is unavailable on tvOS. |
| A streaming-service tile | `ServiceCard` | Wide brand tile (not a 2:3 poster); focus comes from the hosting `FocusMemoryRow` cell. |
| A shelf of service tiles | `ServiceRow` | Wraps `ServiceCard`; pushes `ServiceRoute`. |
| A service's logo mark | `ServiceLogo` | Shared by `ServiceCard` + the channel header. |
| The JustWatch source credit | `JustWatchCredit` | **Required** on any surface showing availability (TMDB terms); `JustWatchCredit.text` to compose it into a paragraph. |

### Settings-screen conventions
- Prefer a **`Form`** for settings — its system row-focus is smoother than custom
  `.bordered` buttons (which scale-lift and read "jaggedy" on tvOS).
- **Never a raw `Picker`** for single-choice — it pushes a headless full-screen page, flashes
  black labels on focus, and its Menu escapes Settings/exits the app. Use inline/pushed `SelectRow`s.
- Descriptions go in the scaffold `description:` param or a Form `footer:` — **never** a boxed
  `Section { Text }` (looks like a tappable "pill"). Same for status rows and codes: render them
  **outside** the plated Section (a header/footer band), since a plain row masquerades as a button.
- Every screen — including transient states (e.g. an "enter this code" phase) — must keep **≥1
  focusable element** so Menu pops to the parent, never the tab bar (which exits the app).
- Whole-row `Button`s invert their label colour on focus; a `Text` + a separate `Button` in
  one row does **not** (the label goes invisible on the light focus highlight).

## Comments
Comments document the code for a future reader — never reply to the person reviewing. Don't
write "as you wanted", "per feedback", "the X ask", etc.; state what the code does and why. State the
reason inline rather than pointing at an issue number.

## Build / test
- **Xcode 27.0** (tvOS 27.0 SDK) is the toolchain. The app target's deployment target is **tvOS 27.0**, so
  tvOS 27 API needs no `#available` fork (DenKit's package floor is tvOS 18, but it is headless). The
  simulator runtime is **tvOS 27.0**: `DenTV` and every gate run on it — everything except the playback path,
  which stays device-only.
- `make verify-fast` (dev, DenKit only) · `make check-app` (compile the app while working) · `make verify`
  (the gate: DenKit with coverage, lint, the app compiled, DenLogicTests + a ~10-test UI smoke set, the iOS
  shell, the DenKit coverage gate) · `make verify-full` (the same with all ~100 UI tests and the app/view
  coverage gate — before a release, or after a change to navigation/focus) · `make test-ui-smoke` /
  `make test-ui` alone · `make test-ios` (opt-in iOS package gate) · `make logs` (stream sim OSLog).
- Every xcodebuild target shares one SwiftPM checkout per pin set, `~/.cache/den/SourcePackages/<hash of
  Package.resolved>`, and one derived-data tree per pin set and build kind, `~/.cache/den/DerivedData/<same
  hash>/<dd, dd-tv, dd-release-tv-device, …>`, with Xcode's compilation cache on and this worktree's path
  prefix-mapped out of the cache keys (`COMPILE_CACHE` in the Makefile). A compile whose inputs are byte-identical
  (AetherEngine, Nuke, Sodium, the module PCMs) is replayed from the tree's cache in any worktree; the app's changed
  sources get keys of their own, so one worktree's code never ends up in another's build. The mapping also rewrites
  `#filePath`: an app test target that finds fixtures through it sets `DEN_PREFIX_MAPPING = NO` (DenLogicTests and
  DenMobileTests do). Builds on one tree take turns (`scripts/xcodebuild-shared.sh` holds its lock and says when it is
  waiting); test result bundles stay in the worktree's `.build/results`. One tree holds the products of whichever
  worktree built it last: for a base/head comparison, copy the `.app` out after each build, or give each worktree
  private trees with `DERIVED_DATA=.build`. `make clean-build` deletes this worktree's `.build`, `make
  clean-build-cache` this pin set's shared trees, `make prune-build-cache` the trees and package checkouts of pin
  sets no worktree is on (`DRY_RUN=1` previews), `make clean-worktrees` removes clean worktrees whose branch is merged (`DRY_RUN=1`
  previews), `make sims-prune` deletes every simulator but `DenTV` and `KEEP_SIMS` (dry run unless `CONFIRM=1`).
- **The simulator can't test the native playback path.** AetherEngine probes VideoToolbox and routes anything
  without a hardware decoder to the software path; the sim has no hardware decoder for any codec, so everything
  there is `.software` and `currentAVPlayer` is nil. Seek previews and AVPlayerViewController transport
  behaviour are **device-only** — use `make tv`.
- `make icon` redraws the app icon + top-shelf art from `scripts/gen-icon.swift`. The mark is drawn
  from a fractional geometry spec — **edit the script, never the PNGs**.
- DenKit is headless `swift test`; the app has a `DenLogicTests` unit target + `DenUITests`.
- A physical-device build's "No Accounts" / "No profiles for '<bundle id>'" from xcodebuild does not mean the
  Apple ID is signed out: xcodebuild can't use the account Xcode.app holds, and only Xcode.app mints the 7-day
  profile. `make tv` / `make phone` run `scripts/renew-signing.sh … if-needed` first, which has Xcode build once
  when the profile is missing or expires within a day (leave Xcode alone until it finishes); `make tv-renew` /
  `make phone-renew` force it.

### SwiftLint baseline

- `make lint` (`scripts/swiftlint.sh`) runs with `--baseline .swiftlint-baseline.json`, and every finding not in
  the baseline is an error. SwiftLint matches a baseline entry by its rule and reason text, and for
  `file_length`, `type_body_length`, `function_body_length` and `cyclomatic_complexity` that text carries the
  count ("currently spans 428 lines"). So any edit that changes a baselined count turns the old finding red,
  even when it shrinks the file.
- Adding to a baselined type or file: put new tests or helpers in a new file (or an extension in a new file),
  so the baselined count stays as recorded. Don't grow a baselined type body.
- Shrinking one: update just that entry's count in `.swiftlint-baseline.json` in place, without re-serialising
  the whole file. The JSON escapes `/` as `\/`, and rewriting it with another encoder rewrites every line.

### Test environment

- The DenMobile scheme's test action sets `AG_ASYNC_LAYOUTS=0`. AttributeGraph otherwise builds each view type's
  comparison layout on a background queue, and until it exists SwiftUI treats every comparison of that type as a
  change: an `.equatable()` rail redraws on every parent update. On a loaded machine that lasts seconds, which is what
  made `MobileHomeRenderCountTests` count rail redraws for unrelated writes. Render-count tests require it;
  run them through the scheme (`make check-ios-tests`), not a bare `xctest` invocation.

### Device performance recordings

- For physical-device performance recordings with `xcrun xctrace`, never stop the recorder by writing Ctrl-C to a non-interactive exec session or otherwise killing its process. Use a bounded `--time-limit`, let `xctrace` exit and save on its own, and keep the user informed while waiting.
- A recording is not successfully captured until `xcrun xctrace export --input <trace> --toc` succeeds. Verify that immediately after recording, before telling the user the trace is usable or asking them to repeat a profiling run.
- Before asking the user to interact with a device for a trace, validate the exact recording/finalization/export workflow with a short disposable recording that does not require user interaction.
- Preserve valid trace bundles until the performance work based on them is finished. Record their exact paths in the working notes; never replace or delete the last valid trace while collecting a new one.
- Use `scripts/trace-phone-performance.sh` for iPhone performance recordings. Do not construct an ad-hoc `xctrace record` command. Run its `validate` mode before asking the user to browse, then use `record`; only the script's `TRACE_VALID=` output means the recording succeeded.
- Performance validation and ordinary recording must attach to an already-running Den process. Only use the wrapper's `record-launch` mode when the user explicitly requests a cold-launch trace; never launch Den separately first, because startup must be captured from process creation.

## What deserves fixing

Den is a household app: an owner, a few family members, a TV or two, and optionally a server they run
themselves. There is no adversary inside the household, and diagnostics go only to a redacted log collector the
household runs. Judge every finding against that, not against a bank.

**Worth fixing (and filing, if you can't fix it now):**
- A person can hit it in normal use and sees something wrong, missing or stuck: wrong audio
  language, skip-credits at the wrong time, no next episode, an empty row, a frozen overlay.
- Data people care about is lost or wrong: watch progress, seen marks, watchlist, library.
- A security hole reachable from the public internet (den-edge public names, a public media listener).
- Slowness a person can feel, with a measurement or a trace showing it.
- A failing or flaky gate (`make verify`, the den-edge Playwright suite).

**Not worth an issue, a PR or a comment** — don't file these, don't fix them in passing:
- Hypothetical failures of local storage: Keychain/SQLite/UserDefaults/filesystem refusing a write,
  "verify by readback", "fail closed when unreadable", rollback-of-a-failed-rollback, quarantine.
- Numeric edge cases nobody hits: overflow, saturation, non-finite values, exhausted clocks/epochs.
- Races and "fence to the exact profile/authority" work without a reproduced user-visible symptom.
- Removing identifiers from Den's own redacted diagnostics.
- Parity for its own sake. Platforms may differ internally; only a user-visible wrong result counts.
- Localizing rare error or recovery copy, "qualify on hardware" chores, audit/tracker issues.
- Performance "opportunities" without a measurement of a felt problem.
- Bundle-size bookkeeping. Don't write size records into this file or into PRs.

**How to work:**
- Do the task you were given, then stop. Don't audit neighbouring code looking for more.
- Note anything else you noticed in one line in your final report. File an issue only if it meets
  the bar above; at most three per session, after searching for an existing one. Never file batches.
- Smallest fix for the reported symptom, one PR per issue. A PR over ~400 changed lines, or one
  touching more than one client, needs the maintainer's go-ahead first.
- Don't leave draft PRs behind: finish it to mergeable or close it.
- Fix the same bug on another client only when that client shows the same user-visible symptom.
- Tests prove the symptom is fixed (E2E/integration preferred). Don't add tests for the cases in the
  "not worth it" list.

## den-core — the shared policy ([oxyc/den-core](https://github.com/oxyc/den-core))
The sync and delivery **rules**, in Rust, used by BOTH clients: row merge, tracker-event capture and
commands, stamp issue, delivery decide, retry backoff. The TV calls it through
`Sources/DenKit/Tracking/SyncCore.swift` (`DenCore.evaluate`, JSON in / JSON out); Den Web calls the same
crate through `bindings/web`. **A rule moved in there is fixed for both at once — that is the whole point of
it**, so when watch/seen/tracker logic is duplicated between Swift and the web, the answer is usually to move
it here rather than to reimplement it twice.

**Where shared logic goes.** Logic that only the Apple apps (tvOS + iOS) need lives once in Swift, in
DenKit or DenLibraryClient, and both apps call it: never one copy per app. Move a rule into den-core only
where it makes sense: the web needs the same rule too, and the call is cheap enough on the web's wasm path
(den-core is slower there, and a per-write or per-frame call costs every save). A hot path that only the
Apple apps run stays in Swift even if den-core has a similar op.

- **This repo vendors only the built artifact** (`Vendor/DenCore/Artifacts/DenCoreFFI.xcframework`), so
  searching den for Rust finds nothing. That is NOT "the source is unavailable" — read a checkout of
  den-core next to this one. The same goes for the other den repos (`den-edge`, `den-spec`, `den-atlas`,
  `den-hearth`, …): clone them as sibling directories before concluding something can't be inspected.
- **Pure by contract** (`crates/den-sync/src/lib.rs:1`): "No clocks, storage, network, credentials, or async
  runtime. All time and provider facts arrive as inputs." Needing the current time is therefore not a reason a
  rule can't move — `Issue` and `Retry` take `now` as an argument.
- **Adding an op**: a `Request` variant (serde `tag = "op"`, snake_case) in `crates/den-sync/src/lib.rs`, the
  function, a re-export, and a case in `crates/den-sync/tests/fixtures/policy-v1.json` — which
  `shared_binding_contract` runs through `evaluate`, so it is the contract both bindings are held to.

## Companion services (separate repos)
- **den-hearth** ([oxyc/den-hearth](https://github.com/oxyc/den-hearth)) — one container running four services,
  each a crate under `crates/`:
  - `scout` — source-resolution Stremio addon (server-side stream resolution and ranking).
  - `reel` — trailers: self-hosted yt-dlp + ffmpeg (YouTube BotGuard blocks third-party download services).
    Bakes the clean-aperture (`clap`) crop into cached MP4s.
  - `subtitles` — subtitle search, sync and translation.
  - `remux` — browser playback: remuxes a release into HLS.
- **den-atlas** ([oxyc/den-atlas](https://github.com/oxyc/den-atlas)) — dataset addon: serves den-dataset's store
  (search, browse rows, the billboard and "more like this"). The app carries no copy of the dataset. The
  embedding service is `den-atlas/embed`.
- The older standalone `den-scout`, `den-reel`, `den-subtitles`, `den-remux` and `den-embed` repos are archived;
  their code lives only in the places above.

## Known platform constraints
- **The software decode path has no native transport.** AetherEngine probes VideoToolbox and routes
  anything without a hardware decoder (AV1, VP9, **MPEG-4 Part 2 / DivX / XviD**) to its software path,
  where it renders into `contentOverlayView` and publishes **no `AVPlayer`**. AVKit, left with no player,
  shows **no scrubber, no duration, no fast-forward** — and draws its own spinner over a picture that is
  playing perfectly well. Symptoms read exactly like a broken stream, so check for
  `transport: NO AVPlayer (engine route software)` in the log before chasing the network. `autoPickRank`
  demotes these releases — which only works if the codec tag is recognised, so any new encoder alias
  belongs in `StreamMetadata.videoCodec(fromTag:)`.
  **Den draws its own transport there** (`SoftwareTransportView`): position, duration, progress and
  ±10s seek, driven by the engine's clock and `seek(to:)` rather than by AVKit. Remuxing the container
  would NOT help — the software route is a decode fallback (no VideoToolbox decoder for the codec), not a
  container one, and AetherEngine already muxes fMP4 for its own HLS path.
- tvOS horizontal `ScrollView`s have **no focus-memory** (no UIKit `remembersLastFocusedIndexPath`
  equivalent), so moving up into a row column-aligns to a far card — a known limitation.
