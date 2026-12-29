// SPDX-License-Identifier: MIT
import type { E2EStore } from "./store";
import type { Header, Identity } from "./wire";
import { canonicalMultipartHead, MULTIPART_SERIES_LIMIT, type MultipartMember } from "../core/multipart";

export interface MultipartPreview {
  preview: string;
  heads: string[];
}

const inRange = (value: number, min: number, max: number) => Number.isInteger(value) && value >= min && value <= max;

/** The array is aligned to original packet indices, including unmarked events. */
export function encodeMultipartPreview(members: readonly (MultipartMember | null)[]): MultipartPreview | null {
  if (members.length > 100) return null;
  const series = new Map<string, number>();
  let marked = 0;
  for (const member of members) {
    if (member === null) continue;
    if (!member || !canonicalMultipartHead(member.head) || !inRange(member.count, 2, 64) ||
        !inRange(member.ordinal, 1, member.count) || !inRange(member.opener, 0, 4095) ||
        !inRange(member.closer, 0, 4095) || !inRange(member.separator, 0, 6) ||
        member.ordinal === 1 && (member.opener !== 0 || member.separator !== 0) ||
        member.ordinal === member.count && member.closer !== 0) return null;
    const known = series.get(member.head);
    if (known !== undefined && known !== member.count) return null;
    series.set(member.head, member.count);
    marked++;
  }
  if (!marked || series.size > MULTIPART_SERIES_LIMIT) return null;
  const heads = [...series.keys()].sort();
  const binary = Buffer.alloc(2 + 17 * heads.length + 6 * marked);
  binary[0] = heads.length;
  binary[1] = marked;
  let offset = 2;
  for (const head of heads) {
    offset += binary.write(head.replaceAll("-", ""), offset, 16, "hex");
    binary[offset++] = series.get(head)!;
  }
  members.forEach((member, index) => {
    if (member === null) return;
    const dictionary = heads.indexOf(member.head);
    const address = (index << 9) | (dictionary << 6) | (member.ordinal - 1);
    const edges = ((member.opener << 20) | (member.closer << 8) | (member.separator << 5)) >>> 0;
    binary.writeUInt16BE(address, offset);
    binary.writeUInt32BE(edges, offset + 2);
    offset += 6;
  });
  return { preview: "uc-multipart/1\n" + binary.toString("base64url"), heads };
}

export function sealAppPacket(
  store: E2EStore,
  binding: string,
  self: Identity,
  packet: { operation: string; request_id: string | null; body: unknown; preview: string | null },
  notify: Header["notify_class"],
  members: (MultipartMember | null)[] | undefined,
  report: (code: string) => void,
) {
  const multipart = members && encodeMultipartPreview(members);
  if (members && !multipart) report("hermes_multipart_invalid_descriptor");
  return store.enqueue(binding, self,
    { kind: "app_v3", scope: null, ...packet, preview: multipart?.preview ?? packet.preview }, notify, multipart?.heads);
}
