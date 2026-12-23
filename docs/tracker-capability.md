# Tracker capability

This is the shipping capability contract for watch-history trackers. A visible model type, bundled credential, or
`Connected` badge is not evidence that a target can pull, deliver, review held destructive changes, or disconnect the
active profile's account. Each cell below names the exact supported operations and authority.

## Product boundary

- SIMKL is the only household/profile tracker with a supported delivery path. Its secret and delivery rows belong to
  Owner's activity library after a household is split into profiles; they never belong to the household control log.
- Den has no Trakt integration on any target; it was removed from the code. `TrackerID` is an open string, so an
  old outbox or journal row that names `trakt` still decodes and is simply owed to no connected tracker.
- Kid and Visitor never receive tracker credential or delivery authority. Visitor activity stays device-local.
- “Pull” below means importing remote provider history/list/rating state into Den. SIMKL's modern library-log delivery
  takes a complete provider snapshot only to preflight outgoing commands and destructive removals; it does not import
  remote-only state into Den, so that cell is **Unavailable**, not an implicit pull implementation.
- More than 20 absence-derived removals are held. A delivery-capable cell must expose exact-batch review itself or
  provide a truthful handoff to a supported review surface.

## Capability matrix

`Supported` is source-supported production behavior. `Unavailable` is an intentional absent/disabled capability.
`Unqualified` means the shared implementation exists, but that packaged target has no current hardware/provider
qualification and must not be advertised as proven on that device.

| Target / active profile | Connect / disconnect | Pull | Push | Held removals | Result |
| --- | --- | --- | --- | --- | --- |
| Apple TV, legacy unsplit Owner | SIMKL supported natively | SIMKL supported | SIMKL supported | SIMKL supported natively | Supported SIMKL cell. Provider/device performance is not implied by source review. |
| Apple TV, persistent Owner | Native tracker management unavailable; Settings gives the public, non-secret Den Web handoff | Unavailable natively | Unavailable natively | Web handoff | Native UI must never project the process-global SIMKL credential as this profile's delivery state. |
| iPhone/iPad, legacy or persistent Owner | SIMKL supported for the exact active Owner activity library. | Unavailable | SIMKL delivery is performed by a capable library service, not proved as phone-owned delivery. | No native review; use Den Web | Supported SIMKL administration, with exact profile/library replacement fences. |
| Native Kid / Visitor | Unavailable | Unavailable | Unavailable | Unavailable | Role/privacy exclusion. No route or mutation authority. |
| Browser, legacy or persistent Owner | SIMKL supported on the exact Owner activity library | Unavailable | Supported while its visible service owns the library delivery lease | Supported | Household devices/recovery remain on the household control log; tracker selection and commands never do. |
| LG/webOS, legacy or persistent Owner | Shared modern Web SIMKL implementation | Unavailable | Shared modern Web implementation | Shared modern Web implementation | **Unqualified** on hardware/provider behavior; #35 owns qualification. Do not present source parity as a device result. |
| Samsung/Tizen current tier, legacy or persistent Owner | Shared modern Web SIMKL implementation | Unavailable | Shared modern Web implementation | Shared modern Web implementation | **Unqualified** on hardware/provider behavior; #35 owns qualification. |
| Experimental Tizen 3 | Unavailable; tracker UI and delivery runtime are compiled out | Unavailable | Unavailable | Unavailable | Explicit reduced viewer-only build. Another capable device may deliver the same Owner profile. |
| Browser-family Kid / Visitor | Unavailable | Unavailable | Unavailable | Unavailable | Profile Settings exposes personal settings only; no tracker model or command route. |

## Authority, replacement and recovery

- Browser-family Settings opens household `connections` and recovery from the household model, but opens SIMKL state
  and sends connect/disconnect/approval commands through the exact active Owner activity model. Replacing either model
  replaces the complete Settings authority bundle and releases the old leases before an old answer can republish.
- Native mobile admits tracker management only while the paired session is ready, its exact Settings identity and
  library still match, and the active persistent profile is Owner (or the library is legacy unsplit Owner). Provider
  polling, token replacement, disconnect, status refresh and UI publication are operation- and authority-fenced.
- Native Apple TV legacy Owner retains direct SIMKL behavior. Persistent Owner has no native profile-scoped tracker
  transport, so direct routes are refused and the global Keychain account is not rendered as supported state.
- Connection refusal, selector failure and command failure remain errors with retry; they are not rendered as an empty
  or unsupported account. Disconnect must preserve the currently published connection when durable removal fails.

## Performance and qualification

This decision adds no polling, provider call, cache or background task. Browser delivery already uses its visible-page
scheduled service and multi-context lease; native legacy Apple TV already uses foreground pull/drain plus library-log
delivery. Request count, bytes, latency, CPU, memory, energy, provider rate-limit cost, real remote focus and hardware
behavior remain unqualified unless a matched recording says otherwise. In particular, retaining both legacy direct
SIMKL sync and log delivery needs provider-request measurement before either lane is expanded.

Any future tracker or target must reopen this matrix. Adding a tracker requires an explicit provider/product decision,
exact profile-scoped transport, durable pull/push semantics, held-removal review or handoff, failure/retry and
cancellation coverage, localization/accessibility, hardware qualification, and matched startup/complete bundle
measurement under the standing rule.
