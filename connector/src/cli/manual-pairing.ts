// SPDX-License-Identifier: MIT
import { C, cat, hex, sha, sign, unhex, verify } from "../e2e/crypto";
import { domain } from "../e2e/wire";
import { createIdentity } from "../e2e/pairing";
import { checkSetup } from "../e2e/boot-protocol";
import type { BootInput } from "../e2e/boot-pairing";
import { decodeManualPairingCode } from "../e2e/manual-code";

export type ManualPairingFetch = (url: string, init: RequestInit) => Promise<Response>;

/** Retrieve only public setup. The clipboard secret never goes to the relay. */
export async function manualBootInput(code: string, request: ManualPairingFetch = fetch, now = Date.now()): Promise<BootInput> {
  const started = performance.now();
  const value = await decodeManualPairingCode(code, now);
  const binding = `gw-byoc-${value.operationId}`;
  const self = createIdentity();
  try {
    const body = { connector: self.device, signature: hex(sign(self.signing,
      cat(domain("boot-challenge"), C({ connector: self.device, setup_hash: value.setupHash })))) };
    const response = await request(`${value.origin}/e2e/v1?binding=${binding}`, {
      method: "POST", redirect: "error", signal: AbortSignal.timeout(15000),
      headers: { "content-type": "application/json" },
      body: C({ extension: "boot_pairing_v1", operation: "challenge", body }),
    });
    if (!response.body) throw Error("invalid_shape");
    const reader = response.body.getReader(), parts: Uint8Array[] = []; let length = 0;
    try {
      for (;;) { const next = await reader.read(); if (next.done) break;
        length += next.value.length;
        if (length > 16384) { await reader.cancel(); throw Error("limit_exceeded"); }
        parts.push(next.value);
      }
    } finally { reader.releaseLock(); }
    const reply = JSON.parse(Buffer.concat(parts).toString("utf8"));
    if (!response.ok) {
      const allowed = new Set(["pair_expired", "pair_used", "quota_exceeded", "unauthenticated"]);
      throw Error(allowed.has(reply.error) ? reply.error : "boot_mailbox_rejected");
    }
    const setup = reply.setup;
    checkSetup(setup, now + Math.floor(performance.now() - started));
    if (reply.type !== "boot_challenge" || setup.provider !== "manual" ||
        new URL(setup.url).origin.replace(/^wss:/, "https:") !== value.origin ||
        setup.operation_id !== value.operationId || setup.binding !== binding || setup.expires !== value.expires ||
        hex(sha(C(setup))) !== value.setupHash) throw Error("wrong_origin");
    if (typeof reply.setup_signature !== "string" || !/^[0-9a-f]{128}$/.test(reply.setup_signature) ||
        !verify(unhex(setup.device.sign_key), cat(domain("boot-setup"), C(setup)), unhex(reply.setup_signature))) throw Error("invalid_signature");
    return { setup, setup_signature: reply.setup_signature, secret: value.secret, candidate_token: value.candidateToken };
  } finally { self.signing.fill(0); self.encryption.fill(0); }
}
