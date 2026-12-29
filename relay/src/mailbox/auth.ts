// SPDX-License-Identifier: MIT
import type { VerifiedAccountProof } from "./account-authority";
import type { MailboxStorage } from "./storage";
import { PEER_CLOCK_SKEW_TOLERANCE_MS } from "./clock";
import { authRequire, MailboxAuthError } from "./auth-error";
import { C, canonical, checkDevice, exact, gateway, hexField, members, randomHex, requireThat, uint, verify, type AuthChallenge, type AuthFrame, type Device, type SignedList } from "./wire";
export interface Provisioning { binding: string; connector: Device; expires: number; accountId?: string }
export interface Principal { subject: string; binding: string; endpoint: string; expires: number; accountProof?: VerifiedAccountProof }
export interface Session extends Omit<Principal, "accountProof"> { id: string; connection: string; origin: string; epoch: number; listHash: string; provider: "device-key" | "supabase" }
export interface Registry { provisional: Provisioning; list?: SignedList; hash?: string }
export type Operation = "register" | "publish" | "fetch" | "erase" | "blob";
export interface AuthProvider {
  challenge(origin: string, binding: string, endpoint: string): Promise<AuthChallenge>;
  verify(frame: AuthFrame, now: number): Promise<Principal>;
  authorize(principal: Principal, operation: Operation, binding: string): Promise<boolean>;
}
export type AccountAdmission = (token: string, binding: string, accountId: string) => Promise<VerifiedAccountProof | boolean>;
export function registry(store: MailboxStorage): Registry {
  const result = store.get<Registry>("registry"); authRequire(!store.get("deleted") && result, "registry_unavailable"); return result;
}
export function endpointKey(current: Registry, endpoint: string, now: number): string {
  if (current.list) {
    const device = members(current.list).find(d => d.id === endpoint);
    authRequire(device, "device_not_member"); return device.sign_key;
  }
  authRequire(current.provisional.expires > now, "provisioning_expired");
  authRequire(current.provisional.connector.id === endpoint, "provisional_connector_required");
  return current.provisional.connector.sign_key;
}
export function tlsOrigin(value: string): void {
  requireThat(typeof value === "string" && value.length <= 2048);
  let url: URL;
  try { url = new URL(value); } catch (error) { throw new Error("invalid_origin"); }
  requireThat(url.protocol === "https:" && url.origin === value && !url.username && !url.password);
}
/** Manual pairing codes live 10 minutes; boot pairing passes its own window. */
export const PROVISIONING_WINDOW_MS = 10 * 60_000;
export function checkProvisioning(value: Provisioning, now: number, windowMs = PROVISIONING_WINDOW_MS): void {
  exact(value, value.accountId === undefined ? ["binding", "connector", "expires"] : ["binding", "connector", "expires", "accountId"]);
  gateway(value.binding); checkDevice(value.connector); requireThat(!value.connector.admin); uint(value.expires);
  // Provisioning retains the peer's expiry, including bounded future issuance.
  requireThat(value.expires > now && value.expires <= now + windowMs + PEER_CLOCK_SKEW_TOLERANCE_MS, "pair_expired");
  requireThat(value.accountId === undefined || (typeof value.accountId === "string" && value.accountId.length > 0 && value.accountId.length <= 200));
}
// Pending proof work has a separate budget from authenticated connections.
export const PENDING_AUTH_BINDING_LIMIT = 16;
export const PENDING_AUTH_ENDPOINT_LIMIT = 2;
export class DeviceKeyAuthProvider implements AuthProvider {
  constructor(protected readonly store: MailboxStorage, protected readonly now: () => number = Date.now) {}
  async challenge(origin: string, binding: string, endpoint: string): Promise<AuthChallenge> {
    tlsOrigin(origin); gateway(binding); hexField(endpoint, 16);
    const current = registry(this.store), now = this.now();
    authRequire(current.provisional.binding === binding, "binding_mismatch", "forbidden", 403); endpointKey(current, endpoint, now);
    return this.store.transaction(() => {
      // Replacing old unproved work keeps a spoofed endpoint from locking its
      // real key holder out until expiry. Never retire authenticated sessions.
      const pending = this.store.scan<AuthChallenge>("challenge:", 65)
        .sort((a, b) => a.value.issued - b.value.issued || a.key.localeCompare(b.key));
      const retire = (row: typeof pending[number], reason: string) => {
        this.store.delete(row.key); pending.splice(pending.indexOf(row), 1);
        console.log(JSON.stringify({ code: "mailbox.auth.pending_retired", reason, count: 1 }));
      };
      for (const row of [...pending]) if (row.value.expires <= now) retire(row, "expired");
      const endpointRows = pending.filter(row => row.value.binding === binding && row.value.endpoint === endpoint);
      while (endpointRows.length >= PENDING_AUTH_ENDPOINT_LIMIT) retire(endpointRows.shift()!, "endpoint_limit");
      while (pending.length >= PENDING_AUTH_BINDING_LIMIT) retire(pending[0]!, "binding_limit");
      const body: AuthChallenge = { v: 1, origin, binding, endpoint, nonce: randomHex(32), issued: now, expires: now + 60000 };
      this.store.put(`challenge:${body.nonce}`, body, body.expires); return body;
    });
  }
  async verify(frame: AuthFrame, now: number): Promise<Principal> {
    exact(frame, ["type", "provider", "challenge", "signature", "token"]);
    authRequire(frame.type === "auth" && frame.provider === "device-key" && frame.token === null, "provider_invalid");
    return this.verifyProof(frame, now);
  }
  protected async verifyProof(frame: AuthFrame, now: number): Promise<Principal> {
    exact(frame.challenge, ["v", "origin", "binding", "endpoint", "nonce", "issued", "expires"]);
    const c = frame.challenge; hexField(c.nonce, 32); hexField(c.endpoint, 16); gateway(c.binding); tlsOrigin(c.origin); uint(c.issued); uint(c.expires);
    authRequire(c.v === 1 && c.issued <= now && c.expires > now && c.expires > c.issued && c.expires - c.issued <= 60000, "challenge_expired");
    const before = registry(this.store), key = endpointKey(before, c.endpoint, now);
    this.store.transaction(() => {
      authRequire(canonical(this.store.get(`challenge:${c.nonce}`) ?? null) === canonical(c), "challenge_replayed");
      this.store.delete(`challenge:${c.nonce}`);
    });
    try { await verify(key, "transport-auth", c, frame.signature); }
    catch (error) { throw new MailboxAuthError("signature_invalid", "invalid_envelope", 400); }
    const after = registry(this.store);
    authRequire(c.expires > this.now(), "challenge_expired");
    authRequire(after.hash === before.hash && endpointKey(after, c.endpoint, this.now()) === key, "membership_changed");
    return { subject: c.endpoint, binding: c.binding, endpoint: c.endpoint, expires: this.now() + 600000 };
  }
  async authorize(principal: Principal, operation: Operation, binding: string): Promise<boolean> {
    const current = registry(this.store);
    if (principal.expires <= this.now() || principal.binding !== binding || current.provisional.binding !== binding) return false;
    endpointKey(current, principal.endpoint, this.now());
    return current.list !== undefined || (operation === "register" && current.provisional.connector.id === principal.endpoint);
  }
}
/** Hosted bearer admission adds account entitlement; it never adds list authority. */
export class SupabaseAuthProvider extends DeviceKeyAuthProvider {
  constructor(store: MailboxStorage, private readonly admission: AccountAdmission, now: () => number = Date.now) { super(store, now); }
  override async verify(frame: AuthFrame, now: number): Promise<Principal> {
    exact(frame, ["type", "provider", "challenge", "signature", "token"]);
    authRequire(frame.type === "auth" && frame.provider === "supabase" && typeof frame.token === "string" && C(frame.token).length <= 8194, "provider_invalid");
    const before = registry(this.store), accountId = before.provisional.accountId;
    const principal = await this.verifyProof(frame, now);
    const verified = accountId && await this.admission(frame.token, before.provisional.binding, accountId);
    authRequire(verified, "account_rejected");
    authRequire(registry(this.store).provisional.accountId === accountId, "account_rejected");
    return { ...principal, subject: typeof verified === "object" ? verified.accountId : accountId,
      ...(typeof verified === "object" ? { accountProof: verified } : {}) };
  }
}
