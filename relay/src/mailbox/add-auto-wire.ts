// SPDX-License-Identifier: MIT
import { checkRecordHeader, checkTicketPacket as checkPacket6, type RecordHeader } from "./add-code";
import { C, canonical, checkDevice, exact, gateway, hexField, requireThat, uint, type Device } from "./wire";

export const autoEnabled = (env: Env): boolean => env.TRUSTED_ADD_AUTO_ENABLED === "true";
export const MODE = { extension: "trusted_add_auto_v1", revision: 7, confirmation: "bearer_v1", capability: "trusted_add_auto_v1_r7" } as const;
export const P = [...Object.keys(MODE), "group_id"];
interface AutoHeader extends Omit<RecordHeader, "extension" | "revision"> {
  extension: "trusted_add_auto_v1"; revision: 7; confirmation: "bearer_v1"; capability: "trusted_add_auto_v1_r7"; group_id: string;
}
export interface AutoPacket { header: typeof MODE & { group_id: string; origin: string; ticket_id: string; request_id: string }; enc: string; ciphertext: string }
interface AutoRecord { header: AutoHeader; nonce: string; ciphertext: string }
export interface GroupRoute extends typeofMode {
  group_id: string; binding: string; issued: number; expires: number; request_hash: string; requester: Device;
  predecessor_epoch: number; predecessor_hash: string; survivors: Device[];
  r6: { revision: 6; ticket_id: string; pair_id: string; header: RecordHeader };
  r7: { revision: 7; ticket_id: string; pair_id: string; header: AutoHeader };
}
type typeofMode = typeof MODE;
export interface AutoContext extends typeofMode { group_id: string; binding: string; selected_revision: 6 | 7; pair_id: string; offer_hash: string; packet_hash: string; joiner: Device; transcript_hash: string | null }
export interface AutoPlan extends typeofMode { group_id: string; binding: string; plan_id: string; plan_start_hash: string; pair_id: string; offer_hash: string; transcript_hash: string; predecessor_epoch: number; predecessor_hash: string; survivors: { device: Device; proposal_key: string | null }[] }
export function same(a: unknown, b: unknown, code = "idempotency_conflict"): void { requireThat(canonical(a) === canonical(b), code, 409); }
export function mode(v: Record<string, unknown>): void {
  for (const [k, x] of Object.entries(MODE)) requireThat(v[k] === x, "unsupported_version");
  hexField(v.group_id, 16);
}
export function windowShape(v: { issued: unknown; expires: unknown }): void {
  uint(v.issued); uint(v.expires); requireThat(v.expires > v.issued && v.expires - v.issued <= 120000, "pair_expired");
}
function originShape(v: unknown, origin: string): void {
  requireThat(typeof v === "string" && v === origin && v.length <= 2048 && v.startsWith("https://"));
  requireThat(new URL(v).origin === v);
}
function autoHeader(v: unknown, origin: string): asserts v is AutoHeader {
  exact(v, [...P, "origin", "locator", "record_id", "record_salt", "issued", "expires"]); mode(v);
  originShape(v.origin, origin); requireThat(typeof v.locator === "string" && /^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{2}$/.test(v.locator));
  hexField(v.record_id, 16); hexField(v.record_salt, 16); windowShape(v as unknown as AutoHeader);
}
export function autoRecord(v: unknown, origin: string): asserts v is AutoRecord {
  exact(v, ["header", "nonce", "ciphertext"]); autoHeader(v.header, origin); hexField(v.nonce, 12); hexField(v.ciphertext, 16400);
  requireThat(C(v).length <= 40960, "limit_exceeded", 413);
}
export function autoPacket(v: unknown, origin: string, response = false): asserts v is AutoPacket {
  exact(v, ["header", "enc", "ciphertext"]); exact(v.header, [...P, "origin", "ticket_id", "request_id"]); mode(v.header);
  originShape(v.header.origin, origin); hexField(v.header.ticket_id, 16); hexField(v.header.request_id, 16);
  hexField(v.enc, 32); hexField(v.ciphertext, response ? 32784 : 4112);
  requireThat(C(v).length <= (response ? 81920 : 10240), "limit_exceeded", 413);
}
export function groupRoute(v: unknown, origin: string): asserts v is GroupRoute {
  exact(v, [...P, "binding", "issued", "expires", "request_hash", "requester", "predecessor_epoch", "predecessor_hash", "survivors", "r6", "r7"]); mode(v);
  gateway(v.binding); windowShape(v as unknown as GroupRoute); hexField(v.request_hash, 32); checkDevice(v.requester);
  uint(v.predecessor_epoch, 1); hexField(v.predecessor_hash, 32);
  requireThat(Array.isArray(v.survivors) && v.survivors.length >= 1 && v.survivors.length <= 32); v.survivors.forEach(checkDevice);
  const survivors = v.survivors as Device[]; requireThat(survivors.every((d, i) => !i || d.id > survivors[i - 1]!.id));
  same(v.requester, survivors.find(d => d.id === (v.requester as Device).id) ?? null); requireThat(v.requester.admin);
  for (const [key, revision] of [["r6", 6], ["r7", 7]] as const) {
    const s = v[key]; exact(s, ["revision", "ticket_id", "pair_id", "header"]); requireThat(s.revision === revision); hexField(s.ticket_id, 16); hexField(s.pair_id, 16);
    if (revision === 6) checkRecordHeader(s.header, origin); else autoHeader(s.header, origin);
    same([(s.header as RecordHeader).issued, (s.header as RecordHeader).expires], [v.issued, v.expires]);
  }
  const r = v as unknown as GroupRoute; same([r.r6.header.origin, r.r6.header.locator], [r.r7.header.origin, r.r7.header.locator]); same(r.r7.header.group_id, r.group_id);
  for (const k of ["ticket_id", "pair_id"] as const) requireThat(r.r6[k] !== r.r7[k]);
  for (const k of ["record_id", "record_salt"] as const) requireThat(r.r6.header[k] !== r.r7.header[k]);
  requireThat(C(v).length <= 32768, "limit_exceeded", 413);
}
export function contextShape(v: unknown): asserts v is AutoContext {
  exact(v, [...P, "binding", "selected_revision", "pair_id", "offer_hash", "packet_hash", "joiner", "transcript_hash"]); mode(v); gateway(v.binding);
  requireThat(v.selected_revision === 6 || v.selected_revision === 7); hexField(v.pair_id, 16); hexField(v.offer_hash, 32); hexField(v.packet_hash, 32);
  checkDevice(v.joiner); requireThat(!v.joiner.admin); if (v.transcript_hash !== null) hexField(v.transcript_hash, 32);
  requireThat(C(v).length <= 4096, "limit_exceeded", 413);
}
export function planShape(v: unknown): asserts v is AutoPlan {
  exact(v, [...P, "binding", "plan_id", "plan_start_hash", "pair_id", "offer_hash", "transcript_hash", "predecessor_epoch", "predecessor_hash", "survivors"]); mode(v); gateway(v.binding);
  hexField(v.plan_id, 16); hexField(v.plan_start_hash, 32); hexField(v.pair_id, 16); hexField(v.offer_hash, 32); hexField(v.transcript_hash, 32); uint(v.predecessor_epoch, 1); hexField(v.predecessor_hash, 32);
  requireThat(Array.isArray(v.survivors) && v.survivors.length >= 1 && v.survivors.length <= 32);
  v.survivors.forEach(s => { exact(s, ["device", "proposal_key"]); checkDevice(s.device); if (s.proposal_key !== null) hexField(s.proposal_key, 32); });
  const p = v as unknown as AutoPlan; requireThat(p.survivors.every((s, i) => !i || s.device.id > p.survivors[i - 1]!.device.id));
  requireThat(C(v).length <= 16384, "limit_exceeded", 413);
}
export function packetByRevision(v: unknown, origin: string, revision: 6 | 7, response = false): void {
  if (revision === 6) checkPacket6(v, origin, response); else autoPacket(v, origin, response);
}
