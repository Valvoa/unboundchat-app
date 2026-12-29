// SPDX-License-Identifier: MIT
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const fonts = join(dirname(fileURLToPath(import.meta.url)), '../app/fonts');

for (const [asset, provenance] of [
  ['InterVariable.woff2', 'Inter-SOURCE.json'],
  ['InstrumentSerif-Regular.ttf', 'InstrumentSerif-SOURCE.json'],
  ['InstrumentSerif-Italic.ttf', 'InstrumentSerif-Italic-SOURCE.json'],
  ['JetBrainsMono-Variable.ttf', 'JetBrainsMono-Variable-SOURCE.json'],
]) {
  test(`${asset} matches its immutable source and bundled license`, () => {
    const source = JSON.parse(readFileSync(join(fonts, provenance), 'utf8'));
    const hash = createHash('sha256').update(readFileSync(join(fonts, asset))).digest('hex');
    assert.equal(hash, source.fontSha256);
    assert.equal(source.modifications, 'None');
    assert.equal(source.license, 'SIL Open Font License 1.1');
    assert.match(readFileSync(join(fonts, source.licenseFile), 'utf8'), /SIL OPEN FONT LICENSE/);
  });
}
