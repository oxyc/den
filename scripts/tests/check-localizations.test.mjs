import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';

import {
  localizationSourceFiles, validateRequiredKeys, validateTarget,
} from '../check-localizations.mjs';

const shared = JSON.parse(
  readFileSync(new URL('../../App/Shared/Localizable.xcstrings', import.meta.url), 'utf8'),
);
const shareExtension = JSON.parse(
  readFileSync(new URL('../../App/DenShareExtension/Localizable.xcstrings', import.meta.url), 'utf8'),
);

test('validates each target against the catalog it ships', () => {
  const app = fileURLToPath(new URL('../../App', import.meta.url));
  const sources = localizationSourceFiles(app);
  assert.ok(sources.sharedApp.some((path) => path.endsWith('/DenMobile/Playback/MobileNativePlayerView.swift')));
  assert.ok(sources.sharedApp.every((path) => !path.includes('/DenShareExtension/')));
  assert.ok(sources.shareExtension.some((path) => path.endsWith('/DenShareExtension/ShareViewController.swift')));
  assert.ok(sources.shareExtension.every((path) => path.includes('/DenShareExtension/')));

  const extensionKeys = Object.fromEntries(
    Object.keys(shareExtension.strings).map((key) => [key, {}]),
  );
  assert.deepEqual(validateTarget({
    catalog: shareExtension,
    extracted: { strings: extensionKeys },
    label: 'Share extension',
  }), []);
  assert.equal(shared.strings['Den Couldn’t Open'], undefined);

  const missingTranslation = structuredClone(shareExtension);
  delete missingTranslation.strings['Den Couldn’t Open'].localizations.sv;
  assert.ok(validateTarget({
    catalog: missingTranslation,
    extracted: { strings: extensionKeys },
    label: 'Share extension',
  }).includes('Share extension: Den Couldn’t Open: missing sv'));
});

test('checks every form of a plural entry, which must have an "other" form', () => {
  const unit = (value) => ({ stringUnit: { state: 'translated', value } });
  const plural = (one, other) => ({ variations: { plural: { one: unit(one), other: unit(other) } } });
  const catalog = { strings: { '%lld days ago': { localizations: {
    es: plural('hace %lld día', 'hace %lld días'),
    sv: plural('%lld dag sedan', '%lld dagar sedan'),
  } } } };
  const extracted = { strings: { '%lld days ago': {} } };
  assert.deepEqual(validateTarget({ catalog, extracted, label: 'shared app' }), []);

  const noOther = structuredClone(catalog);
  delete noOther.strings['%lld days ago'].localizations.sv.variations.plural.other;
  assert.ok(validateTarget({ catalog: noOther, extracted, label: 'shared app' })
    .includes('shared app: %lld days ago: sv plural has no "other" form'));

  const badForm = structuredClone(catalog);
  badForm.strings['%lld days ago'].localizations.es.variations.plural.one = unit('hace un día');
  assert.ok(validateTarget({ catalog: badForm, extracted, label: 'shared app' })
    .includes('shared app: %lld days ago: es format arguments do not match source'));
});

test('requires localized external-subtitle retry narration in the shared catalog', () => {
  const retry = shared.strings['Retrying subtitle'];
  assert.equal(retry.localizations.es.stringUnit.value, 'Reintentando el subtítulo');
  assert.equal(retry.localizations.sv.stringUnit.value, 'Försöker läsa in undertexten igen');
  assert.deepEqual(validateTarget({
    catalog: shared,
    extracted: { strings: { 'Retrying subtitle': {} } },
    label: 'shared app',
  }), []);

  const missingRetry = structuredClone(shared);
  delete missingRetry.strings['Retrying subtitle'];
  assert.ok(validateTarget({
    catalog: missingRetry,
    extracted: { strings: { 'Retrying subtitle': {} } },
    label: 'shared app',
  }).includes('shared app: Retrying subtitle: absent from catalog'));
});

test('keeps the retained Search page failure localized', () => {
  const loadMore = shared.strings['Couldn’t load more'];
  assert.equal(loadMore.localizations.es.stringUnit.value, 'No se pudieron cargar más resultados');
  assert.equal(loadMore.localizations.sv.stringUnit.value, 'Det gick inte att läsa in fler resultat');
  assert.deepEqual(validateTarget({
    catalog: shared,
    extracted: { strings: { 'Couldn’t load more': {} } },
    label: 'shared app',
  }), []);
});

test('keeps the mobile Home services recovery state localized', () => {
  const expected = {
    'Couldn’t load your services': ['No se pudieron cargar tus servicios', 'Det gick inte att läsa in dina tjänster'],
    'Some services couldn’t refresh': [
      'No se pudieron actualizar algunos servicios', 'Vissa tjänster kunde inte uppdateras',
    ],
    'Services for %@ couldn’t be refreshed.': [
      'No se pudieron actualizar los servicios de %@.', 'Tjänsterna för %@ kunde inte uppdateras.',
    ],
  };
  for (const [key, values] of Object.entries(expected)) {
    assert.equal(shared.strings[key].localizations.es.stringUnit.value, values[0]);
    assert.equal(shared.strings[key].localizations.sv.stringUnit.value, values[1]);
  }
});

test('requires the parameter-safe service hero loading label', () => {
  const key = 'Loading featured titles on %@';
  const loading = shared.strings[key];
  assert.equal(loading.localizations.es.stringUnit.value, 'Cargando títulos destacados en %@');
  assert.equal(loading.localizations.sv.stringUnit.value, 'Läser in utvalda titlar på %@');

  const missingLoading = structuredClone(shared);
  delete missingLoading.strings[key];
  assert.deepEqual(validateRequiredKeys(
    missingLoading, [key], 'shared app', 'runtime Home format absent from catalog',
  ), [`shared app: ${key}: runtime Home format absent from catalog`]);
});

test('requires the static service hero loading label extracted from the mounted fixture', () => {
  const key = 'Loading featured titles';
  const missingLoading = structuredClone(shared);
  delete missingLoading.strings[key];
  assert.ok(validateTarget({
    catalog: missingLoading,
    extracted: { strings: { [key]: {} } },
    label: 'shared app',
  }).includes(`shared app: ${key}: absent from catalog`));
});

test('requires the Search people landing copy extracted from production', () => {
  const keys = ['Find people', 'Search actors, directors, writers and creators by name.'];
  for (const key of keys) {
    const missing = structuredClone(shared);
    delete missing.strings[key];
    assert.ok(validateTarget({
      catalog: missing,
      extracted: { strings: { [key]: {} } },
      label: 'shared app',
    }).includes(`shared app: ${key}: absent from catalog`));
  }
});
