// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
import { verifyInvitation, verifyTrustedChain, verifyTrustedPage } from '../../src/e2e/trusted-add';
const vectors = await Bun.file(new URL('../../../protocol/vectors/trusted-add-v1.json', import.meta.url)).json();
for (const v of vectors.positive) test(`trusted add positive: ${v.id}`, () => {
  verifyInvitation(v.invitation, vectors.now); verifyTrustedChain(v.invitation, v.chain);
});
for (const v of vectors.negative) test(`trusted add negative: ${v.id}`, () => {
  expect(() => { verifyInvitation(v.invitation, v.now ?? vectors.now); verifyTrustedChain(v.invitation, v.chain); }).toThrow(v.code);
});

for (const v of vectors.pages.positive) test(`trusted page positive: ${v.id}`, () => { verifyTrustedPage(v.invitation, v.after, v.page); });
for (const v of vectors.pages.negative) test(`trusted page negative: ${v.id}`, () => { expect(() => verifyTrustedPage(v.invitation, v.after, v.page)).toThrow(v.code); });
