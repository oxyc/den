# Mobile administration parity seams

Issue #414 requires mobile administration to reuse authenticated shared clients instead of reconstructing encrypted
household policy in SwiftUI. The current implementation status is:

- **Plugins/trust:** supported by `PairedAddonApprovalStore` through `PairedLibrarySession`. Mobile can approve,
  decline, and revoke display-safe offers; install URLs and trust keys remain capability-confined.
- **Assistants:** supported by the active `LibraryLog` through `PairedLibrarySession`. Mobile receives only an opaque
  grant id, client label, capability flags, and den-core-derived states, and can revoke a fresh listed grant.
- **Profile/Kid administration:** `KidProfileAdministrationCoordinator` now owns the shared Owner/PIN and household-
  generation fence around the existing DenKit creation and policy engines. Both tvOS and mobile consume it; mobile can
  list Kids, create one, and edit its age/unrated-content policy without exposing profile keys. Rename and delete remain
  absent because DenKit has no den-core-backed lifecycle engine for those mutations yet.
- **Recovery codes:** `RecoveryCodeService` now owns shared status, creation, confirmation, cancellation, turn-off, and
  redemption orchestration. Mobile exposes the Owner-only active-household lifecycle through `PairedLibrarySession`;
  tvOS also consumes the opaque redemption capability. Mobile can redeem a code into an atomic device-only
  `HouseholdSession` without manufacturing TV pairing provenance.
- **Library-key rotation:** supported on iPhone and iPad under Linked Devices › Security. DenKit owns both compound
  profile reset and the extracted legacy move/pending/held coordinator; tvOS and mobile consume the same engines.
  Mobile adopts a successor by expected-current replacement of the complete device-only `HouseholdSession`, records
  `rotatedOnDevice` provenance, resumes its journal before ordinary startup (including after the old key is retired),
  and exposes ambiguous held-key adoption only as an explicit person-confirmed action. Den Web detects retired keys but
  does not initiate rotation.
- **Guest sharing/invite redemption:** no shared Apple client exists for the complete grant/invite lifecycle.
- **History import/export:** no shared profile-scoped coordinator combines title and episode history with authenticated
  log convergence. Exporting only a local cache would be incomplete and potentially misleading.

Unsupported rows should remain absent from mobile settings until focused shared clients own their lifecycle,
generation fencing, secure storage effects, and profile authority checks. Library-key reset now meets that bar through
the shared coordinators described above.

## Native library-key rotation delivery order

Rotation landed in independently testable slices; the mobile button was exposed only after the shared recovery path:

1. Give DenKit profile reset separate journal storage and household-key read/install dependencies. Successor adoption
   must name the expected old key and preserve the journal when another key wins, rather than overwriting it.
2. Extract legacy move, pending/held-key settlement, and lost-response recovery from tvOS `LibraryLogSync` into one
   shared coordinator with injected edge origin, device identity, journal store, and household-key store. tvOS must
   consume it before mobile does.
3. Add an expected-session replacement to `HouseholdSessionStore`. A successful mobile rotation writes a distinct
   `rotatedOnDevice` origin and drops stale TV pairing provenance; it is neither paired nor recovered access.
4. Put the policy-aware API behind `PairedLibrarySession`: legacy only after an authenticated absent directory;
   profile-aware only for a fresh Owner authority and PIN; invalid, stale, or unknown topology always fails closed.
5. Add launch-time resume/held-outcome handling in `MobileAppState`, prevent forgetting the household while a durable
   reset may own the only successor key, and reopen the session under its new protected namespace after adoption.
6. The touch UI lives under Linked Devices › Security, with irreversible-progress/resume presentation, a recovery
   route even when the old library reports moved, and a durable new-recovery-code action after verified adoption.

No den-edge, den-core, or den-hearth change is required for this extraction. Edge already implements the v4 move and
v5 profile reset lock/recovery contracts; moving decrypted policy or key adoption there would weaken the trust model.

## Cross-platform ownership audit

The follow-up audit moved behavioral policy out of individual Apple views and players:

- `EpisodeLibraryCollections` now supplies title/episode de-duplication, ordering, and summaries to mobile and tvOS;
  both Apple stores create local episode edits through DenKit's canonical `EpisodeRow` constructor.
- `PlaybackProgressPersistencePolicy` owns evidence gates, episode/movie floors, watched normalization, and cadence for
  mobile and tvOS. Player adapters still collect their platform-specific evidence.
- Mobile source recovery walks the original authorization-bound AVPlayer candidates through DenKit's existing
  `PlaybackFallback` policy. Aether remains a tvOS adapter rather than a second mobile-only product contract.
- `SubtitleTrackVisibilityPolicy`, role-aware `TrackSelection`, and `ProfilePreferenceSchema` now own the shared
  language/filter/ranking and profile-key rules. The legacy household maturity ceiling is not profile-writable.
- `SubtitleSelectionPolicy` compares embedded and sidecar choices with the same original/dub context on both Apple
  platforms, and both menus apply the same independent per-inventory language caps.
- `EpisodeHistoryProjection` owns regular-episode watched totals, Specials handling, stale-shape behavior, and latest
  watched coordinates for both Apple clients.
- `DownloadRows.starterValues` and `DownloadRows.starting` own Apple start/re-press construction; tvOS and mobile then
  pass those identical rows through den-core merge and cancellation policy.
- Kid administration, recovery ceremonies, and assistant projection are shared client services consumed by both
  Apple shells; iOS scene lifecycle now abandons an unconfirmed recovery draft on backgrounding.

Two broader promotions remain repository-level protocol work rather than app parity defects: the now-shared Apple
download start/re-press constructor could ultimately become a den-core operation, and Web/Apple collection aggregation
could ultimately become one den-core/WASM projection. The authoritative merge, status, cancel, prune, Continue Watching
decision, episode rows, and cross-Apple projections are shared today and covered by matching contract tests.

## Mobile remote playback controls

`LibraryLog` retains the exact device, title identifier, season, and episode from authenticated profile-position
writes. `PairedLibrarySession` publishes controls only when one fresh exact play maps to one current TV capability;
stale, malformed, hidden, or simultaneous plays remain unavailable. This projection survives app relaunch after the
next reached-head activity sync. Inbox control version 1 is a compatible payload floor, so Apple clients preserve and
accept advertised versions greater than or equal to 1 while continuing to send the v1 payload.

An episode paused on tvOS restamps its unchanged position once at the explicit pause, then stops producing periodic
playing evidence. Its *playing* evidence therefore expires after `RemotePlays.gap` (120 seconds), while its exact
coordinates remain eligible for guarded transport for
`RemotePlays.controlRetention` (10 minutes). During that paused window mobile labels the target as recent and offers
only Play/Resume; Pause, seek, and target switching still require fresh playing evidence. Routing always requires a
listening TV and the receiver rejects a changed title or episode. Exactly one active target wins over older dormant
entries; multiple active targets, or multiple dormant targets when none is active, fail closed before capability
mapping. After ten minutes controls fail closed.

A future profile-scoped ephemeral playback heartbeat could distinguish paused, stopped, and playing without this
bounded inference and allow longer restoration. That state must be implemented by tvOS, Web, and mobile together; it
must not be placed in household `set:devices`, which would leak one profile's active title to other profiles.
