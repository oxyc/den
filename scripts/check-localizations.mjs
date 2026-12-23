#!/usr/bin/env node
import { mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { join, resolve } from 'node:path';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';

const supported = ['es', 'sv'];

export function validateCatalog(catalog, label, languages = supported) {
  const failures = [];
  for (const [key, entry] of Object.entries(catalog.strings ?? {})) {
    if (!key.trim()) continue;
    for (const language of languages) {
      const localization = entry?.localizations?.[language];
      // A plural entry carries one unit per form instead of one unit; every form is checked, and `other` is required.
      const plural = localization?.variations?.plural;
      const units = localization?.stringUnit ? [localization.stringUnit]
        : plural ? Object.values(plural).map((form) => form?.stringUnit) : [undefined];
      if (plural && !localization?.stringUnit && !plural.other)
        failures.push(`${label}: ${key}: ${language} plural has no "other" form`);
      for (const unit of units) {
        if (unit?.state !== 'translated' || typeof unit.value !== 'string' || unit.value.length === 0)
          failures.push(`${label}: ${key}: missing ${language}`);
        if (
          language === 'es' &&
          /^\p{Lu}/u.test(key) &&
          typeof unit?.value === 'string' &&
          /^\p{Ll}/u.test(unit.value)
        )
          failures.push(`${label}: ${key}: Spanish UI copy must start with a capital letter (${unit.value})`);
        const sourceFormats = key.match(/%(?:\d+\$)?[-+0-9.]*[a-zA-Z@]/g) ?? [];
        const translatedFormats = unit?.value?.match(/%(?:\d+\$)?[-+0-9.]*[a-zA-Z@]/g) ?? [];
        const normalized = (formats) => formats.map((format) => format.replace(/%\d+\$/, '%'));
        if (JSON.stringify(normalized(sourceFormats)) !== JSON.stringify(normalized(translatedFormats)))
          failures.push(`${label}: ${key}: ${language} format arguments do not match source`);
      }
    }
  }
  return failures;
}

export function validateExtractedCatalog(extracted, catalog, label) {
  const failures = [];
  for (const key of Object.keys(extracted.strings ?? {})) {
    if (
      key.trim() &&
      !key.includes('%arg') &&
      !key.includes('%args') &&
      !(key in (catalog.strings ?? {}))
    )
      failures.push(`${label}: ${key}: absent from catalog`);
  }
  return failures;
}

export function validateTarget({ catalog, extracted, label, languages = supported }) {
  return [
    ...validateCatalog(catalog, label, languages),
    ...validateExtractedCatalog(extracted, catalog, label),
  ];
}

export function validateRequiredKeys(catalog, keys, label, reason) {
  return keys
    .filter((key) => !(key in (catalog.strings ?? {})))
    .map((key) => `${label}: ${key}: ${reason}`);
}

function swiftFilesUnder(directory, excludedDirectories = new Set()) {
  const files = [];
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    const path = join(directory, entry.name);
    if (entry.isDirectory()) {
      if (!excludedDirectories.has(path)) files.push(...swiftFilesUnder(path, excludedDirectories));
    } else if (entry.isFile() && entry.name.endsWith('.swift')) {
      files.push(path);
    }
  }
  return files;
}

export function localizationSourceFiles(appDirectory) {
  const shareExtension = join(appDirectory, 'DenShareExtension');
  return {
    sharedApp: swiftFilesUnder(appDirectory, new Set([shareExtension])),
    shareExtension: swiftFilesUnder(shareExtension),
  };
}

function extractCatalog(swiftFiles) {
  const extractedDirectory = mkdtempSync(join(tmpdir(), 'den-localizations-'));
  try {
    execFileSync('xcrun', [
      'xcstringstool',
      'extract',
      '--SwiftUI',
      '--modern-localizable-strings',
      '--output-format',
      'xcstrings',
      '--output-directory',
      extractedDirectory,
      ...swiftFiles,
    ]);
    return JSON.parse(readFileSync(join(extractedDirectory, 'Localizable.xcstrings'), 'utf8'));
  } finally {
    rmSync(extractedDirectory, { recursive: true, force: true });
  }
}

function main() {
  const sharedCatalogPath = new URL('../App/Shared/Localizable.xcstrings', import.meta.url);
  const catalog = JSON.parse(readFileSync(sharedCatalogPath, 'utf8'));
  const shareCatalogPath = new URL('../App/DenShareExtension/Localizable.xcstrings', import.meta.url);
  const shareCatalog = JSON.parse(readFileSync(shareCatalogPath, 'utf8'));
  const failures = [];

// Playback recovery errors are constructed in models and source resolvers, then rendered through Text(String).
// SwiftUI extraction cannot see them, so scan the production constructors that can reach the player/detail
// recovery surfaces. Keep the two conditional source-list messages explicit because they are not direct call
// arguments; every other literal is discovered from the source rather than maintained as a parallel key list.
const playbackRuntimeFiles = [
  new URL('../App/DenMobile/Playback/MobileNativePlaybackModel.swift', import.meta.url),
  new URL('../App/DenMobile/Playback/MobileNativePlayerSession.swift', import.meta.url),
  new URL('../App/DenMobile/Playback/MobilePlaybackSources.swift', import.meta.url),
  new URL('../App/DenMobile/Playback/MobileLocalAddonStore.swift', import.meta.url),
  new URL('../App/DenMobile/Support/MobileLocalization.swift', import.meta.url),
  new URL('../App/Shared/AppLocalization.swift', import.meta.url),
  new URL('../App/Shared/DenErrorCopy.swift', import.meta.url),
];
const playbackPatterns = [
  /(?:fail|fallbackOrFail)\(\s*"((?:[^"\\]|\\.)*)"/g,
  /\.unavailable\(\s*"((?:[^"\\]|\\.)*)"/g,
  /(?:handoffFailure|finalReceiptFailure|subtitleLoadError)\s*=\s*"((?:[^"\\]|\\.)*)"/g,
  /phase\s*=\s*\.failed\(\s*"((?:[^"\\]|\\.)*)"/g,
  /(?:App|Mobile)Localization\.(?:string|format)\(\s*"((?:[^"\\]|\\.)*)"/g,
];
const playbackKeys = new Set([
  'No source is available for this title.',
  'No playable release is available from the current sources.',
  'Continue when you’re ready.',
  'You’re all caught up.',
]);
for (const file of playbackRuntimeFiles) {
  const source = readFileSync(file, 'utf8');
  for (const pattern of playbackPatterns) {
    for (const match of source.matchAll(pattern)) playbackKeys.add(JSON.parse(`"${match[1]}"`));
  }
}
for (const key of playbackKeys) {
  if (!(key in (catalog.strings ?? {})))
    failures.push(`shared app: ${key}: runtime playback recovery absent from catalog`);
}

// Home's discovery models deliberately carry runtime titles because DenKit is shared by native clients. The
// SwiftUI extractor cannot see those values when they eventually reach `Text(String)`, so keep their finite,
// app-authored vocabulary under the same catalog gate as literal SwiftUI copy. External media/provider titles
// are intentionally not scanned.
const authoredRuntimeTitleFiles = [
  new URL('../Sources/DenKit/Models/RecipeCatalog.swift', import.meta.url),
  new URL('../Sources/DenKit/Models/DiscoveryCatalog.swift', import.meta.url),
];
for (const file of authoredRuntimeTitleFiles) {
  const source = readFileSync(file, 'utf8');
  for (const match of source.matchAll(/title:\s*"([^"\\]*(?:\\.[^"\\]*)*)"/g)) {
    const key = match[1];
    if (!key.includes('\\(') && !(key in (catalog.strings ?? {})))
      failures.push(`shared app: ${key}: runtime Home title absent from catalog`);
  }
}

const runtimeHomeKeys = [
  'Continue Watching', 'Watchlist', 'Trending This Week', 'Trending Movies This Week',
  'Trending Series This Week', 'New Releases', 'Top Rated Movies', 'Top Rated Series',
  'Upcoming', 'Coming Soon', 'You Might Also Like', 'Because you watched %@',
  'Because you added %@ to your Watchlist', 'More from %@ — because you watched %@',
  'Starring %@ — because you watched %@', '%@ Movies', '%@ Series', '%@s Movies', '%@s Series',
  'Movies from %@', 'Series from %@',
  'Loading featured titles on %@',
];
failures.push(...validateRequiredKeys(
  catalog, runtimeHomeKeys, 'shared app', 'runtime Home format absent from catalog',
));

// The track menu's own words, which DenKit's TrackMenuPresentation reads from this catalog for both apps.
const runtimeTrackMenuKeys = ['Unknown', 'Image', 'Forced', 'SDH', 'Commentary', 'Mono', 'Stereo'];
failures.push(...validateRequiredKeys(
  catalog, runtimeTrackMenuKeys, 'shared app', 'runtime track-menu word absent from catalog',
));

// Xcode's lightweight parser covers every SwiftUI string-bearing API, not only Text. It uses `%arg` where only the
// compiler can know an interpolation's concrete format; those ambiguous guesses are deliberately excluded here.
// Interpolated keys already extracted by the compiler remain in the catalog and are checked above.
  const app = fileURLToPath(new URL('../App', import.meta.url));
  const targetSources = localizationSourceFiles(app);
  failures.push(...validateTarget({
    catalog,
    extracted: extractCatalog(targetSources.sharedApp),
    label: 'shared app',
  }));
  failures.push(...validateTarget({
    catalog: shareCatalog,
    extracted: extractCatalog(targetSources.shareExtension),
    label: 'Share extension',
  }));

  if (failures.length) {
    process.stderr.write(`Incomplete Apple localization catalog:\n${failures.join('\n')}\n`);
    process.exitCode = 1;
    return;
  }
  process.stdout.write(
    `✅ localization catalogs: shared ${Object.keys(catalog.strings).length} keys; ` +
      `Share extension ${Object.keys(shareCatalog.strings).length} keys complete for es and sv\n`,
  );
}

const invokedPath = process.argv[1] ? resolve(process.argv[1]) : '';
if (invokedPath === resolve(fileURLToPath(import.meta.url))) main();
