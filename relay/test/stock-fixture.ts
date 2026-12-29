// SPDX-License-Identifier: MIT
import { encryptContent, decryptContent, fingerprintAtVersion, selectFingerprintVersion, type ContentIdentity } from "../src/crypto";
import { encodeStoredRichPayload, encodeStoredInboundPayload, decodeStoredInboundPayload } from "../src/app-event-projector";
import { RetainedHistory } from "../src/retained-history";
import { CONTENT_RETENTION_MS } from "../src/limits";
import { env, SELF, runInDurableObject } from "cloudflare:test";
import { expect } from "vitest";
import { hermesAuthToken, SocketDriver, type EnrolledGateway } from "./helpers";
/** Representative independent clients; the production IPv6 /64 limiter still runs. */
export function fixtureClientIp(accountId: string): string {
  const words = accountId.replaceAll("-", "").match(/.{4}/g);
  if (words === null || words.length !== 8 || words.some(word => !/^[0-9a-f]{4}$/i.test(word))) {
    throw new Error("fixture_client_identity_invalid");
  }
  return `2001:db8:${words.slice(0, 6).join(":")}`;
}

/** Immediately observes the RPC promise; the original awaited rejection remains asserted. */
export function fixtureRpcOutcome<T>(promise: Promise<T>): Promise<{ value: T } | { error: unknown }> {
  return promise.then(value => ({ value }), error => ({ error }));
}
export function fixtureRpcValue<T>(outcome: { value: T } | { error: unknown }): T {
  if ("error" in outcome) throw outcome.error;
  return outcome.value;
}

export function fixtureAppFetch(gateway: EnrolledGateway, path: string, init: RequestInit = {}) {
  const headers = new Headers(init.headers);
  headers.set("authorization", `Bearer test-account:${gateway.accountId}`);
  if (!headers.has("cf-connecting-ip")) headers.set("cf-connecting-ip", fixtureClientIp(gateway.accountId));
  if (init.body !== undefined && !headers.has("content-type")) headers.set("content-type", "application/json");
  return SELF.fetch(`https://relay.test/v1/relay/gateways/${gateway.gatewayId}/${path}`, { ...init, headers });
}

/** Explicit representative client; default enrollment/socket helpers stay unchanged. */
export async function connectStockFixtureHermes(gateway: EnrolledGateway): Promise<SocketDriver> {
  const token = await hermesAuthToken(gateway.gatewayId, gateway.secret);
  const response = await SELF.fetch("https://relay.test/relay", { headers: {
    upgrade: "websocket", authorization: `Bearer ${token}`,
    "cf-connecting-ip": fixtureClientIp(gateway.accountId),
  } });
  if (response.status !== 101 || response.webSocket === null) {
    throw new Error(`upgrade_failed_${response.status}`);
  }
  response.webSocket.accept();
  return new SocketDriver(response.webSocket);
}

/** Retains the real peer-close outcome separately from the original stage failure. */
export async function withFixtureHermesSocket<T>(gateway: EnrolledGateway,
  work: (socket: SocketDriver) => Promise<T>): Promise<T> {
  const socket = await connectStockFixtureHermes(gateway);
  let primary: unknown;
  let failed = false;
  let value: T | undefined;
  try { value = await work(socket); }
  catch (error) { primary = error; failed = true; }
  let cleanup: unknown;
  let cleanupFailed = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    socket.close();
    await Promise.race([socket.closed(), new Promise<never>((_resolve, reject) => {
      timer = setTimeout(() => reject(new Error("fixture_socket_close_unknown")), 2000);
    })]);
  } catch (error) { cleanup = error; cleanupFailed = true; }
  finally { if (timer !== undefined) clearTimeout(timer); }
  if (failed && cleanupFailed) throw new AggregateError([primary, cleanup], "fixture_primary_and_cleanup_failed");
  if (failed) throw primary;
  if (cleanupFailed) throw cleanup;
  return value!;
}

async function fixtureStage<T>(stage: string, work: () => Promise<T>): Promise<T> {
  try { return await work(); }
  catch (error) { throw new Error(`fixture_${stage}_failed`, { cause: error }); }
}

/** Incoming historical output, with no app-originated submission.
 * This preserves zero-recipient snapshots through the actual legacy socket path. */
export async function storeLegacyHermesHistory(gateway: EnrolledGateway,
  input: { channelId: string; clientMessageId: string; text: string }) {
  return withFixtureHermesSocket(gateway, async socket => {
    socket.send({ type: "hello", platform: "relay", botId: "" });
    await fixtureStage("history_hello_descriptor", async () => {
      expect(await socket.next()).toMatchObject({ type: "descriptor" });
    });
    socket.send({ type: "outbound", requestId: input.clientMessageId,
      action: { op: "send", chat_id: input.channelId, content: input.text } });
    await fixtureStage("history_result", async () => {
      expect(await socket.next()).toMatchObject({ result: { success: true } });
    });
    return fixtureStage("history_readback", async () => {
      const page = await gateway.stub.readEvents({ ...gateway.access, afterCursor: 0 });
      const matches = page.events.filter(event => event.channelId === input.channelId && event.content === input.text);
      expect(matches).toHaveLength(1);
      return matches[0]!;
    });
  });
}

/** Historical Owner queue debt, stored before any device registered. */
export async function storeLegacyOwnerBacklog(gateway: EnrolledGateway,
  input: { channelId: string; clientMessageId: string; text: string }) {
  if (Array.from(input.text).length > 4096 || input.text.length === 0) {
    throw new Error("fixture_historical_text_invalid");
  }
  return runInDurableObject(gateway.stub, async (_instance, state) => {
    const sql = state.storage.sql;
    const owner = () => sql.exec<Record<string, SqlStorageValue>>(
      "SELECT account_id,account_generation,gateway_id,gateway_generation,state,revision,first_device_registered FROM gateway_meta WHERE singleton=1",
    ).one();
    const channel = () => sql.exec<Record<string, SqlStorageValue>>(
      "SELECT channel_id,revision,archived,parent_channel_id FROM channels WHERE channel_id=?", input.channelId,
    ).one();
    const originalOwner = owner(), originalChannel = channel();
    expect(originalOwner).toMatchObject({ account_id: gateway.accountId,
      account_generation: gateway.access.accountGeneration, gateway_id: gateway.gatewayId,
      gateway_generation: gateway.access.gatewayGeneration, state: "ACTIVE", first_device_registered: 0 });
    expect(originalChannel).toMatchObject({ archived: 0, parent_channel_id: null });
    const noRecipients = () => {
      expect(sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM devices").one().n).toBe(0);
    };
    noRecipients();
    const credentialEnvelope = () => sql.exec<{ credential_revision: number; credential_format_version: number;
      credential_key_version: number; credential_nonce: ArrayBuffer; credential_ciphertext: ArrayBuffer }>(
      "SELECT credential_revision,credential_format_version,credential_key_version,credential_nonce,credential_ciphertext FROM gateway_meta WHERE singleton=1",
    ).one();
    const originalEnvelope = credentialEnvelope();
    const originalFormatVersion = originalEnvelope.credential_format_version;
    if (originalFormatVersion !== 1 && originalFormatVersion !== 2) {
      throw new Error("fixture_historical_credential_tag_invalid");
    }
    const now = Date.now(), expiresAt = now + CONTENT_RETENTION_MS;
    const bufferId = crypto.randomUUID(), eventId = crypto.randomUUID();
    const identity = (kind: ContentIdentity["kind"], recordId: string, eventType: string): ContentIdentity => ({
      ...gateway.access, kind, recordId, direction: "app_to_hermes", channelId: input.channelId,
      messageId: input.clientMessageId, eventType, createdAt: now, expiresAt, revision: 1,
    });
    const messageText = encodeStoredRichPayload({ storageVersion: 1, fallbackText: input.text,
      rich: { textFormat: "plain", replyToMessageId: null, reactions: [] } });
    const queueText = encodeStoredInboundPayload({ storageVersion: 1, fallbackText: input.text, rich: null });
    const messageIdentity = identity("message", `${input.channelId}:${input.clientMessageId}`, "message_content");
    const queueIdentity = identity("inbound", bufferId, "inbound_message");
    const eventIdentity = identity("event", eventId, "message_created");
    const [message, queue, event, fingerprint] = await Promise.all([
      encryptContent(messageText, messageIdentity, env, "rich_payload_v1"),
      encryptContent(queueText, queueIdentity, env, "rich_payload_v1"),
      encryptContent(messageText, eventIdentity, env, "rich_payload_v1"),
      fingerprintAtVersion(gateway.access, "message_content", input.text, selectFingerprintVersion(env), env),
    ]);
    const sequence = state.storage.transactionSync(() => {
      expect(owner()).toEqual(originalOwner); expect(channel()).toEqual(originalChannel);
      expect(credentialEnvelope()).toEqual(originalEnvelope); noRecipients();
      expect(sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM messages WHERE channel_id=? AND message_id=?",
        input.channelId, input.clientMessageId).one().n).toBe(0);
      sql.exec(`INSERT INTO messages
        (channel_id,message_id,direction,content_hash,fingerprint_key_version,aad_version,key_version,nonce,ciphertext,expires_at,created_at,revision)
        VALUES (?,?,'user',?,?,?,?,?,?,?,?,1)`, input.channelId,input.clientMessageId,fingerprint.digest,fingerprint.keyVersion,
        message.aadVersion,message.keyVersion,message.nonce,message.ciphertext,expiresAt,now);
      sql.exec(`INSERT INTO inbound_queue
        (buffer_id,channel_id,client_message_id,aad_version,direction,key_version,nonce,ciphertext,expires_at,created_at,revision)
        VALUES (?,?,?,?,'app_to_hermes',?,?,?,?,?,1)`, bufferId,input.channelId,input.clientMessageId,queue.aadVersion,
        queue.keyVersion,queue.nonce,queue.ciphertext,expiresAt,now);
      sql.exec(`INSERT INTO app_events
        (event_id,created_at,event_type,channel_id,message_id,key_version,nonce,ciphertext,expires_at,snapshot_count,revision,direction,aad_version)
        VALUES (?,?,'message_created',?,?,?,?,?,?,0,1,'app_to_hermes',?)`,
        eventId,now,input.channelId,input.clientMessageId,event.keyVersion,event.nonce,event.ciphertext,expiresAt,event.aadVersion);
      const sequence = sql.exec<{ sequence: number }>("SELECT last_insert_rowid() AS sequence").one().sequence;
      new RetainedHistory(sql).add(sequence,input.channelId,event.byteLength+message.byteLength);
      sql.exec(`INSERT INTO user_submissions
        (channel_id,client_message_id,content_hash,fingerprint_key_version,buffer_id,event_id,event_sequence,expires_at)
        VALUES (?,?,?,?,?,?,?,?)`, input.channelId,input.clientMessageId,fingerprint.digest,fingerprint.keyVersion,bufferId,eventId,sequence,expiresAt);
      return sequence;
    });
    // Verify actual stored blobs, not just the values passed to native SQL.
    for (const [query,recordIdentity,encoded] of [
      ["SELECT aad_version,key_version,nonce,ciphertext FROM messages WHERE channel_id=? AND message_id=?",messageIdentity,messageText],
      ["SELECT aad_version,key_version,nonce,ciphertext FROM inbound_queue WHERE channel_id=? AND client_message_id=?",queueIdentity,queueText],
      ["SELECT aad_version,key_version,nonce,ciphertext FROM app_events WHERE channel_id=? AND message_id=?",eventIdentity,messageText],
    ] as const) {
      const row = sql.exec<{ aad_version: number; key_version: number; nonce: ArrayBuffer; ciphertext: ArrayBuffer }>(query,input.channelId,input.clientMessageId).one();
      const plaintext = await decryptContent({ aadVersion: row.aad_version,keyVersion: row.key_version,nonce: row.nonce,ciphertext: row.ciphertext },recordIdentity,env);
      expect(plaintext).toEqual({ storageFormat: "rich_payload_v1",plaintext: encoded });
      if (recordIdentity.kind === "inbound") expect(decodeStoredInboundPayload(plaintext)).toEqual(JSON.parse(queueText));
    }
    expect(sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM inbound_queue").one().n).toBe(1);
    expect(sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM push_dispatches").one().n).toBe(0);
    noRecipients();
    return { bufferId,eventId,sequence };
  });
}

/** Hold the original native credential read in drain, after actual HELLO readiness.
 * Synchronous interception is before the real getter, not a post-frame observer.
 * No publication, crypto result, permission, or connection is replaced. */
export async function withFixtureDrainCredentialBarrier<T>(gateway: EnrolledGateway,
  work: () => Promise<T>): Promise<T> {
  const control = await runInDurableObject(gateway.stub, (instance, state) => {
    const servers = state.getWebSockets("hermes");
    expect(servers).toHaveLength(1);
    const server = servers[0]!;
    const attachment = server.deserializeAttachment() as Record<string, unknown>;
    expect(attachment).toMatchObject({ role: "hermes", authenticated: true,
      accountId: gateway.accountId, accountGeneration: gateway.access.accountGeneration,
      gatewayId: gateway.gatewayId, gatewayGeneration: gateway.access.gatewayGeneration });
    expect(attachment.ready).not.toBe(true);
    const nonce = attachment.connectionNonce;
    expect(typeof nonce).toBe("string");
    const descriptor = Object.getOwnPropertyDescriptor(instance, "gatewayCredentials");
    const original = Reflect.get(instance, "gatewayCredentials");
    if (typeof original !== "function") throw new Error("fixture_credential_getter_missing");
    let armed = false;
    Reflect.set(instance, "gatewayCredentials", function(this: unknown, ...args: unknown[]) {
      const current = server.deserializeAttachment() as Record<string, unknown>;
      if (!armed && current.connectionNonce === nonce && current.ready === true &&
          current.authenticated === true) {
        // The real drain getter cannot begin until this original barrier is armed.
        instance.testArmCryptoBarrier("credential");
        armed = true;
      }
      return Reflect.apply(original, this, args);
    });
    return { descriptor, wasArmed: () => armed };
  });
  try {
    const result = await work();
    expect(control.wasArmed()).toBe(true);
    return result;
  } finally {
    await runInDurableObject(gateway.stub, instance => {
      instance.testReleaseCryptoBarrier();
      if (control.descriptor === undefined) Reflect.deleteProperty(instance, "gatewayCredentials");
      else Object.defineProperty(instance, "gatewayCredentials", control.descriptor);
    });
  }
}
