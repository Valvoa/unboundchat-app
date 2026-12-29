// SPDX-License-Identifier: MIT
// Public fixed test material only. Existing frozen fixtures are read, never rewritten.
import { C, hex, unhex, sha, sign, cat, utf8 } from './crypto';
import { trustedInvitation, trustedChainPage } from './trusted-add';
const fixture = await Bun.file(new URL('../../vectors/e2e-v1.json', import.meta.url)).json();
const list = fixture.list, q = fixture.pairing.transcript;
const { owner_key, device, device_nonce, connector_nonce, ...base } = q;
const qr = { ...base, secret: '46'.repeat(32) };
const invite = await trustedInvitation(qr, list, false, { device: list.body.connector, signing: unhex(fixture.keys.connector_sign_seed) });
async function changed(field: string, value: unknown) {
  const i = structuredClone(invite) as any;
  i.body[field] = value;
  i.signature = hex(await sign(unhex(fixture.keys.connector_sign_seed), cat(utf8('UnboundChat/trusted_add_v1/invitation\0'), C(i.body))));
  return i;
}
const rotated = fixture.revocation;
const rotatedInvite = await trustedInvitation({ ...qr, connector_key_id: rotated.body.connector.key_id, connector_enc: rotated.body.connector.enc_key }, rotated, true, { device: rotated.body.connector, signing: unhex(fixture.keys.connector_sign_seed) });
const badFlag = structuredClone(invite); badFlag.body.admin = true;
const badList = structuredClone(list); badList.signature = '00'.repeat(64);
const page = await trustedChainPage(rotatedInvite, [list, rotated], 0);
const pageNegative = [];
for (const id of ['wrong_invitation', 'wrong_cursor', 'wrong_more', 'missing_prefix', 'empty_page', 'invalid_list']) {
  const broken = structuredClone(page);
  if (id === 'wrong_invitation') broken.invitation_hash = '00'.repeat(32);
  if (id === 'wrong_cursor') broken.after_epoch = 1;
  if (id === 'wrong_more') broken.more = true;
  if (id === 'missing_prefix') broken.lists.shift();
  if (id === 'empty_page') broken.lists = [];
  if (id === 'invalid_list') (broken.lists[0] as any).body = null;
  pageNegative.push({ id, invitation: rotatedInvite, after: 0, page: broken, code: id === 'invalid_list' ? 'invalid_shape' : 'list_rollback' });
}
const vectors = {
  version: 'trusted_add_v1', now: qr.issued + 1000,
  pages: { positive: [{ id: 'two_lists_in_one_page', invitation: rotatedInvite, after: 0, page }], negative: pageNegative },
  positive: [{ id: 'full_chain', invitation: invite, chain: [list] }, { id: 'rotated_chain_admin', invitation: rotatedInvite, chain: [list, rotated] }],
  negative: [
    { id: 'flag_tamper', invitation: badFlag, chain: [list], code: 'invalid_signature' },
    { id: 'unknown_owner', invitation: await changed('owner_key', '01'.repeat(32)), chain: [list], code: 'untrusted_signer' },
    { id: 'wrong_head', invitation: await changed('list_hash', '00'.repeat(32)), chain: [list], code: 'list_rollback' },
    { id: 'missing_genesis', invitation: invite, chain: [], code: 'list_rollback' },
    { id: 'duplicate_epoch', invitation: invite, chain: [list, list], code: 'list_rollback' },
    { id: 'bad_list_signature', invitation: invite, chain: [badList], code: 'invalid_signature' },
    { id: 'reordered_chain', invitation: rotatedInvite, chain: [rotated, list], code: 'list_rollback' },
    { id: 'skipped_link', invitation: rotatedInvite, chain: [rotated], code: 'list_rollback' },
    { id: 'expired', invitation: invite, chain: [list], now: qr.expires, code: 'pair_expired' },
  ],
};
await Bun.write(new URL('../../vectors/trusted-add-v1.json', import.meta.url), JSON.stringify(vectors, null, 2) + '\n');
