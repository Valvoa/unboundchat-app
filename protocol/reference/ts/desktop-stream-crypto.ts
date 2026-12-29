// SPDX-License-Identifier: MIT
// Use the connector's already-vector-tested Phase 2 AES-GCM / RFC 9180 primitives.
// This also keeps Bun/Node key handling identical in the executable reference and endpoint.
export { C, aesOpen, aesSeal, cat, expand, extract, hex, hpkeOpen, parseCanonical, publicKey, random, sha, sign, unhex, utf8, verify } from '../../../connector/src/e2e/crypto';
import { aesSeal, hpkeContext, publicKey, random } from '../../../connector/src/e2e/crypto';
/** Fixed ephemeral seeds are public vector inputs only; live calls use random(32). */
export function hpkeSeal(recipient: Uint8Array, info: Uint8Array, aad: Uint8Array, plain: Uint8Array, ephemeral = random(32)) {
  const enc = publicKey('X25519', ephemeral), context = hpkeContext(ephemeral, recipient, enc, recipient, info);
  try { return { enc, ct: aesSeal(context.key, context.nonce, aad, plain) }; }
  finally { context.key.fill(0); context.secret.fill(0); context.shared.fill(0); ephemeral.fill(0); }
}
