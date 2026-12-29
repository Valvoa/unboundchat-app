// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import type { DeliveryStore } from "../core/store";
import { CoreError } from "../shared/errors";
import type { E2EStore } from "./store";
import { EncryptedMedia } from "./media";

/** Both mailbox routes must publish encrypted manifests, never local URLs.
 * Sealing needs only the local store, so an agent file is accepted while the
 * mailbox session is down and is published with the replayed delivery. */
export function encryptedOutboundMedia(store: E2EStore, core: DeliveryStore, binding: string, mediaId: string) {
  const old = store.get<any>(binding, "outbound_media", mediaId);
  if (old) return old;
  const row = core.db.query<{ descriptor: string; path: string; size: number }, [string, string]>("SELECT descriptor,path,size FROM media WHERE binding_id=? AND id=?").get(binding, mediaId);
  if (!row || !store.get(binding, "list")) throw new CoreError("media_not_found", 404);
  const descriptor = JSON.parse(row.descriptor);
  const prepared = new EncryptedMedia(store, binding).prepare(readFileSync(row.path), descriptor.filename, descriptor.mime);
  const secure = { ...descriptor, mediaId: prepared.manifest.file_id };
  core.db.query("INSERT INTO media VALUES(?,?,?,?,?,?,?)").run(secure.mediaId, binding, JSON.stringify(secure), row.path, row.size, null, null);
  store.put(binding, "outbound_media", mediaId, secure);
  return secure;
}
