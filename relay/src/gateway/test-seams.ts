// SPDX-License-Identifier: MIT
import type { GatewayRelay } from "../gateway-relay";
import type { CryptoBarrierPoint, OutboundFaultPoint, StoredContentIdentity } from "./rows";
import type { GatewayAccess } from "../types";
import type { HermesDescriptorProfile } from "../protocol";
import type { DataKeyEnvironment, InternalProofInput, RichInternalProofInput } from "../crypto";
import { autoTitleLog, type TitleModel } from "../auto-title";
import type { ApnsWakeSender } from "../apns";
import type { FcmWakeSender } from "../fcm";
import { isValidMessageContent } from "./validation";
import { RetainedHistory } from "../retained-history";

interface GatewayTestSeamsHost {
  assertTestMode: GatewayRelay["assertTestMode"];
  cryptoBarrier: GatewayRelay["cryptoBarrier"];
  outboundFault: GatewayRelay["outboundFault"];
  newConnectionDescriptorProfile: GatewayRelay["newConnectionDescriptorProfile"];
  assertAccess: GatewayRelay["assertAccess"];
  handleOutbound: GatewayRelay["handleOutbound"];
  assertSameLifecycle: GatewayRelay["assertSameLifecycle"];
  message: GatewayRelay["message"];
  decrypt: GatewayRelay["decrypt"];
  sameFingerprintMessageMetadata: GatewayRelay["sameFingerprintMessageMetadata"];
  richPayloadFromDecrypted: GatewayRelay["richPayloadFromDecrypted"];
  readPushRegistration: GatewayRelay["readPushRegistration"];
  testDataKeys: GatewayRelay["testDataKeys"];
  titleModel: GatewayRelay["titleModel"];
  titleEnabledOverride: GatewayRelay["titleEnabledOverride"];
  apnsSender: GatewayRelay["apnsSender"];
  fcmSender: GatewayRelay["fcmSender"];
  testMediaBucket: GatewayRelay["testMediaBucket"];
  ctx: { storage: Pick<DurableObjectStorage, "sql"> };
  testRetainedReceiptLimit: GatewayRelay["testRetainedReceiptLimit"];
  migrate: GatewayRelay["migrate"];
  internalProofIsValid: GatewayRelay["internalProofIsValid"];
  richInternalProofIsValid: GatewayRelay["richInternalProofIsValid"];
}

/** Test-only operations; the relay keeps its explicit Durable Object RPC surface. */
export class GatewayTestSeams {
  constructor(private readonly host: GatewayTestSeamsHost) { }

  testArmCryptoBarrier(
    point: CryptoBarrierPoint,
    target?: Pick<StoredContentIdentity, "kind" | "recordId">,
  ): void {
    this.host.assertTestMode();
    let markEntered: () => void = () => undefined;
    let releaseNow: () => void = () => undefined;
    const entered = new Promise<void>((resolve) => {
      markEntered = resolve;
    });
    const release = new Promise<void>((resolve) => {
      releaseNow = resolve;
    });
    this.host.cryptoBarrier = {
      point,
      target: target === undefined ? undefined : { ...target },
      claimed: false,
      entered,
      release,
      markEntered,
      releaseNow,
    };
  }

  async testWaitForCryptoBarrier(): Promise<void> {
    this.host.assertTestMode();
    const barrier = this.host.cryptoBarrier;
    if (barrier === null) throw new Error("test_barrier_not_armed");
    await barrier.entered;
  }

  testReleaseCryptoBarrier(): void {
    this.host.assertTestMode();
    this.host.cryptoBarrier?.releaseNow();
  }

  testArmOutboundFault(point: OutboundFaultPoint): void {
    this.host.assertTestMode();
    this.host.outboundFault = point;
  }

  testSetNewHermesConnectionDescriptorProfile(
    profile: HermesDescriptorProfile,
  ): void {
    this.host.assertTestMode();
    this.host.newConnectionDescriptorProfile = profile;
  }

  async testEditHermesMessage(input: {
    access: GatewayAccess;
    channelId: string;
    messageId: string;
    content: string;
  }): Promise<{ success: boolean }> {
    this.host.assertTestMode();
    const lifecycle = this.host.assertAccess(input.access);
    if (!isValidMessageContent(input.content)) {
      throw new Error("invalid_message");
    }
    const result = await this.host.handleOutbound(
      `test-edit-${crypto.randomUUID()}`,
      {
        op: "edit",
        chat_id: input.channelId,
        message_id: input.messageId,
        content: input.content,
      },
    );
    this.host.assertSameLifecycle(lifecycle);
    return {
      success: result !== null &&
        typeof result === "object" &&
        Reflect.get(result, "success") === true,
    };
  }

  async testReadMessageContent(input: {
    access: GatewayAccess;
    channelId: string;
    messageId: string;
  }): Promise<string> {
    this.host.assertTestMode();
    const lifecycle = this.host.assertAccess(input.access);
    const row = this.host.message(input.channelId, input.messageId);
    if (row === null || row.key_version === null || row.nonce === null ||
      row.ciphertext === null) {
      throw new Error("retained_content_unavailable");
    }
    const decrypted = await this.host.decrypt(
      {
        aad_version: row.aad_version,
        key_version: row.key_version,
        nonce: row.nonce,
        ciphertext: row.ciphertext,
      },
      {
        kind: "message",
        recordId: `${row.channel_id}:${row.message_id}`,
        direction: row.direction === "user" ? "app_to_hermes" : "hermes_to_app",
        channelId: row.channel_id,
        messageId: row.message_id,
        eventType: "message_content",
        createdAt: row.created_at,
        expiresAt: row.expires_at,
        revision: row.revision,
      },
    );
    this.host.assertSameLifecycle(lifecycle);
    const current = this.host.message(input.channelId, input.messageId);
    if (
      current === null || !this.host.sameFingerprintMessageMetadata(current, row)
    ) {
      throw new Error("retained_content_unavailable");
    }
    return this.host.richPayloadFromDecrypted(decrypted).fallbackText;
  }

  async testReadPushRegistration(input: GatewayAccess & {
    deviceId: string;
  }): Promise<{
    provider: "fcm" | "apns" | "unifiedpush";
    token: string;
    tokenRevision: number;
  } | null> {
    this.host.assertTestMode();
    const lifecycle = this.host.assertAccess(input);
    const registration = await this.host.readPushRegistration(
      lifecycle,
      input.deviceId,
    );
    return registration === null
      ? null
      : {
        provider: registration.provider,
        token: registration.token,
        tokenRevision: registration.tokenRevision,
      };
  }

  testSetDataKeyConfig(input: DataKeyEnvironment): void {
    this.host.assertTestMode();
    if (
      typeof input.RELAY_DATA_KEYS !== "string" ||
      typeof input.RELAY_DATA_KEY_VERSION !== "string"
    ) {
      throw new Error("invalid_data_keys");
    }
    this.host.testDataKeys = { ...input };
  }

  testSetTitleModel(model: TitleModel, enabled: boolean): void {
    this.host.assertTestMode();
    this.host.titleModel = model;
    this.host.titleEnabledOverride = enabled;
    autoTitleLog("observed", "configuration", undefined, enabled);
  }

  testSetApnsSender(sender: ApnsWakeSender): void {
    this.host.assertTestMode();
    this.host.apnsSender = sender;
  }

  testSetFcmSender(sender: FcmWakeSender): void {
    this.host.assertTestMode();
    this.host.fcmSender = sender;
  }

  testSetMediaBucket(bucket: R2Bucket | null): void {
    this.host.assertTestMode();
    this.host.testMediaBucket = bucket;
  }

  testSetRetainedReceiptLimit(limit: number): void {
    this.host.assertTestMode();
    // Lower-only fixture seam: cannot authorize capacity beyond production policy.
    new RetainedHistory(this.host.ctx.storage.sql, limit);
    this.host.testRetainedReceiptLimit = limit;
  }

  testRunMigrations(): void {
    this.host.assertTestMode();
    this.host.migrate();
  }

  async testInternalProofValid(
    input: InternalProofInput & { proof: string },
  ): Promise<boolean> {
    this.host.assertTestMode();
    return this.host.internalProofIsValid(input, input.proof);
  }

  async testRichInternalProofValid(
    input: RichInternalProofInput & { proof: string },
  ): Promise<boolean> {
    this.host.assertTestMode();
    return this.host.richInternalProofIsValid(input, input.proof);
  }
}
