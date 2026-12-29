// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { ACCENT_PRESETS, BUILT_IN_PERSONAS, EXPORT_FORMATS, INTERFACE_LANGUAGES } from './facts';

const appSource = (path: string) => readFileSync(new URL(`../../${path}`, import.meta.url), 'utf8');

describe('home page facts match the app source', () => {
  test('built-in personas', () => {
    const source = appSource('lib/core/database/built_in_prompts.dart');
    const names = [...source.matchAll(/^\s{4}name: '([^']+)'/gm)].map((m) => m[1]);
    expect(names).toEqual([...BUILT_IN_PERSONAS]);
  });

  test('interface languages', () => {
    const locales = readdirSync(new URL('../../lib/l10n/', import.meta.url))
      .map((file) => file.match(/^app_(.+)\.arb$/)?.[1])
      .filter((code): code is string => Boolean(code))
      .sort();
    expect(INTERFACE_LANGUAGES.map((l) => l.code).sort()).toEqual(locales);
  });

  test('accent presets', () => {
    const source = appSource('lib/core/config/accent_presets.dart');
    const presets = [...source.matchAll(/color: Color\(0xFF([0-9A-F]{6})\), name: '([^']+)'/g)].map((m) => ({
      name: m[2],
      color: `#${m[1].toLowerCase()}`,
    }));
    expect(presets).toEqual(ACCENT_PRESETS.map((p) => ({ name: p.name, color: p.color })));
  });

  test('export formats', () => {
    const source = appSource('lib/services/export/export_service.dart');
    const formats = [...source.matchAll(/^\s{2}\w+\('([^']+)', '\w+'/gm)].map((m) => m[1].toLowerCase());
    expect(formats).toEqual(EXPORT_FORMATS.map((f) => f.toLowerCase()));
  });
});
