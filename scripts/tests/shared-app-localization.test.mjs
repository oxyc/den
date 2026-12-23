import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { test } from 'node:test';

const read = (path) => readFileSync(new URL(path, import.meta.url), 'utf8');

test('shared runtime localization belongs to every native Apple app target', () => {
  const project = read('../../App/Den.xcodeproj/project.pbxproj');
  const targetBlocks = project.split('isa = PBXNativeTarget;').slice(1);
  for (const name of ['Den', 'DenPaid', 'DenMobile', 'DenMobilePaid']) {
    const block = targetBlocks.find((candidate) => candidate.includes(`name = ${name};`));
    assert.ok(block, `missing ${name} target`);
    assert.match(block, /400000000000000000000001 \/\* Shared \*\//, `${name} must compile Shared`);
  }

  const shared = read('../../App/Shared/AppLocalization.swift');
  const playerSources = read('../../App/Den/Player/PlayerModel+Sources.swift');
  assert.doesNotMatch(shared, /enum DebridLocalization/);
  assert.match(playerSources, /failure\.displayText/);
  assert.match(playerSources, /representation\.healthNotices\.joined/);
  assert.doesNotMatch(read('../../App/Den/Player/PlayerView.swift'), /DebridLocalization\.refusal/);
  assert.doesNotMatch(read('../../App/DenMobile/Support/MobileLocalization.swift'), /func debrid(?:Health|Refusal)/);
});

test('mobile library compatibility gate owns truthful recovery and VoiceOver arrival', () => {
  const root = read('../../App/DenMobile/MobileRootView.swift');
  const catalog = JSON.parse(read('../../App/Shared/Localizable.xcstrings')).strings;

  assert.match(root, /MobileLibraryUpdateRequiredView \{ state\.continueLocally\(\) \}/,
    'the terminal gate must offer the supported local-library escape without retrying the refusing build');
  assert.match(root, /accessibilityFocused\(\$headingFocused\)/,
    'VoiceOver focus must move into the exclusive compatibility surface');
  assert.match(root, /AccessibilityNotification\.Announcement\(presentation\.announcement\)\.post\(\)/,
    'the selected-language terminal reason must be announced on arrival');
  assert.match(root, /mobile_library_update_use_local/);
  const hint = 'Opens this device’s separate library. The linked household and its queued edits stay unchanged.';
  assert.equal(catalog[hint].localizations.es.stringUnit.value,
    'Abre la biblioteca independiente de este dispositivo. El hogar vinculado y sus cambios en cola permanecen sin cambios.');
  assert.equal(catalog[hint].localizations.sv.stringUnit.value,
    'Öppnar enhetens separata bibliotek. Det länkade hushållet och dess köade ändringar lämnas oförändrade.');
});

test('error causes have one shared, localized owner that both Apple clients use', () => {
  const owner = read('../../App/Shared/DenErrorCopy.swift');
  const adapter = read('../../App/Den/Support/DenErrorCopy+ProfileLocale.swift');
  const mobileSources = read('../../App/DenMobile/Playback/MobilePlaybackSources.swift');
  const catalog = JSON.parse(read('../../App/Shared/Localizable.xcstrings')).strings;

  assert.equal(existsSync(new URL('../../App/Den/Support/DenErrorCopy.swift', import.meta.url)), false,
    'the tvOS-only English literals must not come back');
  assert.match(owner, /enum DenErrorCause/);
  assert.match(owner, /func message\(for error: any Error, locale: Locale\)/);
  assert.match(adapter, /UserPreferences\.effectiveInterfaceLanguage\(\)/,
    'tvOS models without an environment must read the active profile language');
  assert.doesNotMatch(adapter, /"[A-Z][^"]*\./, 'the tvOS adapter must not carry copy of its own');
  assert.match(mobileSources, /DenErrorCopy\.cause\(of: error\)/,
    'the iPhone must derive its causes from the shared taxonomy');
  assert.doesNotMatch(mobileSources, /No internet connection\. Check your connection/,
    'the iPhone must not keep its own offline wording');

  const shared = read('../../App/Shared/AppLocalization.swift');
  const mobileLocalization = read('../../App/DenMobile/Support/MobileLocalization.swift');
  for (const helper of ['profileName', 'posterCaption', 'seasons', 'episodes']) {
    assert.match(shared, new RegExp(`static func ${helper}\\(`), `AppLocalization must own ${helper}`);
    assert.doesNotMatch(mobileLocalization, new RegExp(`static func ${helper}\\(`),
      `MobileLocalization must not keep its own ${helper}`);
  }
  assert.match(mobileLocalization, /AppLocalization\.seasons\(count/, 'the series size counts are worded by the shared owner');
  assert.doesNotMatch(shared, /Int\(words\[0\]\)/, 'counts are formatted from numbers, never parsed from English');
  assert.match(read('../../App/Den/Profiles/ProfileSwitcherView.swift'), /AppLocalization\.profileName\(/,
    'tvOS must use the shared profile-name helper');

  const literals = [...owner.matchAll(/AppLocalization\.(?:string|format)\(\s*"((?:[^"\\]|\\.)*)"/g)].map((m) => m[1]);
  assert.ok(literals.length >= 43, `expected every cause to be a catalog key, found ${literals.length}`);
  for (const key of literals) {
    for (const language of ['es', 'sv']) {
      assert.equal(catalog[key]?.localizations?.[language]?.stringUnit?.state, 'translated',
        `${language} error copy must be translated: ${key}`);
    }
    assert.doesNotMatch(key, /https?:\/\//, `error copy must not carry a URL: ${key}`);
  }
});

test('local-mobile add-ons keep manifest health semantic and recovery localized', () => {
  const store = read('../../App/DenMobile/Playback/MobileLocalAddonStore.swift');
  const bridge = read('../../App/DenMobile/Playback/MobilePlaybackSources.swift');
  const state = read('../../App/DenMobile/Application/MobileAppState.swift');
  const view = read('../../App/DenMobile/Settings/MobileLocalAddonsView.swift');
  const handoff = read('../../App/DenMobile/Settings/LocalAddonManagementHandoff.swift');
  const registry = read('../../Sources/DenKit/Addons/AddonRegistry.swift');
  const client = read('../../Sources/DenKit/Addons/AddonClient.swift');
  const catalog = JSON.parse(read('../../App/Shared/Localizable.xcstrings')).strings;

  assert.match(store, /let health = await inspect\(url\)[\s\S]*await isCurrent\(\)[\s\S]*read\(\) == held/,
    'install must validate before committing and fence the exact held store/current authority');
  assert.match(store, /case \.retired: return \.retired/,
    'a positive retired identity must never become an installed row');
  assert.match(bridge, /registry\.health\(for: manifestURL\)/,
    'Settings must reuse the playback registry rather than create another manifest client');
  assert.match(state, /authority == playbackSourceAuthority/,
    'local-to-paired replacement must retire a held settings result');
  assert.match(state, /localAddonStore\.rollback\(receipt\)/,
    'post-persistence authority replacement must conditionally roll back the exact receipt');
  assert.match(store, /secure\.replace\(before, replacing: after, for: \.mobileLocalAddonManifestURLs\)/,
    'rollback must atomically refuse to overwrite a newer local add-on decision');
  assert.match(view, /LocalAddonManagementHandoff\.url/);
  assert.match(view, /mobile_retry_local_addon_health/);
  assert.match(view, /reload\(refresh: true\)/,
    'the visible retry must bypass the short provider negative cache');
  assert.match(view, /case \.removalFailed: "Den couldn’t remove that saved add-on\. Try again\."/,
    'a refused Keychain removal must remain visible and retryable');
  assert.match(view, /case \.rollbackFailed:/,
    'failed authority compensation must not masquerade as ordinary supersession');
  assert.match(handoff, /static let section = "connections"[\s\S]*DenWeb\.settings\(section\)/,
    'the handoff opens Den Web\'s add-on settings on the build\'s own web origin');
  assert.doesNotMatch(handoff, /manifest\.json|config/i,
    'the public handoff must not carry or synthesize a credential-bearing manifest');
  assert.doesNotMatch(registry, /manifest FAILED[^\n]*absoluteString/,
    'manifest diagnostics must not log a credential-bearing path');
  assert.match(client, /guard let host = url\.host, !host\.isEmpty else \{ return false \}/,
    'hostless HTTPS paths must be rejected before inspection');
  assert.doesNotMatch(client, /address:[^\n]*absoluteString/,
    'the diagnostic address must never fall back to a credential path');
  assert.match(registry, /catch is CancellationError[\s\S]*return \.failed\(\.transport\("cancelled"\)\)/,
    'retired Settings work must not poison the provider negative cache');

  const keys = [
    'Den couldn’t check that manifest. Check the connection and try again.',
    'Den couldn’t check this saved manifest.',
    'Den couldn’t remove that saved add-on. Try again.',
    'Open add-on settings on the web',
    'Saved add-ons',
    'This Den add-on is no longer supported.',
    'This Den add-on is no longer supported. Add a current Den Hearth manifest instead.',
    'The library changed before Den could finish. Return to the local library and review saved add-ons.',
  ];
  for (const key of keys) {
    for (const language of ['es', 'sv']) {
      assert.equal(catalog[key]?.localizations?.[language]?.stringUnit?.state, 'translated',
        `${language} local add-on recovery must translate ${key}`);
    }
  }
});

test('tvOS Hearth health copy preserves neutral display text at the production call site', () => {
  const sources = read('../../App/Den/Player/PlayerModel+Sources.swift');
  const neutralStart = sources.indexOf('private func hearthPreflight');
  const neutralEnd = sources.indexOf('func applyHearthSubtitleDelivery', neutralStart);
  const neutralBoundary = sources.slice(neutralStart, neutralEnd);

  assert.match(sources, /errorMessage = failure\.displayText/,
    'structured Hearth failures must remain the owner of their display text');
  assert.match(sources, /toastMessage = representation\.healthNotices\.joined\(separator: "\\n"\)/,
    'neutral Hearth health notices must reach the viewer without provider-specific interpretation');
  assert.notEqual(neutralStart, -1, 'missing neutral Hearth playback boundary');
  assert.notEqual(neutralEnd, -1, 'missing end of neutral Hearth playback boundary');
  assert.doesNotMatch(neutralBoundary, /DebridLocalization\.health|realDebrid|torbox/i,
    'the Apple playback boundary must not recover provider-specific health semantics');
});

test('tvOS Settings route gate and refusal copy are translated', () => {
  const gate = read('../../App/Den/Profiles/KidSettingsGateView.swift');
  const navigation = read('../../App/Den/Shell/Navigation.swift');
  const catalog = JSON.parse(read('../../App/Shared/Localizable.xcstrings')).strings;
  const expected = [
    'Enter the Owner PIN to open this profile’s settings.',
    'Open Settings',
    'Wrong PIN.',
    'Setting unavailable',
    'This setting isn’t available for the current profile.',
    'Age limit is available only for a persistent Kid profile.',
    'Settings aren’t ready for the current profile.',
  ];

  for (const key of expected) {
    assert.ok(gate.includes(key) || navigation.includes(key), `production source must use ${key}`);
    for (const language of ['es', 'sv']) {
      assert.equal(catalog[key]?.localizations?.[language]?.stringUnit?.state, 'translated',
        `${language} Settings route copy must be translated: ${key}`);
      assert.ok(catalog[key].localizations[language].stringUnit.value.length > 0);
    }
  }
});

test('mobile download action labels are exact and translated', () => {
  const view = read('../../App/DenMobile/Downloads/MobileHearthDownloadsView.swift');
  const catalog = JSON.parse(read('../../App/Shared/Localizable.xcstrings')).strings;
  const expected = ['Cancel Download', 'Retry', 'Open Title'];

  for (const key of expected) {
    assert.ok(view.includes(`"${key}"`), `production download detail must use exact ${key} label`);
    for (const language of ['es', 'sv']) {
      assert.equal(catalog[key]?.localizations?.[language]?.stringUnit?.state, 'translated',
        `${language} download action must be translated: ${key}`);
      assert.ok(catalog[key].localizations[language].stringUnit.value.length > 0);
    }
  }
  assert.doesNotMatch(view, /Play or Open Title/,
    'title navigation must not claim that it directly starts playback');
});

test('native skip controls localize presentation copy outside DenKit', () => {
  const shared = read('../../App/Shared/AppLocalization.swift');
  const domain = read('../../Sources/DenKit/SkipDB/SkipSegments.swift');
  const tvPlayer = read('../../App/Den/Player/PlayerView.swift');
  const tvSkip = read('../../App/Den/Player/PlayerHostController+Skip.swift');
  const mobilePlayer = read('../../App/DenMobile/Playback/MobileNativePlayerView.swift');
  const skipPolicy = read('../../Sources/DenKit/SkipDB/AutoSkipPolicy.swift');
  const catalog = JSON.parse(read('../../App/Shared/Localizable.xcstrings')).strings;
  const expected = {
    'Skip Intro': ['Saltar introducción', 'Hoppa över intro'],
    'Skip Recap': ['Saltar resumen', 'Hoppa över sammanfattning'],
    'Skip Credits': ['Saltar créditos', 'Hoppa över krediter'],
    'Skip Preview': ['Saltar avance', 'Hoppa över förhandsvisning'],
    'Seeks to the end of this segment': [
      'Avanza hasta el final de este segmento', 'Hoppar till slutet av det här segmentet',
    ],
    'Auto-skip in %llds': ['Salto automático en %lld s', 'Hoppar över automatiskt om %lld s'],
    'Skips automatically in %lld second': [
      'Salta automáticamente en %lld segundo', 'Hoppar över automatiskt om %lld sekund',
    ],
    'Skips automatically in %lld seconds': [
      'Salta automáticamente en %lld segundos', 'Hoppar över automatiskt om %lld sekunder',
    ],
    'Press to skip now. Use playback controls to keep watching': [
      'Pulsa para saltar ahora. Usa los controles de reproducción para seguir viendo',
      'Tryck för att hoppa över nu. Använd uppspelningskontrollerna för att fortsätta titta',
    ],
    'Keep Watching': ['Seguir viendo', 'Fortsätt titta'],
    'Cancels this automatic skip': [
      'Cancela este salto automático', 'Avbryter den här automatiska överhoppningen',
    ],
    'Skips this section': ['Salta esta sección', 'Hoppar över det här segmentet'],
  };

  assert.doesNotMatch(domain, /skipLabel|return "Skip (?:Intro|Recap|Credits|Preview)"/,
    'the language-neutral segment kind must not own presentation copy');
  assert.match(shared, /extension SkipSegment\.Kind/);
  assert.match(shared, /func localizedSkipLabel\(locale: Locale\)/);
  assert.match(shared,
    /seconds == 1 \? "Skips automatically in %lld second" : "Skips automatically in %lld seconds"/,
    'spoken auto-skip countdown must preserve singular and plural grammar');
  assert.match(tvPlayer, /kind\.localizedSkipLabel\(locale: locale\)/,
    'tvOS transport label must follow the active profile locale');
  assert.equal(mobilePlayer.match(/kind\.localizedSkipLabel\(locale: locale\)/g)?.length, 3,
    'both mobile controls and the pending VoiceOver announcement must follow the active profile locale');
  assert.equal(mobilePlayer.match(/SkipControlLocalization\.seekHint\(locale: locale\)/g)?.length, 2,
    'both mobile hints must follow the active profile locale');
  assert.match(mobilePlayer, /SkipControlLocalization\.countdown\(/,
    'mobile must expose the pending deadline visibly');
  assert.match(mobilePlayer, /SkipControlLocalization\.automaticValue\(/,
    'mobile VoiceOver must receive the pending deadline');
  assert.match(mobilePlayer, /AccessibilityNotification\.Announcement\(/,
    'mobile VoiceOver must hear a newly pending automatic skip without finding it first');
  assert.match(mobilePlayer, /SkipControlLocalization\.keepWatching\(locale: locale\)/,
    'mobile must expose an explicit localized cancellation action');
  assert.match(skipPolicy, /ContinuousClock\.Instant/,
    'auto-skip deadlines must use a monotonic clock');
  assert.doesNotMatch(skipPolicy, /Task|sleep|Timer|Date\(/,
    'the policy must consume the existing progress pump without new background work');
  assert.match(tvSkip, /locale\.identifier != currentLocaleIdentifier/,
    'an already-visible tvOS prompt must repaint after a live locale change');
  for (const method of ['countdown', 'automaticValue', 'automaticHint', 'manualHint']) {
    assert.match(tvSkip, new RegExp(`SkipControlLocalization\\.${method}`),
      `tvOS skip presentation must localize ${method}`);
  }
  assert.doesNotMatch(tvSkip,
    /"(?:Auto-skip in|Skips automatically in|Press to skip now|Skips this section)/,
    'tvOS must not publish English runtime skip copy directly');

  for (const [key, [spanish, swedish]] of Object.entries(expected)) {
    assert.equal(catalog[key]?.localizations?.es?.stringUnit?.value, spanish);
    assert.equal(catalog[key]?.localizations?.sv?.stringUnit?.value, swedish);
  }
});

test('mobile production engine preserves typed failures and runtime recovery localization', () => {
  const backend = read('../../App/DenMobile/Playback/MobilePlaybackBackend.swift');
  const player = read('../../App/DenMobile/Playback/MobileNativePlaybackModel.swift')
    + read('../../App/DenMobile/Playback/MobileNativePlayerSession.swift');
  const view = read('../../App/DenMobile/Playback/MobileNativePlayerView.swift');
  const catalog = JSON.parse(read('../../App/Shared/Localizable.xcstrings')).strings;

  assert.match(backend, /failureInfo = \{ engine\.errorInfo \}/,
    'the production MobileAetherBackend initializer must read the engine outcome');
  assert.match(backend, /var failure: PlaybackFailure\?\s*\{\s*failureInfo\(\)\.map/,
    'the real MobileAetherBackend must expose Aether failure classification');
  assert.match(backend, /PlaybackFailure\(kind: \$0\.kind\.rawValue, code: \$0\.underlyingCode/,
    'the production adapter must preserve the engine kind and underlying status');
  assert.match(backend, /var failure: PlaybackFailure\? \{ implementation\.failure \}/,
    'the session backend must forward the production implementation classification');
  assert.match(player,
    /let failure = backend\.failure\s+apply\(playbackSession\.failed\(failure\), after: "engine failed/,
    'mid-playback engine failures must reach the shared recovery decision');
  assert.match(player,
    /let failure = backend\.failure\s+return apply\(playbackSession\.failed\(failure\),\s+after: "open failed/,
    'open failures must reach the shared recovery decision');
  assert.match(view, /AppLocalization\.string\(message, locale: locale\)/,
    'runtime terminal copy must use the profile-locale shared catalog');
  const mobileTests = read('../../App/DenMobileTests/MobileNativePlaybackTests.swift');
  assert.match(mobileTests, /engine: try AetherEngine\(\), failureInfo:/,
    'adapter coverage must instantiate an actual Aether engine and production adapter');
  assert.match(mobileTests, /MobilePlaybackBackend\(implementation: adapter/,
    'adapter coverage must cross the production forwarding wrapper');
  assert.match(mobileTests, /let player = MobileNativePlayerSession\(/,
    'typed outcomes must reach production session arbitration');
  assert.doesNotMatch(mobileTests, /MobileAetherBackend\.mapFailure/,
    'a static mapping helper is not executable production-adapter coverage');
  const tvPlayer = read('../../App/Den/Player/PlayerView.swift');
  const tvModel = read('../../App/Den/Player/PlayerModel+Sources.swift');
  assert.match(tvPlayer, /Text\(verbatim: AppLocalization\.string\(message, locale: locale\)\)/,
    'tvOS runtime terminal and VoiceOver copy must use the profile-locale shared catalog');
  const session = read('../../Sources/DenKit/Player/PlaybackSession.swift');
  assert.match(session,
    /case \.rateLimited: "The source service is limiting requests right now\. Wait a minute and try again\."/,
    'both apps must publish the exact shared rate-limit catalog key');
  assert.doesNotMatch(tvModel, /other sources would be refused the same way/,
    'tvOS runtime copy must not drift past its catalog key');

  const expected = {
    'The source service is limiting requests right now. Wait a minute and try again.': ['es', 'sv'],
  };
  for (const [key, languages] of Object.entries(expected)) {
    assert.ok(catalog[key], `missing English source key: ${key}`);
    for (const language of languages) {
      assert.equal(catalog[key].localizations?.[language]?.stringUnit?.state, 'translated',
        `${language} runtime recovery copy must be translated`);
      assert.ok(catalog[key].localizations[language].stringUnit.value.length > 0);
    }
  }
});
