// SPDX-License-Identifier: MIT
import { C, canonical, cat, hex, random, sha, unhex } from "./crypto";
import { exact, manifest, mediaFile, mediaOpen, mediaSeal, type MediaManifest } from "./wire";
import { E2EStore } from "./store";
import { WorkflowReceipts } from "./workflows";
import { isV3Contract } from "../../../relay/src/conversation-protocol";
import type { MailboxClient } from "./mailbox";
/** Endpoint staging. Keys, filenames, hashes and decrypted bytes never go to the mailbox. */
export class EncryptedMedia {
  readonly receipts: WorkflowReceipts;
  constructor(readonly store: E2EStore, readonly binding: string) { this.receipts = new WorkflowReceipts(store, binding); }
  prepare(plain: Uint8Array, filename: string, mime: string): {
    manifest: MediaManifest;
    chunks: Uint8Array[];
  } {
    if (plain.length > 104857600)
      throw Error("limit_exceeded");
    const m: MediaManifest = { v: 1, binding: this.binding, epoch: this.store.list(this.binding).body.epoch, file_id: hex(random(16)), key: hex(random(32)), nonce_prefix: hex(random(8)), size: plain.length, chunk_size: 65536, chunks: Math.max(1, Math.ceil(plain.length / 65536)), sha256: hex(sha(plain)), filename, mime };
    const chunks: Uint8Array[] = [];
    this.store.transaction(() => {
      manifest(m);
      this.store.put(this.binding, "media_manifest", m.file_id, m);
      for (let i = 0; i < m.chunks; i++) {
        const chunk = mediaSeal(m, i, plain.slice(i * 65536, Math.min(plain.length, (i + 1) * 65536)));
        this.store.put(this.binding, "media_chunk", `${m.file_id}_${i}`, hex(chunk));
        chunks.push(chunk);
      }
    });
    return { manifest: m, chunks };
  }
  intent(input: any): string {
    return this.store.transaction(() => {
      exact(input, ["mediaActionId", "intent", "manifest"]);
      manifest(input.manifest);
      const intent = input.intent, m = input.manifest;
      if (!intent || !isV3Contract("MediaUploadIntent", { ...intent, size: Math.max(1, Math.min(m.size, 25 * 1024 * 1024)) }) || intent.size !== m.size || intent.declaredSha256 !== m.sha256 || intent.filename !== m.filename || intent.mime !== m.mime)
        throw Error("invalid_shape");
      if (input.manifest.binding !== this.binding || input.manifest.epoch !== this.store.list(this.binding).body.epoch)
        throw Error("stale_epoch");
      const prior = this.store.get<MediaManifest>(this.binding, "media_manifest", input.manifest.file_id);
      if (prior && canonical(prior) !== canonical(input.manifest))
        throw Error("idempotency_conflict");
      const result = this.receipts.mediaIntent(input);
      this.store.put(this.binding, "media_manifest", input.manifest.file_id, input.manifest);
      this.store.put(this.binding, "media_origin", input.manifest.file_id, "app_upload");
      if (!this.store.get(this.binding, "media_upload", input.mediaActionId))
        this.store.put(this.binding, "media_upload", input.mediaActionId, { input, state: "in_progress", verified: false });
      return result;
    });
  }
  isInbound(m: MediaManifest): boolean {
    if (this.store.get(this.binding, "media_origin", m.file_id) === "app_upload") return true;
    // Pre-fix stores already retain the accepted app upload intent.
    return this.store.entries<any>(this.binding, "media_upload").some(row =>
      row.value.input?.manifest?.file_id === m.file_id && canonical(row.value.input.manifest) === canonical(m));
  }
  chunk(file: string, index: number, sealed: Uint8Array): string {
    return this.store.transaction(() => {
      const m = this.store.get<MediaManifest>(this.binding, "media_manifest", file);
      if (!m)
        throw Error("forbidden");
      // Check the tag before any staging write. Full-file release remains a separate gate.
      mediaOpen(m, index, sealed);
      const id = `${file}_${index}`, old = this.store.get<string>(this.binding, "media_chunk", id);
      if (old) {
        if (old !== hex(sealed))
          throw Error("idempotency_conflict");
        return "duplicate";
      }
      this.store.put(this.binding, "media_chunk", id, hex(sealed));
      return "staged";
    });
  }
  complete(file: string): Uint8Array {
    const m = this.store.get<MediaManifest>(this.binding, "media_manifest", file);
    if (!m)
      throw Error("forbidden");
    const chunks: Uint8Array[] = [];
    for (let i = 0; i < m.chunks; i++) {
      const chunk = this.store.get<string>(this.binding, "media_chunk", `${file}_${i}`);
      if (!chunk)
        throw Error("media_incomplete");
      chunks.push(unhex(chunk));
    }
    return mediaFile(m, chunks);
  }
  /** Call inside the transaction that settles the upload or publication. */
  static releaseChunks(store: E2EStore, binding: string, manifest: MediaManifest): void {
    for (let index = 0; index < manifest.chunks; index++)
      store.remove(binding, "media_chunk", `${manifest.file_id}_${index}`);
  }
  status(actionId: string): unknown {
    const row = this.store.get<any>(this.binding, "media_upload", actionId);
    if (!row)
      throw Error("media_not_found");
    return { protocolVersion: 3, type: "media_action_status", gatewayId: this.binding, mediaActionId: actionId, mediaId: row.state === "cancelled" ? null : row.input.manifest.file_id, state: row.state, uploadIntent: row.state === "cancelled" ? null : row.input.intent, sendIntent: row.sendIntent ?? null, verifiedSha256: row.verified ? row.input.manifest.sha256 : null, acceptedResult: row.acceptedResult ?? null };
  }
  async reconcile(actionId: string, mailbox: MailboxClient, current: () => void): Promise<unknown> {
    const row = this.store.get<any>(this.binding, "media_upload", actionId);
    if (!row || row.state === "cancelled" || !mailbox.blob)
      throw Error("media_not_found");
    if (row.state === "committed") return this.status(actionId);
    const m = row.input.manifest as MediaManifest;
    for (let index = 0; index < m.chunks; index++) {
      current();
      if (this.store.get(this.binding, "media_chunk", `${m.file_id}_${index}`))
        continue;
      const sealed = await mailbox.blob("GET", m.file_id, index);
      current();
      if (!sealed)
        throw Error("media_incomplete");
      this.chunk(m.file_id, index, sealed);
    }
    current();
    this.complete(m.file_id);
    this.store.put(this.binding, "media_upload", actionId, { ...row, state: "ready", verified: true });
    return this.status(actionId);
  }
  cancel(actionId: string): unknown {
    return this.store.transaction(() => {
      const row = this.store.get<any>(this.binding, "media_upload", actionId);
      if (!row)
        throw Error("media_not_found");
      if (row.state === "committed")
        throw Error("revision_conflict");
      for (let index = 0; index < row.input.manifest.chunks; index++)
        this.store.remove(this.binding, "media_chunk", `${row.input.manifest.file_id}_${index}`);
      this.store.remove(this.binding, "media_manifest", row.input.manifest.file_id);
      this.store.put(this.binding, "media_upload", actionId, { ...row, state: "cancelled", verified: false });
      return this.status(actionId);
    });
  }
}
