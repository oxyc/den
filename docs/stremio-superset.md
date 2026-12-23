# Den ⊃ Stremio — how Den extends the protocol without breaking it

Den is a **strict superset** of the
[Stremio Addon Protocol](https://github.com/Stremio/stremio-addon-sdk/blob/master/docs/protocol.md):
standard Stremio addons work out of the box for direct HTTPS streams, catalogs, metadata, and subtitles,
while **Den-only neutral extensions** (defined in `spec/wire/`) let Hearth and companion services provide
localized source presentation, neutral playback sessions, durable background jobs, namespaced content
identities, and semantic discovery without putting provider-specific acquisition logic inside Den.

## Neutral contract surface (`spec/wire/`)

| Contract | Purpose | Standard Stremio fallback |
|---|---|---|
| `source-presentation-v1` | Localized display `name`/`description`, opaque `sourceOptionId`, neutral `readiness` (`ready`, `preparing`, `unavailable`, `unknown`), and explicit `actions` (`play`, `prepare`). | Standard Stremio streams render `title`/`description` and remain directly playable even when readiness is unknown. |
| `playback-sessions-v1` | Opaque session open, refresh, retry, replacement, and track selection owned by Hearth; localized explanations rendered verbatim. | Direct HTTPS streams open straight in the player with no Hearth session. |
| `hearth-jobs-v1` | Server-owned durable download requests, references, jobs, progress, and explicit `retry`/`cancel` actions. | Downloads require a Hearth jobs authority. |
| `content-identity-v1` | Namespaced content and video identities (`tmdb`, `imdb`, `addon:<namespace>`) so non-TMDB addon items browse, play, and track progress cleanly. | Standard IMDb (`tt…`) and TMDB-bridged content continue to resolve as before. |
| `read-resources-v1` | Neutral catalog, meta, stream, and subtitle read envelopes with structured media facts (codec, container, size, languages, frame rate). | Standard Stremio catalog/meta/stream/subtitle payloads decode with defaults. |
| `compatibility-v1` | Executable compatibility fixture corpus verifying neutral and standard-Stremio interoperability. | Verified by `spec/tools/validate_compatibility.py` and `NeutralCompatibilityFixtureTests`. |

## Protocol features Den intentionally excludes

- **No torrent or provider acquisition logic in Den.** Den drops `infoHash` / `sources` / `ytId` and never
  parses seeder counts, cache states, provider failure reasons, or retry rules. Acquisition, readiness,
  preparation, retries, and durable scheduling live outside Den.
- **Verbatim display copy.** Localized explanations returned by Hearth are rendered verbatim and never
  parsed for control flow.
- **Structured facts stay structured.** Codec, container, file size, languages, measured delivery rate,
  availability/actions, opaque IDs, and progress remain typed fields.
