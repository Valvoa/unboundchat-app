// SPDX-License-Identifier: MIT
import { expect, it } from 'vitest';
import { isV3Contract } from '../src/conversation-protocol';

it('validates native stock approval subsets, translated labels and strict option shapes', () => {
  const once = { id: 'once', label: 'Dopusti jednom', style: 'primary' };
  const deny = { id: 'deny', label: 'Odbij', style: 'danger' };
  const session = { id: 'session', label: 'Dopusti sesiju' };
  const always = { id: 'always', label: 'Uvijek dopusti' };
  const valid = (options: unknown[]) => isV3Contract('PromptSnapshot', {
    version: 1, kind: 'approval', body: 'Redacted command', promptId: 'abcdef.12345678',
    options, state: 'open', ownerEvidence: 'matching', selectedOptionId: null,
  });
  for (const options of [[once, deny], [once, session, deny], [once, always, deny], [once, session, always, deny], [once, deny, session, always]]) expect(valid(options)).toBe(true);
  for (const options of [[once], [once, deny, once], [session, deny],
    [once, deny, { id: 'unknown', label: 'Unknown' }],
    [once, deny, { ...session, label: '' }], [once, deny, { ...session, label: 'x'.repeat(76) }],
    [once, deny, { ...session, label: '\ud800' }], [once, deny, { ...session, style: 'primary' }],
    [once, deny, { ...session, extra: true }],
  ]) expect(valid(options)).toBe(false);
});
