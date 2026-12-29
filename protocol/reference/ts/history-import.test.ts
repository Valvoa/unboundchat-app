// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
import { validateHistoryRequest, validateHistoryResult } from './history-import';
const vectors = await Bun.file(new URL('../../vectors/history-import-v1.json', import.meta.url)).json();
for (const [name, validate] of [['requests', validateHistoryRequest], ['results', validateHistoryResult]] as const) {
  for (const [index, v] of vectors[name].positive.entries()) test(`history ${name} valid ${index}`, () => { expect(() => validate(v)).not.toThrow(); });
  for (const [index, v] of vectors[name].negative.entries()) test(`history ${name} invalid ${index}`, () => { expect(() => validate(v)).toThrow('invalid_shape'); });
}
