# Local release gate

Hosted CI is optional for this project. Run the release gate locally from a clean checkout of Den:

```sh
make release-preflight
make release-local
```

The four repositories must be sibling checkouts named `den-spec`, `den-core`, `den`, and `den-edge`. Override any
location with `DEN_RELEASE_SPEC_ROOT`, `DEN_RELEASE_CORE_ROOT`, `DEN_RELEASE_DEN_ROOT`, or
`DEN_RELEASE_EDGE_ROOT`.

`release-preflight` is fast and read-only. It verifies:

- every repository is clean and reports its branch and full commit;
- den-edge’s `spec` submodule pins the same den-spec commit being released;
- native and web DenCore packages identify the same generated source;
- every DenCore source and generated artifact matches its checked-in `SOURCE.json` hash;
- shared den-spec/den-core vectors are byte-for-byte identical.

`release-local` adds the Rust workspace tests, Den’s package/static/tvOS/iOS gates, DenMobile unit and deterministic
UI smoke tests, den-edge service tests, and the web unit/lint/build/e2e suite. Its final step checks that verification
did not dirty any repository.

Prerequisites are printed by `scripts/release-local.sh`: Git, jq, Node/npm with den-edge web dependencies installed,
Rust/Cargo, Swift/SwiftLint, Xcode, and an available iPhone simulator. The mobile test target prefers an already-booted
iPhone, otherwise the newest available iPhone runtime. Set `DEN_RELEASE_IOS_DESTINATION` to any full xcodebuild
destination (for example, `platform=iOS Simulator,name=iPhone 18 Pro`) to override selection. The script deliberately does not fetch, rebase,
regenerate bindings, commit, tag, push, publish, or deploy. A failed pin or generated-artifact check must be resolved
in its owning repository before release; the gate never repairs it implicitly.
