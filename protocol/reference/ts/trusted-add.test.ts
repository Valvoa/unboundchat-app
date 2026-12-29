// SPDX-License-Identifier: MIT
import { test, expect } from 'bun:test';
import { verifyInvitation, verifyTrustedChain, verifyTrustedPage } from './trusted-add';
const vectors = await Bun.file(new URL('../../vectors/trusted-add-v1.json', import.meta.url)).json();
test('trusted invitation uses bounded peer clock skew without expiry grace', async () => {
  const invite = vectors.positive[0].invitation, q = invite.body.qr;
  await verifyInvitation(invite, q.issued - 800);
  await verifyInvitation(invite, q.issued - 60000);
  await expect(verifyInvitation(invite, q.issued - 61000)).rejects.toMatchObject({ message: 'clock_skew', clockSkewMs: 61000 });
  await expect(verifyInvitation(invite, q.expires)).rejects.toThrow('pair_expired');
});
for (const v of vectors.positive) test(`trusted add positive: ${v.id}`, async () => {
  await verifyInvitation(v.invitation, vectors.now);
  await verifyTrustedChain(v.invitation, v.chain);
});
for (const v of vectors.negative) test(`trusted add negative: ${v.id}`, async () => {
  await expect((async () => {
    await verifyInvitation(v.invitation, v.now ?? vectors.now);
    await verifyTrustedChain(v.invitation, v.chain);
  })()).rejects.toThrow(v.code);
});

for (const v of vectors.pages.positive) test(`trusted page positive: ${v.id}`, async () => { await verifyTrustedPage(v.invitation, v.after, v.page); });
for (const v of vectors.pages.negative) test(`trusted page negative: ${v.id}`, async () => { await expect(verifyTrustedPage(v.invitation, v.after, v.page)).rejects.toThrow(v.code); });
