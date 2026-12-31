# Den — local verification is canonical; hosted CI is optional automation.
# Hardened in M0-05 (lint/warnings/coverage gates). Steps degrade with a clear
# message when an optional tool is missing, never a cryptic stack trace.

DEVICE ?= DenTV
TVOS_DESTINATION ?= platform=tvOS Simulator,name=$(DEVICE)
SWIFT_DEV_SCRATCH ?= .build/swift-dev
SWIFT_COV_SCRATCH ?= .build/swift-coverage
# One SwiftPM checkout per pin set, shared by every worktree and every derived-data tree: AetherEngine +
# FFmpegBuild are ~1 GB, and each .build/dd* used to hold its own copy. Keyed by the app's Package.resolved, so
# worktrees on different pins never check out over each other.
PACKAGE_PINS = App/Den.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
PINS_HASH := $(shell shasum -a 256 $(PACKAGE_PINS) | cut -c1-12)
SOURCE_PACKAGES ?= $(HOME)/.cache/den/SourcePackages/$(PINS_HASH)
SPM = -clonedSourcePackagesDirPath $(SOURCE_PACKAGES) -disableAutomaticPackageResolution -skipPackageUpdates \
	$(COMPILE_CACHE)
# Derived data is shared the same way: one tree per pin set and build kind (dd = Debug tvOS sim, dd-tv = make tv, …).
# Sharing the tree alone saves the disk and the ~250 SDK module PCMs, but not the package compiles: Xcode runs every
# Swift compile with -working-directory <worktree>/App/Den.xcodeproj, so AetherEngine's command differs per worktree
# and the build system runs it again (measured: a second worktree took 626 s against 679 s cold).
# Xcode's compilation cache closes that gap. Each tree holds one content-addressed cache (CompilationCache.noindex),
# and prefix mapping writes this worktree's path as /^worktree in every cache key, so a compile whose inputs are
# byte-identical (AetherEngine, Nuke, Sodium, an unchanged DenKit) is replayed from the cache in any worktree, and one
# whose sources differ (this worktree's app) gets a key of its own: one worktree's code cannot end up in another's
# build. Two builds on one tree would corrupt its build database, so XCB takes the tree's lock and a second build
# waits. Test results, which the coverage gate reads, stay in the worktree (RESULTS). DERIVED_DATA=.build gives this
# worktree private trees again, e.g. for a measurement that must not share; COMPILE_CACHE= turns the cache off.
# make clean-build-cache / prune-build-cache delete shared trees.
# Prefix mapping also rewrites #filePath, so a target that finds its fixtures through #filePath (DenLogicTests,
# DenMobileTests) sets DEN_PREFIX_MAPPING = NO and compiles with the real path; it misses the cache in a new worktree,
# every other target still hits it.
# It rewrites the paths in a target's coverage map as well, and xccov then finds no source file for that target: the
# report lists it with 0 of 0 lines. The run the app coverage gate reads (test-ui) therefore passes
# DEN_PREFIX_MAPPING_Den=NO, which compiles the app target alone with real paths; a target is named by TARGET_NAME.
# Xcode names the root package (DenKit, DenLibraryClient) after the checkout's directory and passes it as -package-name,
# which is in the cache key too, so that one package is renamed to den in every worktree; other packages keep theirs.
WORKTREE_PACKAGE := $(shell printf '%s' '$(notdir $(CURDIR))' | tr -c 'A-Za-z0-9_' '_')
COMPILE_CACHE ?= COMPILATION_CACHE_ENABLE_CACHING=YES \
	DEN_PACKAGE_NAME_$(WORKTREE_PACKAGE)=den \
	'SWIFT_PACKAGE_NAME=$$(DEN_PACKAGE_NAME_$$(inherited):default=$$(inherited))' \
	'DEN_TARGET_PREFIX_MAPPING=$$(DEN_PREFIX_MAPPING_$$(TARGET_NAME):default=YES)' \
	'SWIFT_ENABLE_PREFIX_MAPPING=$$(DEN_PREFIX_MAPPING:default=$$(DEN_TARGET_PREFIX_MAPPING))' \
	SWIFT_OTHER_PREFIX_MAPPINGS=$(CURDIR)=/^worktree \
	'CLANG_ENABLE_PREFIX_MAPPING=$$(DEN_PREFIX_MAPPING:default=$$(DEN_TARGET_PREFIX_MAPPING))' \
	CLANG_OTHER_PREFIX_MAPPINGS=$(CURDIR)=/^worktree
DERIVED_DATA ?= $(HOME)/.cache/den/DerivedData/$(PINS_HASH)
DD ?= $(DERIVED_DATA)/dd
RESULTS ?= .build/results
XCB = scripts/xcodebuild-shared.sh
# The Den schemes turn "Gather coverage" on for their test action, and xcodebuild applies that to a plain `build` too:
# a Release device build then links __llvm_prf_* / __LLVM_COV sections (~7 MB) and pays for the counters at run time.
# Every build that is not a test run passes these, so only `test` runs are instrumented. (`-enableCodeCoverage NO` is
# rejected outside `test`, hence the build settings the scheme's flag would set.)
NO_COVERAGE = CLANG_COVERAGE_MAPPING=NO CLANG_COVERAGE_MAPPING_LINKER_ARGS=NO

.PHONY: packages verify verify-full verify-fast check-app check-app-release check-app-paid-release check-device-release check-ios-app check-ios-app-release check-ios-app-paid-release check-ios-device-release check-ios-tests check-ios-ui-tests-ipad release-preflight release-local cheap lint no-stubs settings-lint a11y-lint test-scripts test-denkit test-denkit-full test-denkit-cov test-deploy test-ios test-ui test-ui-smoke perf-ui coverage-gate secrets logs bootstrap clean clean-build clean-build-cache prune-build-cache clean-worktrees sims-prune tv tv-build tv-ipa tv-secrets tv-renew phone phone-build phone-install phone-trace phone-paid phone-launch phone-renew ipad ipad-renew tv-devices icon conformance

# The cheap, independent checks bundled so they overlap the long UI track.
# verify needs coverage (for the gate); the dev lane uses plain `swift test` (~2× faster).
cheap: secrets no-stubs settings-lint a11y-lint lint test-scripts test-denkit-cov

no-stubs: ## Anti-stub gate — fails if hollow markers remain in shipped code (audit-remediation)
	@scripts/no-stubs.sh

settings-lint: ## SETTINGS-01 invariants — no raw Picker / bare inputs in Settings screens
	@scripts/check-settings.sh
	@node scripts/check-localizations.mjs

a11y-lint: ## CC-18 accessibility gate — static invariants (the behavioural half is device-only)
	@scripts/check-a11y.sh

# verify runs the UI smoke set; verify-full runs every UI test and is the only one that gates app/view coverage,
# which a dozen tests cannot reach. DenKit coverage is gated by both.
verify: UI_TRACK = test-ui-smoke
verify: APP_COVERAGE = 0
verify-full: UI_TRACK = test-ui
verify-full: APP_COVERAGE = 1
verify verify-full: ## Local gate (verify: UI smoke set · verify-full: all UI tests + the app coverage gate)
	@set -e; start=$$(date +%s); \
	stage() { s=$$(date +%s); $(MAKE) --no-print-directory "$$@" && rc=0 || rc=$$?; \
		echo "⏱ $@ › $$*: $$(( $$(date +%s) - s ))s"; return $$rc; }; \
	stage cheap & cheap_pid=$$!; \
	stage $(UI_TRACK) & ui_pid=$$!; \
	fail=0; wait $$cheap_pid || fail=1; wait $$ui_pid || fail=1; \
	[ $$fail -eq 0 ] || { echo "❌ make $@: a check failed (see log above)"; exit 1; }; \
	stage check-ios-app; \
	stage coverage-gate APP_COVERAGE=$(APP_COVERAGE); \
	echo "✅ make $@: all checks passed in $$(( $$(date +%s) - start ))s"

verify-fast: secrets no-stubs settings-lint a11y-lint lint test-scripts test-denkit ## Dev lane: everything except the slow UI tests
	@echo "✅ make verify-fast: DenKit green (App/Den NOT compiled — run 'make check-app'; UI tests need 'make verify')"

# xcodebuild takes no lock on a package directory: two cold resolutions into one both fail, each tripping over the
# other's half-made clones. So the pins are resolved here, once per directory and under a lock, and every build
# after that only reads the checkout (SPM's flags above). A pin change gets a new directory; to resolve one again,
# delete its .resolved stamp. The resolution's own derived data stays in the worktree, out of the shared trees.
packages:
	@mkdir -p $(dir $(SOURCE_PACKAGES)) $(DERIVED_DATA) $(RESULTS)
	@/usr/bin/lockf $(SOURCE_PACKAGES).lock /bin/sh -c '[ -f $(SOURCE_PACKAGES).resolved ] || { \
		xcodebuild -resolvePackageDependencies -project App/Den.xcodeproj -scheme Den \
			-clonedSourcePackagesDirPath $(SOURCE_PACKAGES) -derivedDataPath .build/dd-resolve -quiet && \
		touch $(SOURCE_PACKAGES).resolved; }'

# verify-fast runs `swift test`, which compiles DenKit and nothing else — an error in App/Den only
# surfaces under `verify`, ten minutes later, behind the UI suite. This compiles the app target and
# stops: the same errors, in a fraction of the time, with no simulator involved.
check-app: packages ## Compile the app target only — the gap verify-fast leaves, without the UI tests
	$(XCB) $(DD) build -project App/Den.xcodeproj -scheme Den \
		-destination '$(TVOS_DESTINATION)' $(SPM) -quiet
	@echo "✅ make check-app: App/Den compiles"

check-app-release: packages ## Compile the tvOS app using release optimization and configuration
	$(XCB) $(DERIVED_DATA)/dd-release-tv build -project App/Den.xcodeproj -scheme Den -configuration Release \
		-destination '$(TVOS_DESTINATION)' $(SPM) \
		ARCHS=arm64 ONLY_ACTIVE_ARCH=YES $(NO_COVERAGE) -quiet
	@echo "✅ make check-app-release: App/Den release configuration compiles"

check-app-paid-release: packages ## Compile the paid/physical-TV target with the same shared client dependencies
	$(XCB) $(DERIVED_DATA)/dd-release-tv-paid build -project App/Den.xcodeproj -scheme DenPaid -configuration Release \
		-destination 'generic/platform=tvOS Simulator' $(SPM) \
		ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO $(NO_COVERAGE) -quiet
	@echo "✅ make check-app-paid-release: App/DenPaid release configuration compiles"

check-device-release: packages ## Link the checked-in tvOS device slices without signing or installing
	$(XCB) $(DERIVED_DATA)/dd-release-tv-device build -project App/Den.xcodeproj -scheme Den -configuration Release \
		-destination 'generic/platform=tvOS' $(SPM) \
		CODE_SIGNING_ALLOWED=NO $(NO_COVERAGE) -quiet
	$(XCB) $(DERIVED_DATA)/dd-release-tv-paid-device build -project App/Den.xcodeproj -scheme DenPaid -configuration Release \
		-destination 'generic/platform=tvOS' $(SPM) \
		CODE_SIGNING_ALLOWED=NO $(NO_COVERAGE) -quiet
	@echo "✅ make check-device-release: App/Den and App/DenPaid device release configurations compile"

check-ios-app: packages ## Compile the native iPhone/iPad shell without requiring a booted simulator
	$(XCB) $(DERIVED_DATA)/dd-ios-app build -project App/Den.xcodeproj -scheme DenMobile \
		-destination 'generic/platform=iOS Simulator' $(SPM) -quiet
	@echo "✅ make check-ios-app: App/DenMobile compiles"

check-ios-app-release: packages ## Compile the native iPhone/iPad app using release optimization and configuration
	$(XCB) $(DERIVED_DATA)/dd-release-ios build -project App/Den.xcodeproj -scheme DenMobile -configuration Release \
		-destination 'generic/platform=iOS Simulator' $(SPM) \
		ARCHS=arm64 ONLY_ACTIVE_ARCH=YES $(NO_COVERAGE) -quiet
	@echo "✅ make check-ios-app-release: App/DenMobile release configuration compiles"

check-ios-app-paid-release: packages ## Compile the opt-in iOS target with widgets, Share extension, App Groups and SharePlay
	$(XCB) $(DERIVED_DATA)/dd-release-ios-paid build -project App/Den.xcodeproj -scheme DenMobilePaid -configuration Release \
		-destination 'generic/platform=iOS Simulator' $(SPM) \
		ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO $(NO_COVERAGE) -quiet
	@echo "✅ make check-ios-app-paid-release: App/DenMobilePaid release configuration compiles"

check-ios-device-release: packages ## Link the checked-in iOS device slices without signing or installing
	$(XCB) $(DERIVED_DATA)/dd-release-ios-device build -project App/Den.xcodeproj -scheme DenMobile -configuration Release \
		-destination 'generic/platform=iOS' $(SPM) \
		CODE_SIGNING_ALLOWED=NO $(NO_COVERAGE) -quiet
	@echo "✅ make check-ios-device-release: App/DenMobile device release configuration compiles"

IOS_TEST_ONLY ?=
IOS_TEST_FILTER = $(if $(strip $(IOS_TEST_ONLY)),-only-testing:$(IOS_TEST_ONLY),)

check-ios-tests: packages ## Run DenMobile tests; set IOS_TEST_ONLY=Target/Suite/test for one deterministic test
	@destination='$(IOS_TEST_DESTINATION)'; \
	if [ -z "$$destination" ]; then destination="$${DEN_RELEASE_IOS_DESTINATION:-}"; fi; \
	if [ -z "$$destination" ]; then destination="$$(scripts/ios-test-destination.sh)"; fi; \
	echo "DenMobile test destination: $$destination"; \
	$(XCB) $(DERIVED_DATA)/dd-ios-tests test -project App/Den.xcodeproj -scheme DenMobile \
		-destination "$$destination" $(SPM) \
		$(IOS_TEST_FILTER) -parallel-testing-enabled NO

check-ios-ui-tests-ipad: packages ## Run the deterministic DenMobile UI smoke matrix on an iPad simulator
	@destination='$(IPAD_UI_TEST_DESTINATION)'; \
	if [ -z "$$destination" ]; then destination="$${DEN_RELEASE_IPAD_DESTINATION:-}"; fi; \
	if [ -z "$$destination" ]; then destination="$$(scripts/ios-test-destination.sh ipad)"; fi; \
	echo "DenMobile iPad UI-test destination: $$destination"; \
	$(XCB) $(DERIVED_DATA)/dd-ios-ui-ipad test -project App/Den.xcodeproj -scheme DenMobile \
		-destination "$$destination" $(SPM) \
		-only-testing:DenMobileUITests -parallel-testing-enabled NO \
		-enableCodeCoverage NO

release-preflight: ## Check four-repo cleanliness, pins, bindings, and vectors without building
	@scripts/release-local.sh --preflight

release-local: ## Full four-repo private release gate; never publishes or deploys
	@scripts/release-local.sh

secrets: ## Secret-hygiene guard
	@scripts/check-secrets.sh

lint: ## Pinned SwiftLint (strict); downloads the checksummed release into .build on first use.
	@scripts/swiftlint.sh

test-scripts: ## Focused regressions for repository validation and test wrappers
	@node --test scripts/tests/*.test.mjs

test-denkit: ## Fast DenKit units for development; performance, durability and real-player suites run in the full lanes
	scripts/test-denkit.sh --scratch-path $(SWIFT_DEV_SCRATCH) \
		--skip AVPlayerIntegration \
		--skip 'LibrarySyncCostTests|ProfileKeyResetBackendTests|EpisodeLibraryModelBenchmarkTests' \
		--skip 'LibraryModelOffMainTests/benchmark|LibraryLogTests/test_largeLibraryRoundTrips' \
		--skip 'PerfTests/test_watchdog_reportsAStall|RedactorTests/benchmark_redact'

test-denkit-full: ## Complete uninstrumented DenKit suite, including performance and integration tests
	swift test --scratch-path $(SWIFT_DEV_SCRATCH)

test-denkit-cov: ## DenKit with coverage instrumentation, incl. integration (for the gate)
	swift test --scratch-path $(SWIFT_COV_SCRATCH) --enable-code-coverage

test-deploy: ## Deployment and spec-tool contract tests (skips Caddy validation locally when Caddy is absent)
	bash scripts/test-deploy.sh

test-ios: ## Opt-in iOS gate: DenKit + vendored DenCore contracts on an available iPhone simulator
	@scripts/test-ios.sh

test-ui: packages ## Snapshot + XCUITest on the tvOS simulator
	# Pre-boot the sim (idempotent no-op if already booted) so its cold boot overlaps the
	# build instead of stalling the first test. Parallel (sim-clone) testing was measured
	# SLOWER here — clone/boot overhead on one machine outweighs the gain.
	@xcrun simctl bootstatus "$(DEVICE)" -b >/dev/null 2>&1 || true
	# A fixed result bundle, so the coverage gate reads this run's — not a partial run someone else started.
	@rm -rf $(RESULTS)/verify.xcresult
	$(XCB) $(DD) test -project App/Den.xcodeproj -scheme Den \
		-destination '$(TVOS_DESTINATION)' $(SPM) DEN_PREFIX_MAPPING_Den=NO \
		-resultBundlePath $(RESULTS)/verify.xcresult \
		-skip-testing:DenUITests/RenderingPerfUITests \
		-parallel-testing-enabled NO

perf-ui: packages ## Rendering benchmarks on the tvOS simulator — one `render-perf:` line per screen; budgets warn, never fail
	@xcrun simctl bootstatus "$(DEVICE)" -b >/dev/null 2>&1 || true
	@rm -rf $(RESULTS)/perf-ui.xcresult
	@start=$$(date '+%Y-%m-%d %H:%M:%S'); \
	$(XCB) $(DD) test -project App/Den.xcodeproj -scheme Den \
		-destination '$(TVOS_DESTINATION)' $(SPM) \
		-resultBundlePath $(RESULTS)/perf-ui.xcresult \
		-only-testing:DenUITests/RenderingPerfUITests -parallel-testing-enabled NO \
		> $(RESULTS)/perf-ui.log 2>&1; status=$$?; \
	xcrun simctl spawn "$(DEVICE)" log show --info --style compact --start "$$start" \
		--predicate 'subsystem == "den" AND category == "perf"' > $(RESULTS)/perf-ui-app.log 2>&1; \
	grep -E "error:|Executed [0-9]+ tests?" $(RESULTS)/perf-ui.log | tail -n 3; \
	scripts/perf-ui-summary.sh $(RESULTS)/perf-ui-app.log $(RESULTS)/perf-ui.log; \
	echo "logs: $(RESULTS)/perf-ui.log (XCTest), $(RESULTS)/perf-ui-app.log (app)"; exit $$status

# One test per surface a change most often breaks: launch + the tab shell, first launch with no server, Home, a
# browse tab, poster → Detail, Search typing, Settings in and back out, the Kid PIN gate, the player, Sources, and
# Menu's two-stage floor.
UI_SMOKE = \
	ShellUITests/test_shell_navigatesAllTabs \
	ScreenUITests/test_firstRun_noServerAsksForServer \
	ShellUITests/test_shell_posterOpensDetail \
	ShellUITests/test_shell_menuOnNonHomeTabReturnsToHome \
	ShellUITests/test_kidExitAutoSubmitsOnFourthPINDigit \
	ScreenUITests/test_home_rendersRows \
	ScreenUITests/test_browse_moviesGrid \
	ScreenUITests/test_search_typingAWordShowsResults \
	ScreenUITests/test_player_rendersAndTransport \
	ScreenUITests/test_sources_listsRankedCandidates \
	SettingsFocusUITests/test_enterSubScreenAndMenuReturnsToRoot

test-ui-smoke: packages ## DenLogicTests + the UI smoke set on the tvOS simulator (no coverage instrumentation)
	@xcrun simctl bootstatus "$(DEVICE)" -b >/dev/null 2>&1 || true
	@rm -rf $(RESULTS)/smoke.xcresult
	# Built without coverage instrumentation: the smoke set measures none (see coverage-gate).
	$(XCB) $(DD) test -project App/Den.xcodeproj -scheme Den \
		-destination '$(TVOS_DESTINATION)' $(SPM) \
		-resultBundlePath $(RESULTS)/smoke.xcresult -enableCodeCoverage NO \
		-only-testing:DenLogicTests $(addprefix -only-testing:DenUITests/,$(UI_SMOKE)) \
		-parallel-testing-enabled NO

APP_COVERAGE ?= 1
coverage-gate: ## Enforce coverage thresholds (90/90/60) — fails the build below them; APP_COVERAGE=0 gates DenKit only
	@APP_COVERAGE=$(APP_COVERAGE) scripts/coverage-gate.sh

icon: ## Redraw the app icon layers + top-shelf art from the mark's geometry spec
	@swift scripts/gen-icon.swift

logs: ## Stream the running app's logs from the simulator (Ctrl-C to stop)
	xcrun simctl spawn $(DEVICE) log stream --level debug --style compact \
		--predicate 'subsystem == "den"'

# --- Physical Apple TV (free personal-team signing; profile expires after 7 days) -----------
# ONE-TIME setup in Xcode (needs your Apple ID password — cannot be scripted):
#   1. Xcode ▸ Settings (⌘,) ▸ Accounts ▸ + ▸ Apple ID — sign in.
#   2. cp App/Config/Signing.example.xcconfig App/Config/Signing.xcconfig (gitignored) and set
#      DEN_DEVELOPMENT_TEAM to your team id and DEN_BUNDLE_IDENTIFIER to an id of your own
#      (e.g. com.example.den.<you>). Add the paired devices' identifiers from `make tv-devices`
#      there too (DEN_TV_DEVICE, DEN_PHONE_DEVICE, DEN_IPAD_DEVICE), or pass TV_DEVICE= etc.
#   3. Build the Den scheme once from Xcode for the TV: that creates the 7-day profile AND
#      registers the paired TV.
# Then `make tv` builds + installs + launches from the CLI. xcodebuild cannot renew the 7-day profile
# itself (it does not see the Xcode account), so `make tv-renew` has Xcode build for the TV, which
# renews it without installing; `make phone-renew` does the same for the iPhone.
SIGNING_XCCONFIG = App/Config/Signing.xcconfig
# One `KEY = value` from the local Signing.xcconfig (linked into a worktree by `make tv-secrets`), else empty.
signing_setting = $(strip $(shell sed -n 's/^[[:space:]]*$(1)[[:space:]]*=[[:space:]]*//p' $(SIGNING_XCCONFIG) 2>/dev/null | tail -n 1))
# Device identifiers: the environment or the command line first, then Signing.xcconfig. Never a default.
TV_DEVICE ?= $(call signing_setting,DEN_TV_DEVICE)
PHONE_DEVICE ?= $(call signing_setting,DEN_PHONE_DEVICE)
IPAD_DEVICE  ?= $(call signing_setting,DEN_IPAD_DEVICE)
# Fails a device recipe with a clear message when its identifier is unset: $(call require_device,TV_DEVICE,DEN_TV_DEVICE)
require_device = @test -n "$($(1))" || { echo "error: $(1) is not set. Find the device with 'make tv-devices', then set $(2) in $(SIGNING_XCCONFIG) or pass $(1)=<identifier>." >&2; exit 1; }
TV_DD     ?= $(DERIVED_DATA)/dd-tv
# Release: the TV is where Den is watched, and a Debug build runs unoptimised Swift. Device logs and
# performance reports work in both; `make tv TV_CONFIG=Debug` for a debugger or `--preview-kid`.
TV_CONFIG ?= Release
TV_APP     = $(TV_DD)/Build/Products/$(TV_CONFIG)-appletvos/Den.app
# Launch arguments, for bisecting a fault by taking one feature out of the path at a time. The app
# reads them at startup: --no-seek-previews, --no-binge, --no-external-subtitles, --no-progress-record.
TV_ARGS   ?=
PHONE_DD    ?= $(DERIVED_DATA)/dd-phone-personal
PHONE_PAID_DD ?= $(DERIVED_DATA)/dd-phone-paid
PHONE_CONFIG ?= Release
PHONE_APP     = $(PHONE_DD)/Build/Products/$(PHONE_CONFIG)-iphoneos/Den.app
PHONE_PAID_APP = $(PHONE_PAID_DD)/Build/Products/$(PHONE_CONFIG)-iphoneos/Den.app
PHONE_TRACE_SECONDS ?= 300
PHONE_TRACE_DIR ?= /tmp/den-phone-trace-$$(date +%Y%m%d-%H%M%S)

tv-secrets: ## Reuse the primary checkout's private build settings from a Git worktree
	@scripts/ensure-tv-secrets.sh

# xcodebuild here cannot see the Apple account ("No Accounts"), so the device builds first have Xcode.app
# renew the 7-day profile when it is missing or nearly expired; see scripts/renew-signing.sh.
tv-build: tv-secrets packages ## Build + sign exactly what `make tv` installs, without touching the TV (run it ahead, then `make tv` only installs)
	$(call require_device,TV_DEVICE,DEN_TV_DEVICE)
	@DEN_RENEW_CONFIGURATION=$(TV_CONFIG) DEN_RENEW_DEVICE_ID=$(TV_DEVICE) DEN_RENEW_SOURCE_PACKAGES=$(SOURCE_PACKAGES) scripts/renew-signing.sh Den appletvos if-needed
	$(XCB) $(TV_DD) -project App/Den.xcodeproj -scheme Den -configuration $(TV_CONFIG) \
		-destination 'generic/platform=tvOS' $(SPM) \
		$(NO_COVERAGE) -allowProvisioningUpdates build

tv: tv-build ## Build + install + launch on the paired physical Apple TV (free 7-day signing; see one-time setup above)
	xcrun devicectl device install app --device $(TV_DEVICE) "$(TV_APP)"
	bundle_id=$$(scripts/app-bundle-identifier.sh "$(TV_APP)"); xcrun devicectl device process launch --terminate-existing --device $(TV_DEVICE) "$$bundle_id" $(TV_ARGS)

# The app carries this checkout's private build settings, so the .ipa is for your own atvloadly only: never publish it.
tv-ipa: tv-build ## Package exactly what `make tv` installs as .build/Den.ipa, for atvloadly to install and keep signed
	rm -rf .build/ipa .build/Den.ipa
	mkdir -p .build/ipa/Payload
	ditto "$(TV_APP)" .build/ipa/Payload/Den.app
	ditto -c -k --norsrc --keepParent .build/ipa/Payload .build/Den.ipa
	rm -rf .build/ipa
	@echo "✅ make tv-ipa: $(CURDIR)/.build/Den.ipa"

tv-paid: tv-secrets packages ## Build + install + launch with Top Shelf, App Groups and SharePlay (paid Apple Developer account)
	$(call require_device,TV_DEVICE,DEN_TV_DEVICE)
	$(XCB) $(TV_DD) -project App/Den.xcodeproj -scheme DenPaid -configuration $(TV_CONFIG) \
		-destination 'generic/platform=tvOS' $(SPM) \
		$(NO_COVERAGE) -allowProvisioningUpdates build
	xcrun devicectl device install app --device $(TV_DEVICE) "$(TV_APP)"
	bundle_id=$$(scripts/app-bundle-identifier.sh "$(TV_APP)"); xcrun devicectl device process launch --terminate-existing --device $(TV_DEVICE) "$$bundle_id" $(TV_ARGS)

tv-launch: tv-secrets ## Relaunch what is already installed, no rebuild — e.g. make tv-launch TV_ARGS="--no-binge"
	$(call require_device,TV_DEVICE,DEN_TV_DEVICE)
	bundle_id=$$(scripts/app-bundle-identifier.sh "$(TV_APP)"); xcrun devicectl device process launch --terminate-existing --device $(TV_DEVICE) "$$bundle_id" $(TV_ARGS)

tv-renew: tv-secrets packages ## Renew the TV's 7-day signing profile through Xcode (builds, installs nothing)
	$(call require_device,TV_DEVICE,DEN_TV_DEVICE)
	@DEN_RENEW_CONFIGURATION=$(TV_CONFIG) DEN_RENEW_DEVICE_ID=$(TV_DEVICE) DEN_RENEW_SOURCE_PACKAGES=$(SOURCE_PACKAGES) scripts/renew-signing.sh Den appletvos

phone-build: tv-secrets packages ## Build the personal-team iPhone/iPad app with the entitlement-free Live Activity
	$(call require_device,PHONE_DEVICE,DEN_PHONE_DEVICE)
	@DEN_RENEW_CONFIGURATION=$(PHONE_CONFIG) DEN_RENEW_DEVICE_ID=$(PHONE_DEVICE) DEN_RENEW_SOURCE_PACKAGES=$(SOURCE_PACKAGES) scripts/renew-signing.sh DenMobile iphoneos if-needed
	$(XCB) $(PHONE_DD) -project App/Den.xcodeproj -scheme DenMobile -configuration $(PHONE_CONFIG) \
		-destination 'platform=iOS,id=$(PHONE_DEVICE)' $(SPM) \
		$(NO_COVERAGE) -allowProvisioningUpdates -allowProvisioningDeviceRegistration build

phone-install: phone-build ## Build and install without launching (the trace recorder can then perform the only launch)
	xcrun devicectl device install app --device $(PHONE_DEVICE) "$(PHONE_APP)"

phone: phone-install ## Build, install and launch the personal-team iPhone/iPad app
	bundle_id=$$(scripts/app-bundle-identifier.sh "$(PHONE_APP)"); xcrun devicectl device process launch --terminate-existing --device $(PHONE_DEVICE) "$$bundle_id"

phone-trace: phone-install ## Build + install, then capture one cold launch; override PHONE_TRACE_SECONDS/PHONE_TRACE_DIR as needed
	DEN_PHONE_UDID=$(PHONE_DEVICE) DEN_PHONE_BUNDLE_ID=$$(scripts/app-bundle-identifier.sh "$(PHONE_APP)") scripts/trace-phone-performance.sh record-launch $(PHONE_TRACE_SECONDS) "$(PHONE_TRACE_DIR)"

phone-paid: tv-secrets packages ## Opt in to widgets, Share extension, App Groups and SharePlay (paid Developer account)
	$(call require_device,PHONE_DEVICE,DEN_PHONE_DEVICE)
	$(XCB) $(PHONE_PAID_DD) -project App/Den.xcodeproj -scheme DenMobilePaid -configuration $(PHONE_CONFIG) \
		-destination 'platform=iOS,id=$(PHONE_DEVICE)' $(SPM) \
		$(NO_COVERAGE) -allowProvisioningUpdates build
	xcrun devicectl device install app --device $(PHONE_DEVICE) "$(PHONE_PAID_APP)"
	bundle_id=$$(scripts/app-bundle-identifier.sh "$(PHONE_PAID_APP)"); xcrun devicectl device process launch --terminate-existing --device $(PHONE_DEVICE) "$$bundle_id"

phone-launch: tv-secrets ## Relaunch the already-installed iPhone app without rebuilding
	$(call require_device,PHONE_DEVICE,DEN_PHONE_DEVICE)
	bundle_id=$$(scripts/app-bundle-identifier.sh "$(PHONE_APP)"); xcrun devicectl device process launch --terminate-existing --device $(PHONE_DEVICE) "$$bundle_id"

phone-renew: tv-secrets packages ## Renew the iPhone's 7-day signing profile through Xcode (builds, installs nothing)
	$(call require_device,PHONE_DEVICE,DEN_PHONE_DEVICE)
	@DEN_RENEW_CONFIGURATION=$(PHONE_CONFIG) DEN_RENEW_DEVICE_ID=$(PHONE_DEVICE) DEN_RENEW_SOURCE_PACKAGES=$(SOURCE_PACKAGES) scripts/renew-signing.sh DenMobile iphoneos

ipad: tv-secrets ## `make phone` for the iPad
	$(call require_device,IPAD_DEVICE,DEN_IPAD_DEVICE)
	@$(MAKE) phone PHONE_DEVICE=$(IPAD_DEVICE)

ipad-renew: tv-secrets ## `make phone-renew` for the iPad
	$(call require_device,IPAD_DEVICE,DEN_IPAD_DEVICE)
	@$(MAKE) phone-renew PHONE_DEVICE=$(IPAD_DEVICE)

tv-devices: ## List paired devices (find your Apple TV's identifier for TV_DEVICE)
	xcrun devicectl list devices

bootstrap: ## One-time setup: tvOS runtime + DenTV sim + den-spec (the wire formats DenKit tests against)
	xcodebuild -downloadPlatform tvOS
	# Must match the app target's deployment target (tvOS 27.0) or `test-ui` finds no destination
	# and xcodebuild fails before running a test.
	-xcrun simctl create "$(DEVICE)" \
		com.apple.CoreSimulator.SimDeviceType.Apple-TV-4K-3rd-generation-4K \
		com.apple.CoreSimulator.SimRuntime.tvOS-27-0
	git submodule update --init

clean clean-build: ## Delete this worktree's .build (SwiftPM scratch, test results); the shared derived data and packages stay
	rm -rf .build

clean-build-cache: ## Delete this pin set's shared derived data (every kind, all worktrees); the next build is cold
	rm -rf $(DERIVED_DATA)

prune-build-cache: ## Delete shared derived data + package checkouts of pin sets no worktree uses (DRY_RUN=1 to preview)
	@scripts/prune-build-cache.sh

clean-worktrees: ## Remove clean worktrees whose branch has landed on the default branch (DRY_RUN=1 to preview)
	@scripts/clean-worktrees.sh

sims-prune: ## Delete every simulator but DenTV and KEEP_SIMS — a dry run unless CONFIRM=1
	@scripts/sims-prune.sh

# Opt-in, NOT part of verify: needs ffmpeg and a macOS build of AetherEngine (~5 min cold).
# Exit 0 pass · 1 engine regression · 3 infra / a fault that never fired. See scripts/conformance/README.md.
conformance: ## Stream-host fault conformance: replay 429/drop/silence/400/403/no-Range shapes against AetherEngine
	@scripts/conformance/run.sh $(CASES)
