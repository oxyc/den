# Shared sync policy

Den TV and den-edge web now consume the same `den-sync` Rust implementation. It is maintained in the
standalone `den-core` workspace, unrelated to den-atlas. No background sync worker is included.

Shared operations: wire merges, logical clocks, explicit event capture, event-to-command translation and
supersession, provider safety decisions, and retry delay. Swift/TypeScript adapters perform serialization,
not a fallback reimplementation. The web records encrypted user intent; the foreground TV still performs
provider delivery. Sharing code does not add SIMKL credentials or a delivery daemon to the web.

Storage, encryption, account continuity checks, provider HTTP/cache parsing, receipts, and lifecycle/UI
stay platform-specific. Existing rows and event IDs are preserved; there is no migration or journal deletion.
Failures during merge/command generation retain the journal and abort reconciliation. A successful HTTP
receipt—not merely a Rust `send` decision—is required to mark outgoing work delivered.

## Reproducible packaging

`Vendor/DenCore` is a generated, checked-in Swift package. The web has the corresponding generated package
under `web/src/vendor/den-core`. Neither build requires an unpublished sibling checkout. Each `SOURCE.json`
records identical Rust source/dependency hashes plus platform artifact hashes; regression tests verify them.
The native package includes ARM64 macOS, tvOS and iOS device/simulator slices. Intel is not packaged.

To update, run `bash scripts/build-bindings.sh --vendor` in the sibling den-core workspace, then commit the
core source and both generated client packages together. Review source changes, rerun native/WASM golden
contracts and client tests, and have an independent agent audit the resulting commits before publishing.
The same contract fixture runs through real UniFFI and real WASM; TV tests additionally exercise persistence
and bulk recovery. The browser smoke checks the server's actual CSP and offline WASM execution.

The web downloads the WASM as a separate, hashed asset. App startup schedules idle initialization (with a
timer fallback); an action promotes pending idle work and awaits the same initialization promise before
issuing its clock or recording intent. Failed loads can retry and never become empty merge results.
Library opening also awaits readiness outside per-row decoding catches. Policy calls remain synchronous
after initialization; network loading/compilation is asynchronous. Offline execution works once initialized;
a cold start needs the binary in the browser cache or an available origin. No service worker was added.

The provider read/write race remains: provider APIs do not expose compare-and-set. Unknown ordering and
newer remote edits hold removals; remote timestamps round upward and command timestamps downward across
the millisecond boundary, preventing rounding from authorizing a newer edit's removal.
