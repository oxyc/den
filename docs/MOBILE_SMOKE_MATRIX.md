# DenMobile smoke matrix

`make check-ios-tests` runs the deterministic rows below on an iPhone simulator and
`make check-ios-ui-tests-ipad` repeats the UI rows on an iPad simulator, both in a DEBUG-only app harness. The launch gate requires both
`DEN_MOBILE_UI_TESTING=1` and `--mobile-smoke-fixture`; Release builds do not compile the harness. Fixture state uses no
Keychain credential, household session, network request, or production capability.

| Scenario | Automated assertion |
| --- | --- |
| Local only | Library watchlist action persists, remote playback and targets are absent, and the production Terms view opens. |
| Episode actions | Episode 2 remains the exact selection while individual Mark Seen, Mark Series Seen, and confirmed destructive Unwatch All produce the expected in-memory result. |
| Owner transport | The named current target receives Play, Pause, -15, and +30; switching targets updates the exact receipt; device administration and Settings playback status are visible. |
| Authority transition | Switching Owner to Kids dismisses retained detail, clears search, invalidates the old target/capability, hides administration, and reports no available target until a new authorized session exists. |
| Fresh Kids session | Remote playback is available for its valid named target and Settings reports it, while device administration remains absent. |
| Native playback presentation | An exact source is selected before the player can open; the saved 18:42 resume point, selected source, audio language, explicit subtitle state, and play/pause state survive the presentation flow. |

These tests protect app launch wiring, presentation cleanup, exact UI intent routing, destructive confirmation, and
visible authorization boundaries. Their results are deliberately fixture-local: they do not claim persistence,
server authorization, command delivery, decoding, system PiP/AirPlay behavior, or cross-client convergence. Before a release, manually exercise these live
rows with non-production household data:

| Live row | Expected result |
| --- | --- |
| Pair iPhone, then open the same household on web, LG, Apple TV, iPad, and Samsung | Select the same profile independently on each device; that profile's library mutations converge everywhere after sync. |
| Switch Owner to a PIN-protected Kids profile | The shared profile presenter enforces the real PIN policy and stale search/detail UI disappears. |
| Add/remove Watchlist and mark watched on iPhone/iPad | Each action survives relaunch and converges on every linked client; fixture automation covers only the immediate local result. |
| Select an exact episode, mark it watched, mark the full series watched, then confirm Unwatch all | Episode and series progress survive relaunch and converge without affecting another profile; fixture automation covers selection and immediate results only. |
| Open a detail as Owner with an authorized TV online; send Play, Pause, -15, and +30 | Each command reaches that TV and its real state changes; fixture automation covers only named intent/receipt routing. |
| Select a different linked TV for remote playback | The command reaches exactly the selected target and no other linked TV starts playback; verify this physically because the fixture has no network. |
| Repeat as Kids with a valid linked TV | Play on TV remains available; the receiving TV enforces parental playback policy, while device administration remains Owner-only. |
| Repeat as local-only, offline, and with no authorized TV | Play on TV is absent; no launch flag can manufacture a production capability. |
| Inspect Settings after real playback and after relaunch | Available-target and last-command status reflect the authoritative session/local receipt and do not imply that a TV is still playing. |
| Start an on-device movie and episode from real add-on sources | The source picker exposes no URL or secret, the selected release opens, the saved position is offered, and progress/history converge on web and every linked TV. |
| Switch embedded audio and subtitle tracks, including explicit Off | The selected tracks take effect; Off stays off for the session and Automatic/language preferences are honored on the next title. |
| Background the app, lock the device, and return during playback | Audio/background policy behaves as intended, progress is not lost or duplicated, and foreground playback resumes at the exact current position. |
| Enter and leave Picture in Picture on a physical iPhone and iPad | Video and controls remain usable, returning restores the player once, and finishing in PiP writes one completion receipt. |
| Route playback to and from a real AirPlay receiver | The selected route plays with working transport and tracks; disconnecting returns safely without exposing a signed source URL. |
| Let a signed source expire or revoke its add-on/profile while resolving and while playing | Resolution and preparation fail closed; stale authority cannot publish or retain a player, and retry obtains a newly authorized source only. |
| Exercise iPad portrait, landscape, Split View, and Stage Manager widths | Sidebar/tab adaptation preserves the selected title and profile, every control remains reachable, and sheets/player dismissal return to the correct context. |
