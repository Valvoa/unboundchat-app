// SPDX-License-Identifier: MIT
import type { StockSplit } from "./long-text";

export const MULTIPART_SERIES_LIMIT = 8;
const separators = ["", " ", "\t", "\n", "\r\n", "\n\n", "\r\n\r\n"];
const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;

export interface MultipartMember {
  head: string;
  count: number;
  ordinal: number;
  opener: number;
  closer: number;
  separator: number;
}

export function canonicalMultipartHead(head: unknown): head is string {
  return typeof head === "string" && head.length === 36 && uuid.test(head);
}

/** Use only the shipped splitter's joins. Reconstruct the source before
 * assigning any membership, including checking for a trimmed final suffix. */
export function describeMultipart(head: string, content: string, split: StockSplit): MultipartMember[] | null {
  const count = split.parts.length;
  if (!canonicalMultipartHead(head) || count < 2 || count > 64) return null;
  const members: MultipartMember[] = [];
  const reconstructed: string[] = [];
  for (const [index, part] of split.parts.entries()) {
    const incoming = split.joins[index - 1];
    const opener = incoming?.opener ?? "";
    const closer = split.joins[index]?.closer ?? "";
    const separator = separators.indexOf(incoming?.separator ?? "");
    // The stock joins supply paired fences directly from the same parsed
    // opener and marker. Matching the complete edges also checks the cut
    // offsets: synthetic edges end/start at literal LF or ASCII fence runs.
    if (separator < 0 || opener.length > 4095 || closer.length > 4095 ||
        opener.length + closer.length >= part.length || !part.startsWith(opener) || !part.endsWith(closer)) return null;
    reconstructed.push(separators[separator]!, part.slice(opener.length, part.length - closer.length));
    members.push({ head, count, ordinal: index + 1, opener: opener.length, closer: closer.length, separator });
  }
  return reconstructed.join("") === content ? members : null;
}
