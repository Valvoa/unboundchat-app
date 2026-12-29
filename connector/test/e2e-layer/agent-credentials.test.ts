// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { credentialScenario } from './agent-credentials.scenario';
import { validateCredentialFailure } from '../../../protocol/reference/ts/agent-credentials';

credentialScenario('a');

// The shared failure vectors are freeze coverage for the TS reference
// validator; this gated entrypoint is where they run against it.
const vectors = await Bun.file(new URL('../../../protocol/vectors/agent-credentials-v1.json', import.meta.url)).json();
for (const [index, value] of vectors.failures.positive.entries()) {
  test(`shared TS failure vectors: valid ${index}`, () => { expect(() => validateCredentialFailure(value)).not.toThrow(); });
}
for (const [index, value] of vectors.failures.negative.entries()) {
  test(`shared TS failure vectors: invalid ${index}`, () => { expect(() => validateCredentialFailure(value)).toThrow('credentials_invalid_shape'); });
}
