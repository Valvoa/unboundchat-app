// SPDX-License-Identifier: MIT
import { abuseBucketSelectionIsCurrent, deriveGuestNetworkNames, selectAbuseBucketKeys } from "../crypto";
import { cloudLog } from "../grants/cloud-plan";
import { GUEST_PROOF_LIFETIME_MS, GUEST_PROOF_MAX_BYTES } from "../limits";
import { BootPairingMailbox, type BootAdmission } from "./boot-pairing";
import { type BootGrantScope, type DevicePrincipal } from "./boot-grants";
import { MemoryMailboxStorage } from "./storage";
import { boundedBody, canonical, decode, digest, exact, hexField, MailboxError, requireThat, verify } from "./wire";

export interface VerifiedBootAdmission { principal: DevicePrincipal; admission: BootAdmission }
let observedMode: string | undefined;
export function guestAdmissionMode(env: Env): "on" | "off" {
  const mode = env.GUEST_ADMISSION_MODE === "on" ? "on" : "off";
  if (observedMode !== mode) { observedMode = mode; cloudLog("guest_admission", "observed", { mode }); }
  if (env.GUEST_ADMISSION_MODE !== undefined && !["on", "off"].includes(env.GUEST_ADMISSION_MODE)) cloudLog("guest_admission", "degraded", { errorType: "ConfigurationError", errorCode: "guest_admission_mode_invalid" });
  return mode;
}
export async function verifyBootProof(request: Request, body: Uint8Array, now = Date.now()): Promise<{ principal: DevicePrincipal; nonce: string }> {
  try {
    const header = request.headers.get("x-unbound-boot-proof");
    requireThat(header && header.length <= GUEST_PROOF_MAX_BYTES && /^[A-Za-z0-9_-]+$/.test(header));
    const bytes = Uint8Array.from(atob(header.replace(/-/g, "+").replace(/_/g, "/")), c => c.charCodeAt(0));
    requireThat(btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "") === header);
    const proof = decode(bytes, GUEST_PROOF_MAX_BYTES);
    exact(proof, ["v", "method", "url", "body_sha256", "admission_key", "time", "nonce", "signature"]);
    hexField(proof.admission_key, 32); hexField(proof.body_sha256, 32); hexField(proof.nonce, 16); hexField(proof.signature, 64);
    requireThat(proof.v === 1 && proof.method === "POST" && request.method === "POST" && proof.url === request.url && Number.isSafeInteger(proof.time) && Math.abs(now - (proof.time as number)) <= GUEST_PROOF_LIFETIME_MS && proof.body_sha256 === await digest(body));
    const { signature, ...unsigned } = proof;
    await verify(proof.admission_key, "boot-admission", unsigned, signature);
    return { principal: { kind: "device", key: proof.admission_key }, nonce: proof.nonce };
  } catch (error) { throw new MailboxError("boot_proof_invalid", 401); }
}
/** Only invoked by Worker ingress, never from caller-controlled forwarding headers. */
export async function admitGuestBoot(request: Request, binding: string, env: Env): Promise<VerifiedBootAdmission> {
  const started = Date.now();
  cloudLog("guest_admission", "started");
  try {
    requireThat(guestAdmissionMode(env) === "on", "guest_admission_disabled", 403);
    const url = new URL(request.url);
    requireThat(url.protocol === "https:" && [...url.searchParams.keys()].join(",") === "binding", "boot_proof_invalid", 401);
    requireThat((request.headers.get("x-unbound-boot-proof")?.length ?? 0) <= GUEST_PROOF_MAX_BYTES, "boot_proof_invalid", 401);
    const bytes = await boundedBody(request.clone(), 160000);
    const { principal, nonce } = await verifyBootProof(request, bytes);
    const device = env.ABUSE_GUARD.getByName(`boot-device:${principal.key}`);
    const replay = await device.guestNonce(principal, nonce);
    if (!replay.ok) throw new MailboxError(replay.code, replay.status);
    requireThat(replay.accepted, "boot_proof_replayed", 409);
    const value = decode(bytes);
    const selection = selectAbuseBucketKeys(env);
    const networks = await deriveGuestNetworkNames(selection, request.headers.get("cf-connecting-ip"));
    requireThat(abuseBucketSelectionIsCurrent(selection, env), "temporarily_unavailable", 503);
    let admission: BootAdmission | undefined;
    // Apply the existing setup shape/signature checks before creating a binding
    // object. The binding repeats them against its real state after forwarding.
    await new BootPairingMailbox(new MemoryMailboxStorage()).request(value, new URL(request.url).origin, async scope => {
      requireThat(scope.binding === binding, "invalid_shape");
      const fullScope: BootGrantScope = { ...scope, principal };
      const operation = await digest(new TextEncoder().encode(canonical(fullScope)));
      const grant = (value as { operation: string; body: { grant?: string } }).operation === "reserve" ? (value as { body: { grant: string } }).body.grant : undefined;
      const prepared = await device.prepareGuestPermit(fullScope, operation, networks, grant);
      if (!prepared.ok) throw new MailboxError(prepared.code, prepared.status);
      // Use the first request's buckets, even after roaming or key rotation.
      for (const network of prepared.permit.networks) {
        const result = await env.ABUSE_GUARD.getByName(network.name).guestNetworkPermit(network.name, operation, network.prefix);
        if (!result.ok) throw new MailboxError(result.code, result.status);
      }
      const global = await env.ABUSE_GUARD.getByName("guest-global:v1").guestGlobalPermit(operation);
      if (!global.ok) throw new MailboxError(global.code, global.status);
      requireThat(abuseBucketSelectionIsCurrent(selection, env), "temporarily_unavailable", 503);
      if (grant === undefined) {
        const issued = await device.mintBootGrant(fullScope);
        if (!issued.ok) throw new MailboxError(issued.code, issued.status);
        admission = { principal, candidateHash: "", grant: issued.grant, candidate_token: issued.candidate_token };
      } else {
        const consumed = await device.consumeBootGrant({ ...fullScope, check_only: true }, grant);
        if (!consumed.ok) throw new MailboxError(consumed.code, consumed.status);
        await device.consumeGuestPermit(fullScope, operation);
        admission = { principal, candidateHash: consumed.candidateHash };
      }
      return admission;
    }, principal);
    requireThat(admission, "boot_proof_invalid", 401);
    cloudLog("guest_admission", "ok", { elapsedMs: Date.now() - started });
    return { principal, admission };
  } catch (error) {
    const failure = error instanceof MailboxError ? error : new MailboxError("temporarily_unavailable", 503);
    cloudLog("guest_admission", "failed", { errorType: "MailboxError", errorCode: failure.code, elapsedMs: Date.now() - started });
    throw failure;
  }
}
