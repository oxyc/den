# Den

Den is a native media app for **Apple TV (tvOS)**, **iPhone** and **iPad**. It gives you TMDB-powered
discovery (search, rows, cast and crew, "more like this") and plays from sources **you** add: your own
Plex or Jellyfin server and **Stremio-compatible addons**. Den ships no content and no sources, and it
recommends none: until you add something, nothing is playable.

The Apple TV app and the iPhone/iPad app share one core (`DenKit`), one library and sync layer, and one
playback-source layer. An optional self-hosted server, **den-edge**, adds cross-device sync, phone pairing
and Den Web; without it Den runs on one device with the addons you add by URL.

## Build it

Requirements: macOS 27 with **Xcode 27** (tvOS 27 and iOS 27 SDKs).

```sh
make bootstrap                                                      # tvOS runtime, the DenTV simulator, the den-spec submodule
cp App/Config/Secrets.example.xcconfig App/Config/Secrets.xcconfig  # gitignored; every value is optional
make verify                                                         # build + the local test gate
```

Open `App/Den.xcodeproj` and run the `Den` scheme on the **DenTV** simulator, or `DenMobile` on an iPhone
or iPad simulator.

### Connecting to a server

Out of the box a build uses the project's den-edge (`d-api.oxy.fi`, Den Web at `d.oxy.fi`), set as the
default in `App/Config/Den.xcconfig`. Starting a new library there needs an **invite** from an existing
member; without one, the app still browses with a TMDB key (Settings), plays from Plex or Jellyfin, and
takes Stremio addons by manifest URL (Settings › Plugins), and the library stays on that device. Linking
devices and Den Web need a library on a den-edge.

To use your own den-edge, run [den-edge](https://github.com/oxyc/den-edge) (its
[self-hosting guide](https://github.com/oxyc/den-edge/blob/main/docs/self-hosting.md) covers it; the `deploy/`
kit in this repo is one way to host it with the other services), then either:

- set `DEN_EDGE_API_HOST` (the device API over https) and `DEN_EDGE_WEB_HOST` (Den Web) in
  `Secrets.xcconfig`, optionally `DEN_EDGE_LAN_HOST` for a plain-http address on your LAN. They override the
  defaults; set them empty for a build that contacts no Den server, or
- turn on **Settings › Advanced › Use a custom server** on the TV.

With a server, the library, watch progress, preferences and plugin list sync between your devices as an
end-to-end encrypted record log: den-edge stores ciphertext only. Devices on one Apple ID share the key
through iCloud Keychain; any other device gets it by pairing with the code a TV shows.

### On a real device

`make tv` and `make phone` sign, install and launch on a paired Apple TV or iPhone. Signing comes from a
gitignored `App/Config/Signing.xcconfig` (copy `Signing.example.xcconfig` and set your team and a bundle
identifier of your own). A free Personal Team works; its profile lasts seven days, and re-running the
command renews it. Top Shelf, widgets, the share extension, App Groups and SharePlay need the paid
Apple Developer Program and the `make tv-paid` / `make phone-paid` targets. [CONTRIBUTING.md](CONTRIBUTING.md)
has the details.

## What it does

- **Discovery:** TMDB browse and search (with Siri dictation on tvOS), title pages with cast, crew,
  filmographies and related titles, and dataset-backed rows and "more like this" from den-atlas when you
  run it.
- **Sources:** the Stremio addon protocol (`manifest.json`, `/stream`, `/subtitles`, catalogs) plus an
  optional neutral superset served by den-hearth. Den presents what an addon returns; it has no
  provider-specific logic.
- **Playback:** AVPlayer for HLS/MP4 (true Dolby Vision and Atmos), and
  [AetherEngine](https://github.com/superuser404notfound/AetherEngine) (FFmpeg demux, VideoToolbox decode)
  for MKV and everything else. Resume, next episode, audio and subtitle selection.
- **Library:** watchlist, Continue Watching, seen marks and ratings, with profiles (Owner, Kid, Visitor)
  and per-profile content policy.

## Repository layout

| Path | What |
|---|---|
| `Sources/DenKit`, `Tests/DenKitTests` | Platform-agnostic core, tested headless with `swift test` |
| `Sources/DenLibraryClient` | The paired-library client both apps use |
| `App/Den`, `App/DenUITests`, `App/DenLogicTests` | The tvOS app and its tests |
| `App/DenMobile`, `App/DenMobileTests`, `App/DenMobileUITests` | The iPhone/iPad app and its tests |
| `App/Config` | Build settings; `Secrets.xcconfig` and `Signing.xcconfig` are local and gitignored |
| `Vendor/DenCore` | The built [den-core](https://github.com/oxyc/den-core) policy library (Rust, vendored as an xcframework) |
| `spec/` | [den-spec](https://github.com/oxyc/den-spec) submodule: the wire formats the tests check against |
| `deploy/` | A generic kit for hosting den-edge and the addons with Podman Quadlets |
| `docs/` | [Architecture](docs/architecture.md) and design notes |

## Related repositories

| Repo | What |
|---|---|
| [den-edge](https://github.com/oxyc/den-edge) | Sync relay, pairing and Den Web (Rust + Svelte) |
| [den-core](https://github.com/oxyc/den-core) | Shared sync and delivery rules for the Apple apps and Den Web |
| [den-spec](https://github.com/oxyc/den-spec) | Wire formats and contract fixtures |
| [den-hearth](https://github.com/oxyc/den-hearth) | Optional addons: source resolution, trailers, subtitles, browser remux |
| [den-atlas](https://github.com/oxyc/den-atlas) | Dataset addon: search, rows and "more like this" |
| [den-dataset](https://github.com/oxyc/den-dataset) | Builds the dataset den-atlas serves |

## Brand and app icon

The mark is the lowercase wordmark **den** with the final *n* drawn as an arch, warm light inside it.
There is no source art: every size is drawn from a fractional geometry spec in `scripts/gen-icon.swift`.
Edit the script, never the PNGs, and run `make icon`. It fails if Helvetica Neue Medium is missing rather
than substituting a face. Flat renders for use outside tvOS are in `docs/brand/`.

## Licence

MIT, see [LICENSE](LICENSE). Third-party components and their licences are listed in
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) and in the app under Settings › Licences. This
product uses the TMDB API but is not endorsed or certified by TMDB. Security issues: see
[SECURITY.md](SECURITY.md).
