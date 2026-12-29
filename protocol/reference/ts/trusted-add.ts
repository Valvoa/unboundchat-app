import { checkProtocolTime, type ProtocolTimestampSource } from "./protocol-time";
import { C, cat, hex, sha, sign, unhex, utf8, verify } from "./crypto";
import { exact, verifyList, type DeviceList, type Device } from "./protocol";
interface Identity { device: Device; signing: Uint8Array }
interface QR { v: 1; url: string; binding: string; mode: "e2e_v1"; pair_id: string; secret: string; issued: number; expires: number; connector_id: string; connector_key_id: string; connector_sign: string; connector_enc: string }
function bytes(v: string, n: number) { if (typeof v !== "string" || !new RegExp(`^[0-9a-f]{${n * 2}}$`).test(v)) throw Error("invalid_shape"); }
function integer(v: number, min = 0) { if (!Number.isSafeInteger(v) || v < min) throw Error("invalid_shape"); }

export interface TrustedInvitation {
  body: { extension: "trusted_add_v1"; qr: QR; owner_key: string; admin: boolean; epoch: number; list_hash: string };
  signature: string;
}
const label = utf8("UnboundChat/trusted_add_v1/invitation\0");
export async function trustedInvitation(qr: QR, list: DeviceList, admin: boolean, self: Identity): Promise<TrustedInvitation> {
  const body: TrustedInvitation["body"] = { extension: "trusted_add_v1", qr, owner_key: list.body.owner_key, admin, epoch: list.body.epoch, list_hash: hex(await sha(C(list))) };
  const invitation = { body, signature: hex(await sign(self.signing, cat(label, C(body)))) };
  await verifyInvitation(invitation, qr.issued, "self");
  return invitation;
}
export async function verifyInvitation(invite: TrustedInvitation, now: number, source: ProtocolTimestampSource = "peer"): Promise<void> {
  exact(invite, ["body", "signature"]);
  const b = invite.body, q = b.qr;
  exact(b, ["extension", "qr", "owner_key", "admin", "epoch", "list_hash"]);
  exact(q, ["v", "url", "binding", "mode", "pair_id", "secret", "issued", "expires", "connector_id", "connector_key_id", "connector_sign", "connector_enc"]);
  if (b.extension !== "trusted_add_v1") throw Error("unsupported_version");
  bytes(b.owner_key, 32); bytes(b.list_hash, 32); bytes(invite.signature, 64);
  integer(b.epoch, 1); if (b.epoch > 1024) throw Error("limit_exceeded");
  if (typeof b.admin !== "boolean" || q.v !== 1 || q.mode !== "e2e_v1") throw Error("invalid_shape");
  bytes(q.pair_id, 16); bytes(q.secret, 32); bytes(q.connector_id, 16); bytes(q.connector_key_id, 16); bytes(q.connector_sign, 32); bytes(q.connector_enc, 32);
  integer(q.issued); integer(q.expires);
  integer(now);
  checkProtocolTime(q.issued, q.expires, now, source, 600000, "pair_expired");
  const url = new URL(q.url);
  if (!/^gw-[a-zA-Z0-9_-]{1,80}$/.test(q.binding) || !["https:", "wss:"].includes(url.protocol) || url.href !== q.url || url.username || url.password || url.search || url.hash || q.url.length > 2048 || C(q).length > 8192 || C(invite).length > 12288) throw Error("invalid_shape");
  if (!await verify(unhex(q.connector_sign), cat(label, C(b)), unhex(invite.signature))) throw Error("invalid_signature");
}
export async function verifyTrustedChain(invite: TrustedInvitation, chain: DeviceList[]): Promise<void> {
  const b = invite.body, q = b.qr;
  if (chain.length !== b.epoch) throw Error("list_rollback");
  let previous: DeviceList | undefined;
  for (const list of chain) {
    await verifyList(list, b.owner_key, previous);
    if (list.body.binding !== q.binding || list.body.connector.id !== q.connector_id || list.body.connector.sign_key !== q.connector_sign) throw Error("untrusted_signer");
    previous = list;
  }
  if (!previous || hex(await sha(C(previous))) !== b.list_hash || previous.body.connector.key_id !== q.connector_key_id || previous.body.connector.enc_key !== q.connector_enc) throw Error("list_rollback");
}

export interface TrustedChainPage { invitation_hash: string; after_epoch: number; lists: DeviceList[]; more: boolean }
export async function trustedChainPage(invite: TrustedInvitation, chain: DeviceList[], after_epoch: number): Promise<TrustedChainPage> {
  await verifyTrustedChain(invite, chain);
  integer(after_epoch);
  if (after_epoch >= invite.body.epoch) throw Error("list_rollback");
  const lists: DeviceList[] = [], invitation_hash = hex(await sha(C(invite)));
  const page = () => ({ invitation_hash, after_epoch, lists, more: after_epoch + lists.length < invite.body.epoch });
  for (const list of chain.slice(after_epoch, after_epoch + 32)) {
    lists.push(list);
    if (C(page()).length > 49152) { lists.pop(); break; }
  }
  if (!lists.length) throw Error("limit_exceeded");
  return page();
}
export async function verifyTrustedPage(invite: TrustedInvitation, after: number, page: TrustedChainPage): Promise<void> {
  exact(page, ["invitation_hash", "after_epoch", "lists", "more"]);
  if (C(page).length > 49152) throw Error("limit_exceeded");
  integer(after);
  if (page.invitation_hash !== hex(await sha(C(invite))) || page.after_epoch !== after || !Array.isArray(page.lists) || !page.lists.length || page.lists.length > 32 || after + page.lists.length > invite.body.epoch || page.more !== (after + page.lists.length < invite.body.epoch)) throw Error("list_rollback");
  for (let i = 0; i < page.lists.length; i++) {
    const current = page.lists[i];
    if (!current || !current.body || typeof current.body !== "object" || Array.isArray(current.body)) throw Error("invalid_shape");
    if (current.body.epoch !== after + i + 1) throw Error("list_rollback");
  }
}
