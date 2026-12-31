# Contributing to Den

Thanks for helping. Den is a small project: open an issue before a large change so we can agree on the
approach first. Code conventions (reusable components, settings screens, comments, where shared logic
goes) are in [AGENTS.md](AGENTS.md); they apply to people and coding agents alike.

## Setup

- macOS 27 with **Xcode 27** selected (`xcode-select -p`). The app targets tvOS 27 and iOS 27.
- `make bootstrap` installs the tvOS simulator runtime, creates the **DenTV** simulator and checks out the
  `spec/` submodule ([den-spec](https://github.com/oxyc/den-spec), the wire formats DenKit's tests check).
- Local build settings, both gitignored:
  - `cp App/Config/Secrets.example.xcconfig App/Config/Secrets.xcconfig`. Every value is optional: the
    build uses the project's den-edge unless you set `DEN_EDGE_*` here (empty means no server; see
    [Connecting to a server](README.md#connecting-to-a-server)). Add the API keys you want to develop against.
    Never commit this file.
  - `cp App/Config/Signing.example.xcconfig App/Config/Signing.xcconfig`, needed only for a physical device.
    Set `DEN_DEVELOPMENT_TEAM`, a `DEN_BUNDLE_IDENTIFIER` of your own, and the device identifiers from
    `make tv-devices`. Do not choose a team in Xcode's Signing & Capabilities tab: that writes it into the
    tracked project.
- In a Git worktree, `make tv-secrets` links both files from the primary checkout.

## The gate

`make verify` is the check every pull request must pass locally: secret hygiene, the anti-stub and
settings/accessibility lints, pinned SwiftLint (strict, against `.swiftlint-baseline.json`), DenKit with the
coverage gate, the tvOS app build with `DenLogicTests` and a UI smoke set, and the iOS shell. CI runs the
same checks on GitHub-hosted runners.

| Command | What it runs |
|---|---|
| `make verify-fast` | DenKit and the lints only; the quick inner loop |
| `make check-app` | Compiles the tvOS app without tests |
| `make verify` | The gate above |
| `make verify-full` | `make verify` with every tvOS UI test and the app coverage gate; run it after navigation or focus changes |
| `make test-ui-smoke` / `make test-ui` | The tvOS UI smoke set / every tvOS UI test |
| `make check-ios-app` / `make check-ios-tests` | Compile the iPhone/iPad app / run its unit and UI smoke tests |
| `make check-ios-ui-tests-ipad` | The iPhone UI matrix on an iPad simulator |
| `make test-deploy` | The `deploy/` kit's contract tests |
| `make lint` | SwiftLint alone |
| `make logs` | Stream the simulator app's log |
| `make icon` | Redraw the app icon from `scripts/gen-icon.swift` |

Builds share derived data under `~/.cache/den/DerivedData/` between worktrees; `DERIVED_DATA=.build` gives a
worktree its own. `make clean-build-cache` and `make prune-build-cache` clear the shared trees.

## Physical devices

`make tv` and `make phone` build, sign, install and launch on the paired Apple TV or iPhone (`make ipad` for an
iPad). Pair an Apple TV under *Settings › Remotes and Devices › Remote App and Devices* and then in Xcode's
*Devices and Simulators* window, with the Mac on the same network. A Personal Team profile expires after
seven days; the commands renew it through Xcode when it is missing or about to expire (`make tv-renew` forces
it). The paid targets (`make tv-paid`, `make phone-paid`) add Top Shelf, widgets, the share extension, App
Groups and SharePlay and need the paid Apple Developer Program.

To keep Den signed without weekly builds, let [atvloadly](https://github.com/bitxeno/atvloadly) own the app
between them: `make tv-ipa` packages what `make tv` would install as `.build/Den.ipa`, and atvloadly installs it
and re-signs it before the seven days run out. Two settings make both update the same app and keep its data:
sign in to atvloadly with the Apple ID behind `DEN_DEVELOPMENT_TEAM`, and enter your `DEN_BUNDLE_IDENTIFIER` as
its custom bundle identifier (left empty, it appends the team id and installs a second Den). Turn its refresh off
while you use `make tv`, or it puts its older copy back. The `.ipa` contains your private build settings, so
don't publish it.

The simulator has no hardware video decoder, so everything there plays on AetherEngine's software path.
Native AVPlayer playback, seek previews and AVKit transport behaviour can only be checked on a device.

On a device, an addon or server on your LAN needs the address of the machine running it, not `localhost`,
and tvOS asks for local-network permission the first time Den reaches it.

## Pull requests

- One topic per pull request, with tests that fail without the change. Prefer tests through the real code
  path (integration or UI) over isolated units.
- Keep the SwiftLint baseline counts as they are: put new code in new files rather than growing a baselined
  type (see [AGENTS.md](AGENTS.md)).
- User-visible strings go through `App/Shared/Localizable.xcstrings`.
- Run `make verify` and say in the description what you ran and on which devices or simulators.
- By contributing you agree that your contribution is licensed under the [MIT licence](LICENSE).
