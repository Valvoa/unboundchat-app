// SPDX-License-Identifier: MIT
// Public deterministic round-8 material; frozen successful enrollment bytes are
// read unchanged. This is a pure byte/policy fixture, not a hosted race proof.
import { C, cat, hex, unhex, sha, dh, extract, expand, publicKey, hpkeSeal } from './crypto';
import { padded } from './protocol';
import * as r7 from './trusted-add-auto';
import * as loser from './trusted-add-auto-loser';
import type { Body } from './trusted-add-auto';

export async function buildLoserVectors(route: Body, v: Body) {
  const deviceSeed = '91'.repeat(32), signSeed = '92'.repeat(32), bootstrapSeed = 'cb'.repeat(32);
  const requestPacket = v.hpke.find((h: Body) => h.id === 'ticket_request').packet;
  const device = { ...v.device, id: '93'.repeat(16), key_id: '94'.repeat(16),
    sign_key: hex(await publicKey('Ed25519', unhex(signSeed))), enc_key: hex(await publicKey('X25519', unhex(deviceSeed))) };
  const body = { ...v.ticket_request.body, device, request_id: '95'.repeat(16) };
  const proof = await r7.ticketProof(v.ticket.ticket_key, body);
  const request = await r7.signMessage('ticket-request', body, unhex(signSeed), proof);
  const header = { ...requestPacket.header, request_id: body.request_id };
  const ctx = r7.ticketHpkeContext('request', await r7.hash(v.ticket), header);
  const seal = await hpkeSeal(unhex(v.ticket.bootstrap_enc), ctx.info, ctx.aad, padded({ ...request, proof }, 4096), unhex('96'.repeat(32)));
  const packet = { header, enc: hex(seal.enc), ciphertext: hex(seal.ct) };
  const entries = [requestPacket, packet].map((packet, i) => ({ admission: i + 1, revision: 7, packet_hash: '', packet }));
  for (const entry of entries) entry.packet_hash = await r7.hash(entry.packet);
  const fence = await loser.ticketFence(route, entries);
  const result = await loser.sealTicketRefusal(route, fence, entries, entries[0].packet_hash, entries[1].packet_hash,
    v.ticket, unhex(bootstrapSeed), v.now, unhex('97'.repeat(32)));
  const encoded = async (value: Body) => ({ value, canonical: hex(C(value)), hash: await r7.hash(value) });
  const shared = await dh(unhex(bootstrapSeed), unhex(device.enc_key));
  const salt = await sha(cat(r7.A7('ticket-refusal-salt'), unhex(await r7.hash(v.ticket))));
  const info = cat(r7.A7('ticket-refusal-key'), unhex(entries[1].packet_hash));
  const key = await expand(await extract(salt, shared), info, 32);
  const resultContext = r7.ticketHpkeContext('result', await r7.hash(v.ticket), header);
  return { device_seed: deviceSeed, sign_seed: signSeed, bootstrap_seed: bootstrapSeed, result_ephemeral: '97'.repeat(32),
    authentication: { shared: hex(shared), salt: hex(salt), info: hex(info), key: hex(key),
      input: hex(cat(r7.A7('ticket-refusal-auth'), C(result.plaintext.body))),
      hpke_info: hex(resultContext.info), hpke_aad: hex(resultContext.aad) },
    entries, request, proof, plaintext: await encoded(result.plaintext), store: await encoded(result.store), fence: await encoded(fence),
    frozen_winner_packet_hash: entries[0].packet_hash, projection: { state: 'refused', reason: 'pair_used', terminal: true, member: false },
    milestones: ['both_admitted', 'fence_durable', 'both_validated', 'reservation_and_all_seals_durable',
      'context_durable', 'refusal_stored', 'loser_authenticated_refused'], hosted_qualified: false };
}
