# Den — Privacy Policy

_Last updated: 2026-11-07_

Den is a personal media browser and player for Apple TV. It is built **privacy-first** and
**bring-your-own-key**: Den has no accounts of its own, no analytics, and no advertising, and it does
not track you across apps or websites.

## What Den does NOT do
- **No tracking.** Den contains no analytics SDKs, no advertising SDKs, and no cross-app/website
  identifiers. Its App Privacy manifest (`PrivacyInfo.xcprivacy`) declares `NSPrivacyTracking = false`
  and an empty tracking-domains list.
- **No personal-data collection by us.** Den's developer operates no server that collects viewing history,
  profile identifiers or personal content. There is no Den account. Friends-and-family builds send the
  identity-free failure diagnostics described below to the household's own Den server.
- **No selling or sharing of personal data.**

## What Den stores, and where
- **On your device:** your preferences (hidden genres/languages, rating sources, subtitle/audio
  choices, etc.) in `UserDefaults`, and your library (watchlist, watched state, continue-watching
  progress, reactions) in a local database. On-disk HTTP/image caches live in the app's container.
- **Search on Apple devices has no recent-query history:** iPhone, iPad, and Apple TV do not add
  completed queries to a history store. The configured search provider still receives the active query
  needed to return results, but Den does not sync that query or publish it to diagnostics.
- **In your iCloud (optional):** if you enable it, preferences and secrets sync through **your own**
  iCloud account (Apple's Keychain / key-value store). This data goes only to Apple's iCloud on your
  behalf; the Den developer never sees it.

## Third-party services you configure (bring-your-own-key)
Den talks only to the services **you** configure, using **your** keys/tokens (stored in the device
Keychain):
- **TMDB** — movie/series metadata.
- **OMDb** — IMDb/Rotten Tomatoes/Metacritic ratings (optional).
- **doesthedogdie.com** — content warnings (optional).
- **SIMKL** — watch-tracking sync you explicitly connect (watchlist/watched/scrobble).
- **Jellyfin / Plex** — your own media servers.
- **Stremio-compatible addons** — streaming/subtitle/dataset providers you install (e.g. self-hosted
  den-scout / den-atlas / den-reel).
- **den-edge** — an optional companion/pairing relay (self-hostable, or a shared instance) for the
  phone companion, config backup, and search embedding. It relays requests you initiate; it stores no
  personal profile. Requests carry a random device identifier for pairing and abuse-prevention only.

## Friends-and-family failure diagnostics

During friends-and-family testing, iPhone, iPad and Apple TV builds send small structured failure events to
the household's den-edge server without an in-app prompt. These events contain only closed categories such as
platform, operation, outcome, bounded error class, HTTP status, app release, retry/generation counters and a
new random correlation UUID. They never contain credentials, profile/library/grant identifiers, titles,
viewing history, URLs or query strings, filenames, local paths, response bodies, cookies, subtitles, user text,
stack traces or arbitrary logs.

Delivery is best-effort and bounded: at most 16 pending events are retained in the app cache for five minutes,
an event is attempted at most twice, identical events are suppressed for one minute and at most 20 requests are
started per minute. The server validates the same closed schema and writes accepted events to its bounded
service journal so the household operator can correlate them with a short-lived failure; it is not an analytics
profile or a durable event database.

When Den makes a request to one of these, that service receives what its API needs (e.g. a title id, a
search query, your server credentials) under **its own** privacy policy — not Den's.

## Children
Den is a general-audience media app with an optional PIN-gated maturity ceiling and adult-content
filtering. It does not knowingly collect data from anyone.

## Your controls
- Disconnect the tracker (SIMKL) or remove any key in **Settings** at any time.
- Delete the app to remove all locally-stored data; disable iCloud sync in Settings/System to stop
  cross-device sync.

## Contact
Questions: open an issue on the project repository.
