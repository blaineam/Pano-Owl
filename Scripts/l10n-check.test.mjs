// String-catalog completeness + format-safety gate for Pano Owl.
//
//   node --test Scripts/l10n-check.test.mjs
//
// Runs as Soren's `l10n` suite. Pure Node, no dependencies, reads the three .xcstrings
// catalogs the app ships (Localizable, InfoPlist, AppShortcuts) and asserts, for every
// key that is not marked stale or do-not-translate:
//
//   1. every one of the nine shipped languages has a value whose state is "translated"
//      (the source language may be "new" — that's Xcode's state for an untouched
//      source string, and it is the source);
//   2. every translation carries the SAME format arguments as the source, matched by
//      argument POSITION and TYPE — not as a sorted multiset, which is blind to a
//      translation that swaps an Int and a String between positions (a crash at
//      runtime, not a typo);
//   3. AppShortcuts phrases keep their ${applicationName} token (Siri refuses a phrase
//      without it).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const RES = join(ROOT, 'PanoOwl', 'Resources');
export const LANGS = ['en', 'de', 'es', 'fr', 'it', 'ja', 'ko', 'pt-BR', 'zh-Hans'];
const CATALOGS = ['Localizable', 'InfoPlist', 'AppShortcuts'];

const load = (name) => JSON.parse(readFileSync(join(RES, `${name}.xcstrings`), 'utf8'));

/// All leaf string units under a localization (plain, or plural/device variations).
export function units(loc) {
  const out = [];
  const walk = (node, path) => {
    if (!node || typeof node !== 'object') return;
    if (node.stringUnit) out.push({ path, ...node.stringUnit });
    if (node.variations) {
      for (const [kind, cases] of Object.entries(node.variations)) {
        for (const [c, sub] of Object.entries(cases)) walk(sub, `${path}${kind}.${c}/`);
      }
    }
    if (node.substitutions) {
      for (const [name, sub] of Object.entries(node.substitutions)) walk(sub, `${path}sub.${name}/`);
    }
  };
  walk(loc, '');
  return out;
}

/// Format arguments as [position, typeClass], positions resolved the way Foundation
/// does: explicit `%2$@` wins, otherwise arguments count up in order of appearance.
export function formatArgs(s) {
  const re = /%(?:(\d+)\$)?[-+ 0#']*(?:\d+|\*)?(?:\.(?:\d+|\*))?(hh|h|ll|l|q|L|z|t|j)?([@dDiuUxXoOfeEgGcCsSpaA%])/g;
  const args = [];
  let next = 1, m;
  while ((m = re.exec(s))) {
    const conv = m[3];
    if (conv === '%') continue;
    const pos = m[1] ? Number(m[1]) : next++;
    const cls = conv === '@' ? 'object'
      : 'dDiuUxXoOc'.includes(conv) ? 'int'
      : 'feEgGaA'.includes(conv) ? 'float'
      : conv === 's' || conv === 'S' ? 'cstring' : conv;
    args.push(`${pos}:${cls}`);
  }
  return args.sort();
}

/// Problems with one catalog, as human-readable strings (empty = clean).
export function problems(catalog, catalogName) {
  const out = [];
  const source = catalog.sourceLanguage ?? 'en';
  for (const [key, entry] of Object.entries(catalog.strings ?? {})) {
    if (entry.extractionState === 'stale' || entry.shouldTranslate === false) continue;
    const locs = entry.localizations ?? {};
    const srcUnits = locs[source] ? units(locs[source]) : [{ path: '', value: key }];
    const srcArgs = formatArgs(srcUnits[0]?.value ?? key);
    for (const lang of LANGS) {
      if (lang === source) continue;
      const loc = locs[lang];
      if (!loc) { out.push(`${catalogName}: "${key}" has no ${lang} localization`); continue; }
      const us = units(loc);
      if (us.length === 0) { out.push(`${catalogName}: "${key}" [${lang}] has no string unit`); continue; }
      for (const u of us) {
        if (u.state !== 'translated') out.push(`${catalogName}: "${key}" [${lang}${u.path ? ' ' + u.path : ''}] state=${u.state}`);
        if (!u.value || !u.value.trim()) out.push(`${catalogName}: "${key}" [${lang}] is empty`);
        const got = formatArgs(u.value ?? '');
        // Plural variants may legitimately drop the count (e.g. "one" → "a photo"),
        // but must never ADD or RETYPE an argument.
        const ok = u.path.includes('plural.')
          ? got.every((a) => srcArgs.includes(a))
          : JSON.stringify(got) === JSON.stringify(srcArgs);
        if (!ok) out.push(`${catalogName}: "${key}" [${lang}] format args ${JSON.stringify(got)} ≠ source ${JSON.stringify(srcArgs)}`);
        if (catalogName === 'AppShortcuts' && key.includes('${applicationName}') && !u.value.includes('${applicationName}')) {
          out.push(`${catalogName}: "${key}" [${lang}] dropped \${applicationName}`);
        }
      }
    }
  }
  return out;
}

// ── Self-tests of the checker (so a broken parser can't pass everything) ──

test('formatArgs resolves implicit and explicit positions and type classes', () => {
  assert.deepEqual(formatArgs('%lld × %lld — %@'), ['1:int', '2:int', '3:object']);
  assert.deepEqual(formatArgs('%3$@ — %1$lld × %2$lld'), ['1:int', '2:int', '3:object']);
  assert.deepEqual(formatArgs('100%% done, %.1f MB'), ['1:float']);
  assert.deepEqual(formatArgs('no args'), []);
});

test('a position/type swap is caught, not hidden by a sorted multiset', () => {
  const cat = { sourceLanguage: 'en', strings: { '%lld photos in %@': { localizations: Object.fromEntries(
    LANGS.map((l) => [l, { stringUnit: { state: 'translated',
      value: l === 'de' ? '%1$@ Fotos in %2$lld' : '%1$lld photos in %2$@' } }])) } } };
  const p = problems(cat, 'T');
  assert.equal(p.length, 1, p.join('\n'));
  assert.match(p[0], /\[de\] format args/);
});

test('missing languages and untranslated states are reported', () => {
  const cat = { sourceLanguage: 'en', strings: { Hello: { localizations: {
    en: { stringUnit: { state: 'new', value: 'Hello' } },
    de: { stringUnit: { state: 'needs_review', value: 'Hallo' } },
  } } } };
  const p = problems(cat, 'T');
  assert.ok(p.some((x) => x.includes('[de] state=needs_review')));
  assert.equal(p.filter((x) => x.includes('has no')).length, 7, p.join('\n'));
});

test('stale and do-not-translate keys are ignored', () => {
  const cat = { sourceLanguage: 'en', strings: {
    Old: { extractionState: 'stale', localizations: {} },
    Brand: { shouldTranslate: false },
  } };
  assert.deepEqual(problems(cat, 'T'), []);
});

// ── The real catalogs ──

for (const name of CATALOGS) {
  test(`${name}.xcstrings: every key translated in all ${LANGS.length} languages with matching format args`, () => {
    const catalog = load(name);
    assert.ok(Object.keys(catalog.strings ?? {}).length > 0, `${name} has no strings`);
    const p = problems(catalog, name);
    assert.deepEqual(p, [], `\n${p.join('\n')}`);
  });
}

test('the quality-report copy is localized (StitchQualityCopy strings are in the catalog)', () => {
  const src = readFileSync(join(ROOT, 'PanoOwl', 'Sources', 'UI', 'Stitch', 'StitchQualityCopy.swift'), 'utf8');
  const keys = Object.keys(load('Localizable').strings);
  // Every String(localized: "…") literal without interpolation must be a catalog key.
  const literals = [...src.matchAll(/String\(localized:\s*"((?:[^"\\]|\\.)*)"/g)]
    .map((m) => m[1]).filter((s) => !s.includes('\\('));
  assert.ok(literals.length > 5, `found only ${literals.length} localized literals — parser broken?`);
  const missing = literals.filter((s) => !keys.includes(s.replace(/\\"/g, '"')));
  assert.deepEqual(missing, []);
});
