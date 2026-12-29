// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { isV3Contract } from '../../../relay/src/conversation-protocol';

const once = { id: 'once', label: 'Dopusti jednom', style: 'primary' };
const deny = { id: 'deny', label: 'Odbij', style: 'danger' };
const session = { id: 'session', label: 'Dopusti sesiju' };
const always = { id: 'always', label: 'Uvijek dopusti' };
const valid = (options: unknown[]) => isV3Contract('PromptSnapshot', {
  version: 1, body: 'Redacted command', kind: 'approval', promptId: 'abcdef.12345678',
  options, state: 'open', ownerEvidence: 'matching', selectedOptionId: null,
});
test('approval protocol accepts only stock choice sets with bounded verbatim labels', () => {
  for (const options of [[once, deny], [once, session, deny], [once, always, deny], [once, session, always, deny], [once, deny, session, always]]) expect(valid(options)).toBe(true);
  for (const options of [
    [once], [session, deny], [once, deny, once], [once, deny, { id: 'unknown', label: 'Unknown' }],
    [once, deny, { ...session, label: '' }], [once, deny, { ...session, label: 'x'.repeat(76) }],
    [once, deny, { ...session, label: '\ud800' }], [once, deny, { ...session, style: 'primary' }],
    [once, deny, { ...session, extra: true }],
  ]) expect(valid(options)).toBe(false);
});
