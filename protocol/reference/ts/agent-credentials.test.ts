// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
import { validateCredentialRequest, validateCredentialResult, validateCredentialFailure } from './agent-credentials';
const vectors = await Bun.file(new URL('../../vectors/agent-credentials-v1.json', import.meta.url)).json();
for (const [name, validate] of [['requests', validateCredentialRequest], ['results', validateCredentialResult], ['failures', validateCredentialFailure]] as const) {
  for (const [index, value] of vectors[name].positive.entries()) test(`credentials ${name} valid ${index}`, () => { expect(() => validate(value)).not.toThrow(); });
  for (const [index, value] of vectors[name].negative.entries()) test(`credentials ${name} invalid ${index}`, () => { expect(() => validate(value)).toThrow(); });
}
