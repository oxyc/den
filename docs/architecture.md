# Den architecture

Den is a neutral media player: discovery comes from metadata services (TMDB, plus den-atlas when it is
running), and playable streams come only from sources the user adds (a Plex or Jellyfin server, or
Stremio-compatible addons). Den bundles, presets and recommends no addon, and its UI and copy name no
acquisition provider.

## Components

```
Den (tvOS app, SwiftUI)          App/Den         tabs, screens, focus, player, Settings
DenMobile (iPhone/iPad, SwiftUI) App/DenMobile   the same product on touch, plus widgets/Live Activity/share
  └─ DenLibraryClient            Sources/DenLibraryClient   paired-library session both apps use
       └─ DenKit                 Sources/DenKit  platform-agnostic core, headless `swift test`
            ├─ TMDB, Ratings, Search, Reco       discovery and metadata
            ├─ Addons, Sources                   Stremio protocol client, Plex/Jellyfin, source outcomes
            ├─ Player                            the shared playback session (rate, buffering, switching)
            ├─ Library, Sync, Tracking           the encrypted library record log and delivery
            ├─ Profiles, ContentWarnings         Owner/Kid/Visitor profiles and content policy
            ├─ Pairing, Security                 CPace pairing, Keychain-backed secret store
            └─ Logging, Diagnostics              DenLog with redaction, the on-device viewer
       └─ DenCore (vendored xcframework)         den-core's shared rules, called as JSON in / JSON out
```

Code that only the Apple apps need lives once in DenKit or DenLibraryClient. A rule Den Web needs too lives in
[den-core](https://github.com/oxyc/den-core) so both clients run the same implementation.

## Identity

- A title is a typed `(mediaType, tmdbId)` key everywhere: TMDB movie and TV ids overlap.
- Addons are keyed by IMDb ids. Den resolves TMDB → IMDb through `/external_ids` (cached) when a title page
  opens or Play is pressed; an episode's stream id is `tt…:season:episode`. A title with no IMDb id is
  discovery-only and says so.
- TMDB season/episode numbering can differ from the ordering an addon uses (split seasons, specials), so
  episode mapping is a tested component, not a string format.

## Sources

- **Protocol only.** Den reads an addon's `manifest.json`, `/stream`, `/subtitles` and catalogs, and honours
  `behaviorHints` (`bingeGroup` for next-episode picks, `notWebReady`, `proxyHeaders`, `videoHash`/`videoSize`
  for subtitle matching). It also understands den-hearth's neutral superset (`source-presentation-v1`,
  `playback-sessions-v1`, `hearth-jobs-v1`, `content-identity-v1`, `read-resources-v1`); see
  [stremio-superset.md](stremio-superset.md). Den-only stream parameters go only to an addon whose manifest
  advertises them.
- **Untrusted input.** An addon URL must be https, or http for a local host only (localhost, `*.local`,
  RFC 1918). Responses have size and time limits, and every addon string is treated as hostile.
- **Prefetch the list, not the video.** Opening a title resolves its source list in the background (debounced,
  cached, cancelled on leave) and pre-decides the automatic pick. No video is buffered until Play. Manual source
  choice is a secondary screen, never a prompt.
- **Downloads** are a household download-service queue (`hearth-jobs-v1`; see
  [download-management.md](download-management.md)): the service owns scheduling, retries and retention, and
  Den renders its status. No client stores playable media offline.

## Playback

- **Routing per file.** AVPlayer plays its native containers (HLS, MP4) with true Dolby Vision and Atmos.
  AetherEngine (FFmpeg demux, VideoToolbox decode, libdovi for Dolby Vision) plays MKV and everything else.
- **Software fallback.** A codec with no VideoToolbox decoder (AV1, VP9, MPEG-4 Part 2) takes AetherEngine's
  software path, which publishes no `AVPlayer`; Den draws its own transport there (`SoftwareTransportView`).
  The automatic pick demotes these releases.
- **The shared session** in `DenKit/Player` decides buffering, read-ahead and stream switching once for tvOS and
  iOS: at most one switch for slowness per session, and pausing never counts as a stall. A failed or stalled
  source falls back to the next one, bounded, and then to an actionable error.
- Playback is fixed at 1×; there is no speed chooser.

## Library and sync

- The library (watchlist, Continue Watching, seen marks, ratings, preferences, keys and the plugin list) is a
  **record log** defined by [den-spec](https://github.com/oxyc/den-spec) (library-v4). Merge and delivery rules
  come from den-core.
- With a den-edge configured, the log syncs through it **sealed end to end**: den-edge stores ciphertext and
  never holds the library key. Apple TVs on one Apple ID share the key through iCloud Keychain; any other device
  (Den Web, a TV on another Apple ID, a phone) gets it by **pairing** with the code a TV shows (CPace, relayed
  by den-edge, which can't read it).
- With no den-edge the library stays on the device.
- Secrets live in the Keychain behind `SecureStore`, never in `UserDefaults` or logs.
- Watched is sticky: only an explicit "unseen" clears it. A series' Play resumes the in-progress episode, else
  the next unwatched one.

## Profiles and content policy

A household has an Owner and optionally Kid and Visitor profiles. Each profile's policy (age limit, unknown
ratings, per-title allowances) is enforced on every discovery path; a missing policy fails closed. Owner
administration that needs secrets (guest invitations, the Owner PIN, per-title Kid access) is done in Den Web;
the native apps hand off to it without carrying household identifiers.

## den-edge

[den-edge](https://github.com/oxyc/den-edge) is optional and self-hosted. It relays the encrypted library log,
pairing, the companion inbox (add an addon, Play on TV) and Den Web, and publishes a routes table (`GET /routes`,
den-spec routes-v1) listing every address each service answers on; devices probe it and use the one that
responds. A build names its den-edge through `DEN_EDGE_*` in `Secrets.xcconfig`, or the user sets one under
Settings › Advanced. Test runs never reach a configured den-edge.

## Discovery

TMDB provides browse, search and title metadata. When den-atlas is installed, it serves search, rows, the
billboard and "more like this" from den-dataset's store (about 47,600 titles that have a Wikipedia plot; titles
outside it have no semantic signal, so every feature built on atlas degrades for them). Lists paginate and keep
loading on scroll rather than stopping at a fixed slice.

## Observability and privacy

- `DenLog` wraps `os.Logger` with per-subsystem categories and redaction by default: addon URLs, keys, account
  ids and stream URLs never appear in the clear. A build may ship its redacted log to a LAN collector
  (`DEN_REMOTE_LOG_HOST`); empty means off.
- No tracking or analytics SDKs. Attribution for TMDB, JustWatch and TVmaze is shown wherever their data is.
- TMDB data cached on a device is kept at most six months, and no TMDB text goes into embeddings or the dataset.
