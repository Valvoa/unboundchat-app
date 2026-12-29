// SPDX-License-Identifier: MIT
import { expect, it } from 'vitest';
import { isV3Contract } from '../src/conversation-protocol';
const prompt = {version:1, body:'Question', promptId:'abcdef.12345678', kind:'clarify', options:[{id:'c0', label:'Blue'}, {id:'other',label:'✏️ Other (type your answer)'}], state:'open',ownerEvidence:'matching',selectedOptionId:null};
it('native clarify explicitly carries multiSelect and exact settlement states', () => {
  for (const multiSelect of [true,false]) for (const state of ['open','submitted','acknowledged','outdated','response_window_closed','outcome_unknown']) {
    expect(isV3Contract('PromptSnapshot',{...prompt,multiSelect,state})).toBe(true);
  }
  expect(isV3Contract('PromptSnapshot',prompt)).toBe(true);
  expect(isV3Contract('PromptSnapshot',{...prompt,multiSelect:null})).toBe(false);
  expect(isV3Contract('PromptSnapshot',{...prompt,multiSelect:'true'})).toBe(false);
});
it('native open-ended clarify offers only Other; legacy still requires choices', () => {
  expect(isV3Contract('PromptSnapshot',{...prompt,multiSelect:false,options:[prompt.options[1]]})).toBe(true);
  expect(isV3Contract('PromptSnapshot',{...prompt,options:[prompt.options[1]]})).toBe(false);
});
it('approval cannot claim the native clarify mode', () => {
  expect(isV3Contract('PromptSnapshot',{...prompt,kind:'approval',multiSelect:false})).toBe(false);
});
