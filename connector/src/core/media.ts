// SPDX-License-Identifier: MIT
import { closeSync, fsyncSync, openSync, readFileSync, readdirSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { AckRequest, MediaDisposition, MediaActionStatus, MediaMetadata, ScopedQuery, SendMediaAction } from "../../../relay/src/conversation-protocol";
import { isV3Contract } from "../../../relay/src/conversation-protocol";
import { MAX_MEDIA_PLAINTEXT_BYTES, MAX_MEDIA_FILENAME_BYTES, MAX_MEDIA_FILENAME_SCALARS, MAX_MEDIA_MIME_BYTES } from "../../../relay/src/limits";
import { DeliveryStore, type MediaRow } from "./store";
import { CoreError, requireValue } from "../shared/errors";
import { hash, privateDir, privateFile } from "../shared/security";
import { mediaKind, mediaMime } from "../shared/media-validation";
import { stableJson } from "../shared/wire";
import { manifest as checkManifest, type MediaManifest } from "../e2e/wire";
type Descriptor = MediaMetadata["media"];
export class MediaService {
  private active = 0;
  private origin = "";
  private readonly dir: string;
  constructor(readonly store: DeliveryStore) {
    this.dir = join(store.dataDir, "media");
    privateDir(this.dir);
    this.cleanup();
  }
  /** SQL revocation commits first. Orphan unlink is safe to retry after a crash. */
  cleanup(): void {
    for (const name of readdirSync(this.dir)) {
      if (!/^(?:[0-9a-f-]{36}|[0-9a-f]{32})\.blob$/.test(name))
        continue;
      const path = join(this.dir, name);
      if (!this.store.db.query("SELECT 1 FROM media WHERE path=?").get(path))
        unlinkSync(path);
      else
        privateFile(path);
    }
  }
  deleteConversation(id: string, conversationId: string): void {
    const rows = this.store.db.query<{
      id: string;
    }, [
        string,
        string
      ]>("SELECT DISTINCT json_extract(json,'$.metadata.media.mediaId') AS id FROM events WHERE binding_id=? AND conversation_id=? AND json_extract(json,'$.metadata.contentKind')='media'").all(id, conversationId);
    const uploads = this.store.db.query<{
      id: string;
      json: string;
    }, [
        string
      ]>("SELECT id,json FROM receipts WHERE binding_id=? AND scope='media'").all(id);
    for (const upload of uploads) {
      const status = this.store.receiptValue<MediaActionStatus>(id, "media", upload.id, upload.json);
      if (status.uploadIntent?.conversationId !== conversationId) continue;
      if (status.mediaId)
        rows.push({ id: status.mediaId });
      // Keep only receipt identity/fingerprint; captions and names are content.
      const cancelled = {
        protocolVersion: 3, type: "media_action_status", gatewayId: id, mediaActionId: upload.id, mediaId: null, state: "cancelled", uploadIntent: null, sendIntent: null, verifiedSha256: null, acceptedResult: null, ownerDeviceId: status.uploadIntent?.deviceId, ownerGeneration: status.uploadIntent?.deviceGeneration
      };
      this.store.writeReceiptValue(id, "media", upload.id, cancelled);
    }
    for (const row of rows) {
      const shared = this.store.db.query("SELECT 1 FROM events WHERE binding_id=? AND conversation_id<>? AND json_extract(json,'$.metadata.media.mediaId')=? LIMIT 1").get(id, conversationId, row.id);
      if (!shared)
        this.store.db.query("DELETE FROM media WHERE binding_id=? AND id=?").run(id, row.id);
    }
  }
  setOrigin(origin: string) {
    this.origin = origin;
  }
  /** Quotas count stored files, not rows: an encrypted agent file keeps its
   * stock row and its outbound manifest row, which share one path and size. */
  private storedObjects(bindingId: string): number {
    return (this.store.db.query("SELECT COUNT(DISTINCT path) AS n FROM media WHERE binding_id=?").get(bindingId) as { n: number }).n;
  }
  private storedBytes(): number {
    return (this.store.db.query("SELECT COALESCE(SUM(size),0) AS n FROM (SELECT MAX(size) AS size FROM media GROUP BY path)").get() as { n: number }).n;
  }
  /** No HTTP header/UUID conversion: these bytes passed the E2E full-file gate. */
  adoptVerified(id: string, scope: ScopedQuery, actionId: string, intent: any, manifest: MediaManifest, bytes: Uint8Array): string {
    checkManifest(manifest);
    this.validateName(manifest.filename, manifest.mime);
    requireValue(manifest.binding === id && bytes.length === manifest.size && hash(bytes) === manifest.sha256, "media_integrity_failed");
    requireValue(intent.deviceId === scope.deviceId && intent.deviceGeneration === scope.deviceGeneration && intent.channelId === this.store.binding(id).root_id, "media_forbidden", 403);
    mediaKind(intent.mediaKind, manifest.mime);
    const fingerprint = hash(stableJson({ intent, manifest }));
    return this.store.transaction(() => {
      const old = this.store.receipt<MediaActionStatus>(id, "media", actionId, fingerprint);
      if (old) return old.value.mediaId!;
      requireValue(this.storedObjects(id) < this.store.limits.maxMediaObjects && this.storedBytes() + bytes.length <= this.store.limits.maxMediaBytes, "media_storage_overflow", 507);
      const path = join(this.dir, manifest.file_id + ".blob");
      // A prior crash may have left the fully fsynced orphan file.
      writeFileSync(path, bytes, { mode: 0o600 });
      const fd = openSync(path, "r"), directory = openSync(this.dir, "r");
      try { fsyncSync(fd); fsyncSync(directory); } finally { closeSync(fd); closeSync(directory); }
      const descriptor: Descriptor = { mediaId: manifest.file_id, kind: intent.mediaKind, filename: manifest.filename, mime: manifest.mime, size: manifest.size, sha256: manifest.sha256 };
      this.store.db.query("INSERT INTO media VALUES(?,?,?,?,?,?,?)").run(manifest.file_id, id, JSON.stringify(descriptor), path, bytes.length, actionId, fingerprint);
      this.store.saveReceipt(id, "media", actionId, fingerprint, { protocolVersion: 3, type: "media_action_status", gatewayId: id, mediaActionId: actionId, mediaId: manifest.file_id, state: "ready", uploadIntent: intent, sendIntent: null, verifiedSha256: manifest.sha256, acceptedResult: null }, 201);
      return manifest.file_id;
    });
  }
  stockUrl(id: string) {
    return `${this.origin}/relay/media/${id}`;
  }
  get(id: string, bindingId: string): MediaRow {
    const row = this.store.db.query<MediaRow, [
      string,
      string
    ]>("SELECT * FROM media WHERE id=? AND binding_id=?").get(id, bindingId);
    requireValue(row, "media_not_found", 404);
    return row;
  }
  descriptor(row: MediaRow): Descriptor {
    return JSON.parse(row.descriptor);
  }
  private validateName(filename: string, mime: string) {
    requireValue(filename !== "." && filename !== ".." && [...filename].length > 0 && [...filename].length <= MAX_MEDIA_FILENAME_SCALARS && Buffer.byteLength(filename) <= MAX_MEDIA_FILENAME_BYTES && !/[\x00-\x1f\x7f/\\]/.test(filename), "invalid_media_filename");
    requireValue(mime.length <= MAX_MEDIA_MIME_BYTES && /^[a-z0-9!#$&^_.+-]+\/[a-z0-9!#$&^_.+-]+$/.test(mime), "invalid_media_type", 415);
  }
  private async bytes(request: Request, allowUnknownLength = false): Promise<Uint8Array> {
    const declared = request.headers.get("content-length");
    requireValue(declared === null ? allowUnknownLength : /^[1-9][0-9]*$/.test(declared), "invalid_media_size");
    const size = declared === null ? MAX_MEDIA_PLAINTEXT_BYTES : Number(declared);
    requireValue(size <= MAX_MEDIA_PLAINTEXT_BYTES, "media_too_large", 413);
    requireValue(request.body, "invalid_media_size");
    const reader = request.body.getReader(), parts: Uint8Array[] = [];
    let total = 0;
    try {
      while (true) {
        const chunk = await reader.read();
        if (chunk.done)
          break;
        total += chunk.value.length;
        requireValue(total <= MAX_MEDIA_PLAINTEXT_BYTES && total <= size, "media_too_large", 413);
        parts.push(chunk.value);
      }
    }
    catch (error) {
      await reader.cancel();
      throw error;
    }
    finally {
      reader.releaseLock();
    }
    requireValue(total > 0 && (declared === null || total === size), "media_size_mismatch");
    return Buffer.concat(parts, total);
  }
  private async save(bindingId: string, request: Request, filename: string, mime: string, kind: Descriptor["kind"], uploadKey: string | null, fingerprint: string | null, expectedHash?: string, revalidate?: () => void, allowUnknownLength = false, slotHeld = false): Promise<MediaRow> {
    this.validateName(filename, mime);
    const declared = Number(request.headers.get("content-length") ?? 0);
    const retained = this.storedBytes();
    const replay = uploadKey && this.store.db.query("SELECT 1 FROM media WHERE binding_id=? AND upload_key=?").get(bindingId, uploadKey);
    requireValue(replay || retained + Math.min(declared, MAX_MEDIA_PLAINTEXT_BYTES) <= this.store.limits.maxMediaBytes, "media_storage_overflow", 507);
    if (!slotHeld) {
      requireValue(this.active < 2, "media_busy", 429);
      this.active++;
    }
    let createdPath: string | null = null;
    try {
      const bytes = await this.bytes(request, allowUnknownLength), sha256 = hash(bytes);
      requireValue(expectedHash === undefined || expectedHash === sha256, "media_hash_mismatch");
      return this.store.transaction(() => {
        this.store.binding(bindingId);
        revalidate?.();
        if (uploadKey) {
          const existing = this.store.db.query<MediaRow, [
            string,
            string
          ]>("SELECT * FROM media WHERE binding_id=? AND upload_key=?").get(bindingId, uploadKey);
          if (existing) {
            requireValue(existing.fingerprint === fingerprint && this.descriptor(existing).sha256 === sha256, "idempotency_conflict", 409);
            return existing;
          }
        }
        requireValue(this.storedObjects(bindingId) < this.store.limits.maxMediaObjects && this.storedBytes() + bytes.length <= this.store.limits.maxMediaBytes, "media_storage_overflow", 507);
        const id = crypto.randomUUID(), path = join(this.dir, id + ".blob");
        const descriptor: Descriptor = {
          mediaId: id, kind, mime, filename, size: bytes.length, sha256
        };
        const fd = openSync(path, "wx", 0o600);
        createdPath = path;
        try {
          writeFileSync(fd, bytes);
          fsyncSync(fd);
        }
        finally {
          closeSync(fd);
        }
        // Persist the directory entry before acknowledging SQL's reference to it.
        const directory = openSync(this.dir, "r");
        try {
          fsyncSync(directory);
        }
        finally {
          closeSync(directory);
        }
        const row: MediaRow = {
          id, binding_id: bindingId, descriptor: JSON.stringify(descriptor), path, size: bytes.length, upload_key: uploadKey, fingerprint
        };
        this.store.db.query("INSERT INTO media(id,binding_id,descriptor,path,size,upload_key,fingerprint) VALUES(?,?,?,?,?,?,?)").run(id, bindingId, row.descriptor, path, bytes.length, uploadKey, fingerprint);
        this.store.log("media_committed", bytes.length);
        return row;
      });
    }
    catch (error) {
      if (createdPath)
        unlinkSync(createdPath);
      throw error;
    }
    finally {
      if (!slotHeld) this.active--;
    }
  }
  /** Contract §4 source_url (b): fetch public HTTP media with no bearer or
   * cookies. All tests use a separate loopback server. Never hold SQL over I/O.
   */
  async importStock(id: string, requestId: string, fingerprint: string, source: URL, kind: Descriptor["kind"], filename: string, revalidate: () => void, cancellation?: AbortSignal): Promise<string> {
    const uploadKey = `stock:${requestId}`;
    const existing = this.store.db.query<MediaRow, [string, string]>("SELECT * FROM media WHERE binding_id=? AND upload_key=?").get(id, uploadKey);
    if (existing) {
      requireValue(existing.fingerprint === fingerprint, "idempotency_conflict", 409);
      revalidate(); return existing.id;
    }
    requireValue(this.active < 2, "media_busy", 429);
    this.active++;
    let response: Response | undefined;
    try {
      let url = source;
      const signal = cancellation ? AbortSignal.any([cancellation, AbortSignal.timeout(20_000)]) : AbortSignal.timeout(20_000);
      for (let hop = 0; hop <= 3; hop++) {
        requireValue(["http:", "https:"].includes(url.protocol) && !url.username && !url.password && !url.hash, "unsupported_media_source");
        response = await fetch(url, { redirect: "manual", credentials: "omit", headers: { "accept-encoding": "identity" }, signal });
        revalidate();
        if (response.status < 300 || response.status >= 400) break;
        const next = response.headers.get("location");
        requireValue(next && hop < 3, "media_redirect_limit", 422);
        await response.body?.cancel(); url = new URL(next, url);
      }
      requireValue(response?.ok && response.body, "media_source_unavailable", 503);
      const mime = mediaMime(response.headers.get("content-type") ?? "application/octet-stream");
      mediaKind(kind, mime);
      const headers = new Headers({ "content-type": mime });
      const encoding = response.headers.get("content-encoding");
      const length = encoding && encoding !== "identity" ? null : response.headers.get("content-length");
      if (length !== null) headers.set("content-length", length);
      const request = new Request(source.href, { method: "POST", headers, body: response.body });
      const row = await this.save(id, request, filename, mime, kind, uploadKey, fingerprint, undefined, revalidate, true, true);
      return row.id;
    } catch (error) {
      if (response?.body && !response.body.locked) await response.body.cancel();
      if (error instanceof CoreError) throw error;
      if (cancellation?.aborted) throw new CoreError("connection_changed", 409);
      throw new CoreError(error instanceof Error && ["TimeoutError", "AbortError"].includes(error.name) ? "media_source_timed_out" : "media_source_unavailable", 503);
    } finally { this.active--; }
  }
  /** Contract §4; gateway/relay/media.py RelayMediaClient.upload/download. */
  async uploadStock(id: string, request: Request): Promise<Response> {
    const mime = mediaMime(request.headers.get("content-type") ?? "application/octet-stream");
    const filename = request.headers.get("x-media-filename") ?? "attachment";
    const row = await this.save(id, request, filename, mime, "document", null, null);
    return Response.json({ id: row.id, size: row.size });
  }
  downloadStock(bindingId: string, id: string): Response {
    return this.response(this.get(id, bindingId));
  }
  response(row: MediaRow): Response {
    const descriptor = this.descriptor(row), bytes = readFileSync(row.path);
    requireValue(bytes.length === descriptor.size && hash(bytes) === descriptor.sha256, "media_integrity_failed", 503);
    return new Response(bytes, {
      headers: {
        "content-type": descriptor.mime, "content-length": String(descriptor.size), "cache-control": "no-store", "x-content-type-options": "nosniff"
      }
    });
  }
  async uploadApp(id: string, scope: ScopedQuery, request: Request, revalidate: () => void): Promise<{
    first: boolean;
    value: MediaActionStatus;
  }> {
    const headers = Object.fromEntries(["x-hermes-channel-id", "x-hermes-conversation-id", "x-client-message-id", "x-media-action-id", "x-media-kind", "content-type", "content-length", "x-media-sha256", "x-media-filename-utf8"].map(key => [key, request.headers.get(key)]));
    requireValue(!request.headers.has("x-media-filename") && isV3Contract("UploadHeaders", headers), "invalid_media_headers");
    const channelId = headers["x-hermes-channel-id"]!, conversationId = headers["x-hermes-conversation-id"]!, actionId = headers["x-media-action-id"]!;
    requireValue(channelId === this.store.binding(id).root_id, "conversation_not_found", 404);
    const existing = this.store.db.query("SELECT 1 FROM conversations WHERE binding_id=? AND id=?").get(id, conversationId);
    if (existing)
      this.store.conversation(id, conversationId);
    const name = Buffer.from(headers["x-media-filename-utf8"]!, "base64url");
    requireValue(name.toString("base64url") === headers["x-media-filename-utf8"], "invalid_media_filename");
    let filename: string;
    try {
      filename = new TextDecoder("utf-8", { fatal: true, ignoreBOM: true }).decode(name);
    }
    catch (error) {
      throw new CoreError("invalid_media_filename");
    }
    mediaKind(headers["x-media-kind"]!, headers["content-type"]!);
    const fingerprint = hash(stableJson({ headers, deviceId: scope.deviceId, generation: scope.deviceGeneration }));
    const prior = this.store.receipt<MediaActionStatus>(id, "media", actionId, fingerprint);
    if (prior?.value.state === "cancelled") {
      await request.body?.cancel();
      return { first: false, value: this.status(id, scope, actionId) };
    }
    const row = await this.save(id, request, filename, headers["content-type"]!, headers["x-media-kind"]! as Descriptor["kind"], actionId, fingerprint, headers["x-media-sha256"]!, () => {
      revalidate();
      if (this.store.db.query("SELECT 1 FROM conversations WHERE binding_id=? AND id=?").get(id, conversationId))
        this.store.conversation(id, conversationId);
    });
    let first = false;
    this.store.transaction(() => {
      revalidate();
      const current = this.store.db.query("SELECT 1 FROM conversations WHERE binding_id=? AND id=?").get(id, conversationId);
      if (current)
        this.store.conversation(id, conversationId);
      const status: MediaActionStatus = {
        protocolVersion: 3, type: "media_action_status", gatewayId: id, mediaActionId: actionId, mediaId: row.id, state: "ready", uploadIntent: {
          accountGeneration: scope.deviceGeneration, gatewayGeneration: scope.deviceGeneration, deviceId: scope.deviceId, deviceGeneration: scope.deviceGeneration, channelId, conversationId, clientMessageId: headers["x-client-message-id"]!, direction: "app_to_hermes", mediaKind: this.descriptor(row).kind, mime: this.descriptor(row).mime, filename, size: row.size, declaredSha256: headers["x-media-sha256"]!
        }, sendIntent: null, verifiedSha256: this.descriptor(row).sha256, acceptedResult: null
      };
      const saved = this.store.receipt<MediaActionStatus>(id, "media", actionId, fingerprint);
      if (!saved) {
        this.store.saveReceipt(id, "media", actionId, fingerprint, status, 201);
        first = true;
      }
    });
    return { first, value: this.status(id, scope, actionId) };
  }
  status(id: string, scope: ScopedQuery, actionId: string): MediaActionStatus {
    const row = this.store.db.query<{
      json: string;
    }, [
        string,
        string
      ]>("SELECT json FROM receipts WHERE binding_id=? AND scope='media' AND id=?").get(id, actionId);
    requireValue(row, "media_action_not_found", 404);
    const stored: MediaActionStatus & {
      ownerDeviceId?: string;
      ownerGeneration?: string;
    } = this.store.receiptValue(id, "media", actionId, row.json);
    if (stored.state === "cancelled") {
      requireValue(stored.ownerDeviceId === scope.deviceId && stored.ownerGeneration === scope.deviceGeneration, "media_forbidden", 403);
      const { ownerDeviceId, ownerGeneration, ...status } = stored;
      return status;
    }
    const status: MediaActionStatus = stored;
    requireValue(status.uploadIntent?.deviceId === scope.deviceId && status.uploadIntent.deviceGeneration === scope.deviceGeneration, "media_forbidden", 403);
    return status;
  }
  forAction(id: string, scope: ScopedQuery, action: SendMediaAction): {
    metadata: MediaMetadata;
  } {
    const status = this.status(id, scope, action.mediaActionId), intent = status.uploadIntent;
    requireValue(status.state === "ready" && status.mediaId === action.mediaId && intent?.channelId === action.channelId && intent.conversationId === action.conversationId && intent.clientMessageId === action.clientMessageId && intent.mediaKind === action.mediaKind, "media_intent_conflict", 409);
    return {
      metadata: {
        version: 3, contentKind: "media", textFormat: "plain", media: this.descriptor(this.get(action.mediaId, id)), recipient: {
          deviceId: scope.deviceId, deviceGeneration: scope.deviceGeneration, capabilityRevisionAtEvent: scope.capabilityRevision, responsibility: "fallback_only"
        }, ...(action.replyToMessageId ? { replyToMessageId: action.replyToMessageId } : {})
      }
    };
  }
  committed(id: string, action: SendMediaAction, result: unknown): void {
    const row = this.store.db.query<{
      json: string;
    }, [
        string,
        string
      ]>("SELECT json FROM receipts WHERE binding_id=? AND scope='media' AND id=?").get(id, action.mediaActionId)!;
    const updated = {
      ...this.store.receiptValue<object>(id, "media", action.mediaActionId, row.json), state: "committed", sendIntent: action, acceptedResult: result
    };
    this.store.writeReceiptValue(id, "media", action.mediaActionId, updated);
  }
  downloadApp(id: string, scope: ScopedQuery, mediaId: string, address: {
    eventId: string;
    channelId: string;
    conversationId: string;
  }): Response {
    const row = this.store.db.query<{
      json: string;
    }, [
        string,
        string
      ]>("SELECT json FROM events WHERE binding_id=? AND json_extract(json,'$.eventId')=?").get(id, address.eventId);
    requireValue(row, "event_not_found", 404);
    const event = JSON.parse(row.json);
    requireValue(event.channelId === address.channelId && event.conversationId === address.conversationId && event.metadata.media?.mediaId === mediaId, "media_forbidden", 403);
    this.store.conversation(id, address.conversationId);
    return this.response(this.get(mediaId, id));
  }
  ack(id: string, scope: ScopedQuery, from: number, through: number, inputs: AckRequest["mediaDispositions"]): MediaDisposition[] {
    const results: MediaDisposition[] = [];
    requireValue(new Set((inputs ?? []).map(input => `${input.eventId}:${input.mediaId}`)).size === (inputs ?? []).length, "invalid_media_disposition", 409);
    for (const input of inputs ?? []) {
      const row = this.store.db.query<{
        json: string;
      }, [
          string,
          string,
          number
        ]>("SELECT json FROM events WHERE binding_id=? AND json_extract(json,'$.eventId')=? AND sequence<=?").get(id, input.eventId, through);
      requireValue(row, "invalid_media_disposition", 409);
      const event = JSON.parse(row.json), media = event.metadata.media;
      requireValue(media?.mediaId === input.mediaId, "invalid_media_disposition", 409);
      requireValue(input.disposition === "failed" || input.size === media.size && input.sha256 === media.sha256, "invalid_media_disposition", 409);
      results.push({ eventId: input.eventId, mediaId: input.mediaId, disposition: input.disposition });
    }
    const pending = this.store.db.query<{
      json: string;
    }, [
        string,
        number,
        number
      ]>("SELECT json FROM events WHERE binding_id=? AND sequence>? AND sequence<=? AND json_extract(json,'$.metadata.contentKind')='media'").all(id, from, through);
    for (const row of pending) {
      const event = JSON.parse(row.json), recipient = event.metadata.recipient;
      if (recipient.responsibility === "media_required" && recipient.deviceId === scope.deviceId && recipient.deviceGeneration === scope.deviceGeneration)
        requireValue(results.some(r => r.eventId === event.eventId && r.mediaId === event.metadata.media.mediaId), "media_disposition_required", 409);
    }
    return results;
  }
}
