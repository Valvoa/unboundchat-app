// SPDX-License-Identifier: MIT
import { WebPushClient, type WebPushWakeSender, type WebPushEnvironment } from "../webpush";
import { type ApnsWakeSender, type ApnsSendResult } from "../apns";
import { MAX_RETAINED_EVENTS } from "../retained-history";
import { budgetSql } from "../sql-budget";
import { CLEANUP_BATCH_ROWS } from "../limits";
import { buildWakePayload, type PushRetryFloor } from "../push";
import { type FcmSendResult, type FcmWakeSender } from "../fcm";
import { type MetaRow, type EventRow, sameEventMetadata, type PushDeliveryRow, type DevicePushRegistrationRow, type PushAttemptSnapshot, samePushRegistration, type PushProviderAdmissionRow } from "./rows";
import { saturatingEpochAdd, pushRetryDelayMs } from "./validation";

import type { GatewayRelay } from "../gateway-relay";

const PUSH_DELIVERY_BATCH_SIZE = 8;
const PUSH_DELIVERY_LEASE_MS = 60_000;
const PUSH_CONFIGURATION_RETRY_MS = 15 * 60_000;

interface PushDeliveryHost {
  readonly apnsClient: GatewayRelay["apnsClient"];
  readonly apnsClientIsCurrent: GatewayRelay["apnsClientIsCurrent"];
  readonly apnsSender: GatewayRelay["apnsSender"];
  readonly assertActiveDevice: GatewayRelay["assertActiveDevice"];
  readonly assertOperationServing: GatewayRelay["assertOperationServing"];
  readonly assertSameLifecycle: GatewayRelay["assertSameLifecycle"];
  readonly channel: GatewayRelay["channel"];
  readonly commitAlarmMutation: GatewayRelay["commitAlarmMutation"];
  readonly ctx: GatewayRelay["ctx"];
  readonly device: GatewayRelay["device"];
  readonly env: GatewayRelay["env"];
  readonly event: GatewayRelay["event"];
  readonly fcmClient: GatewayRelay["fcmClient"];
  readonly fcmClientIsCurrent: GatewayRelay["fcmClientIsCurrent"];
  readonly fcmSender: GatewayRelay["fcmSender"];
  readonly getApnsSender: GatewayRelay["getApnsSender"];
  readonly getFcmSender: GatewayRelay["getFcmSender"];
  readonly mutateSql: GatewayRelay["mutateSql"];
  readonly operationControl: GatewayRelay["operationControl"];
  readonly operationServingAvailable: GatewayRelay["operationServingAvailable"];
  readonly pushAttemptAt: GatewayRelay["pushAttemptAt"];
  readonly pushCounts: GatewayRelay["pushCounts"];
  readonly pushDelivery: GatewayRelay["pushDelivery"];
  readonly pushProviderAdmission: GatewayRelay["pushProviderAdmission"];
  readonly pushRegistrationRow: GatewayRelay["pushRegistrationRow"];
  readonly readPushRegistration: GatewayRelay["readPushRegistration"];
  readonly withOperationServing: GatewayRelay["withOperationServing"];
}

/** Push orchestration; GatewayRelay retains lifecycle, storage and provider ownership. */
export class PushDelivery {
  constructor(private readonly host: PushDeliveryHost) {}

  async deliverDuePushes(
    lifecycle: MetaRow,
    now: number,
  ): Promise<void> {
    if (!this.host.operationServingAvailable()) {
      this.leaseDuePushes(lifecycle,now,true);
      return;
    }
    return this.host.withOperationServing(async () => {
    const leased = this.leaseDuePushes(lifecycle, now);
    for (const delivery of leased) {
      await this.deliverLeasedPush(lifecycle, delivery);
    }

    }, "delivery");
  }

  leaseDuePushes(lifecycle: MetaRow, now: number, defer = false): PushDeliveryRow[] {
    return this.host.commitAlarmMutation(() => {
      this.host.assertSameLifecycle(lifecycle);
      // A range SEARCH with expiry/supersession predicates before LIMIT can
      // inspect every job. Seek a physical page first; test only those jobs.
      const key="retention-push-delivery-page:v1";
      const cursor=this.host.ctx.storage.kv.get<number>(key) ?? 0;
      const sql=budgetSql(this.host.ctx.storage.sql);
      const page=sql.exec<PushDeliveryRow & {rowid:number}>(
        `SELECT rowid,event_sequence,device_id,attempt_count,next_attempt_at,
                expires_at,target_revision,lease_id,lease_until
         FROM push_deliveries WHERE rowid>? ORDER BY rowid LIMIT ?`,cursor,80).toArray();
      const due:PushDeliveryRow[]=[], providerDues=new Map<string,number>();
      let through=cursor;
      for(const row of page) {
        through=row.rowid;
        if(row.next_attempt_at>now || row.expires_at<=now || row.lease_id!==null && row.lease_until>now || this.pushProviderDue(row.device_id,providerDues)>now) continue;
        if(row.lease_id===null && sql.exec(`SELECT 1 FROM app_events e
          JOIN retention_push_supersessions s ON s.channel_id=e.channel_id
          WHERE e.sequence=? AND e.sequence<s.before_sequence
            AND e.direction='hermes_to_app' AND e.event_type='message_created'
            AND NOT EXISTS (SELECT 1 FROM app_prompts p WHERE p.channel_id=e.channel_id AND p.prompt_message_id=e.message_id)`,
          row.event_sequence).toArray().length>0) continue;
        due.push(row);
        if(due.length===PUSH_DELIVERY_BATCH_SIZE) break;
      }
      if(page.length===80 || through!==(page.at(-1)?.rowid ?? cursor)) this.host.ctx.storage.kv.put(key,through);
      else this.host.ctx.storage.kv.delete(key);
      const leased: PushDeliveryRow[] = [];
      for (const row of due) {
        if(defer) {
          this.host.mutateSql(`UPDATE push_deliveries SET next_attempt_at=MIN(expires_at,?)
            WHERE event_sequence=? AND device_id=?`,saturatingEpochAdd(now,30_000),row.event_sequence,row.device_id);
          continue;
        }
        const leaseId = crypto.randomUUID();
        const changed = this.host.mutateSql(
          `UPDATE push_deliveries SET lease_id = ?, lease_until = ?
           WHERE event_sequence = ? AND device_id = ?
             AND target_revision = ? AND next_attempt_at <= ?
             AND expires_at > ? AND (lease_id IS NULL OR lease_until <= ?)`,
          leaseId,
          now + PUSH_DELIVERY_LEASE_MS,
          row.event_sequence,
          row.device_id,
          row.target_revision,
          now,
          now,
          now,
        );
        changed.toArray();
        if (changed.affectedRows > 0) {
          leased.push({
            ...row,
            lease_id: leaseId,
            lease_until: now + PUSH_DELIVERY_LEASE_MS,
          });
        }
      }
      return leased;
    });
  }

  async deliverLeasedPush(
    lifecycle: MetaRow,
    delivery: PushDeliveryRow,
  ): Promise<void> {
    const leaseId = delivery.lease_id;
    if (leaseId === null) return;
    const claimed = this.host.pushDelivery(
      delivery.event_sequence,
      delivery.device_id,
    );
    if (claimed === null || claimed.lease_id !== leaseId) return;
    let device: NonNullable<ReturnType<GatewayRelay["device"]>>;
    let registration: DevicePushRegistrationRow;
    let event: EventRow;
    try {
      this.host.assertSameLifecycle(lifecycle);
      device = this.host.assertActiveDevice(delivery.device_id);
      const storedRegistration = this.host.pushRegistrationRow(delivery.device_id);
      const storedEvent = this.host.event(delivery.event_sequence);
      if (storedRegistration === null || storedEvent === null || this.host.channel(storedEvent.channel_id) === null || device.last_ack_cursor >= delivery.event_sequence) {
        this.deleteLeasedPush(delivery, leaseId);
        return;
      }
      registration = storedRegistration;
      event = storedEvent;
    } catch (error) {
      void error;
      this.deleteLeasedPush(delivery, leaseId);
      return;
    }
    if (
      registration.token_revision !== device.push_revision ||
      delivery.target_revision !== registration.token_revision
    ) {
      this.refreshLeasedPush(delivery, leaseId, Date.now());
      return;
    }
    const snapshot: PushAttemptSnapshot = {
      deviceGeneration: device.device_generation,
      deviceRevision: device.revision,
      capabilityRevision: device.capability_revision,
      pushRevision: device.push_revision,
      deliveryExpiresAt: delivery.expires_at,
      targetRevision: delivery.target_revision,
      registration,
      event,
    };
    let target: Awaited<ReturnType<GatewayRelay["readPushRegistration"]>>;
    try {
      target = await this.host.readPushRegistration(lifecycle, delivery.device_id);
    } catch (error) {
      void error;
      this.finishPushAttempt({
        lifecycle,
        delivery,
        leaseId,
        snapshot,
        admissionRevision:
          this.host.pushProviderAdmission(registration.provider)?.revision ?? 0,
        senderLaunched: false,
        result: { outcome: "configuration" },
        now: Date.now(),
      });
      return;
    }
    if (
      target === null ||
      target.provider !== registration.provider ||
      target.tokenRevision !== delivery.target_revision
    ) {
      this.refreshLeasedPush(delivery, leaseId, Date.now());
      return;
    }
    const payload = buildWakePayload({
      gatewayId: lifecycle.gateway_id,
      channelId: event.channel_id,
      eventId: event.event_id,
      sequence: event.sequence,
    });
    // APNs target replacement is not proof that an earlier physical wake
    // settled. Keep the same recipient/event correlation across push revisions.
    const attemptKey = registration.provider === "apns"
      ? `wake:${event.sequence}:${delivery.device_id}:${device.device_generation}`
      : `wake:${event.sequence}:${delivery.device_id}:${device.device_generation}:${delivery.target_revision}`;
    if (this.host.operationControl.hasUnsettledIo(registration.provider, attemptKey)) {
      this.finishPushAttempt({lifecycle,delivery,leaseId,snapshot,
        admissionRevision:this.host.pushProviderAdmission(registration.provider)?.revision ?? 0,
        senderLaunched:false,result:{outcome:"transient"},now:Date.now()});
      return;
    }
    const launch = this.preparePushLaunch(
      lifecycle,
      delivery,
      leaseId,
      snapshot,
    );
    if (launch === null) return;
    this.host.assertOperationServing();
    const webpushSource = (this.host.env as Env & WebPushEnvironment).WEBPUSH_VAPID_JWK;
    const webpushSubject = (this.host.env as Env & WebPushEnvironment).WEBPUSH_VAPID_SUBJECT;
    const sender = registration.provider === "fcm" ? this.host.getFcmSender()
      : registration.provider === "unifiedpush" ? new WebPushClient({ environment: this.host.env as Env & WebPushEnvironment,
          isCurrent: () => this.host.operationServingAvailable() &&
            (this.host.env as Env & WebPushEnvironment).WEBPUSH_VAPID_JWK === webpushSource &&
            (this.host.env as Env & WebPushEnvironment).WEBPUSH_VAPID_SUBJECT === webpushSubject })
      : await this.host.getApnsSender();
    if (sender === null || (registration.provider === "apns" &&
        (target.environment === undefined || target.topic === undefined || registration.registered_at === null))) {
      this.finishPushAttempt({ lifecycle, delivery, leaseId, snapshot,
        admissionRevision: launch.admissionRevision, senderLaunched: false,
        result: { outcome: "configuration" }, now: Date.now() });
      return;
    }
    // Shared-issuer setup itself awaits metadata/crypto. Recheck the original
    // lease, recipient and target before creating any physical provider owner.
    if (this.preparePushLaunch(lifecycle, delivery, leaseId, snapshot) === null) return;
    const remoteHold = this.host.operationControl.beginCorrelatedIo(registration.provider, attemptKey);
    let result: FcmSendResult | ApnsSendResult;
    try {
      const isPrompt = this.host.ctx.storage.sql.exec(
        "SELECT 1 FROM app_prompts WHERE channel_id=? AND prompt_message_id=?",
        event.channel_id, event.message_id,
      ).toArray().length > 0;
      result = registration.provider === "fcm"
        ? await (sender as FcmWakeSender).send(target.token, payload, isPrompt ? "needs_input" : "final")
        : registration.provider === "unifiedpush"
        ? await (sender as WebPushWakeSender).send(target.token, payload)
        : await (sender as ApnsWakeSender).send({ token: target.token,
          environment: target.environment!, topic: target.topic! }, payload,
          isPrompt ? "needs_input" : "final", { expiresAt: delivery.expires_at, requestId: leaseId });
    } catch (error) {
      void error;
      result = { outcome: "transient" };
    }
    if (result.ioSettlement === "settled") {
      this.host.operationControl.settleIo(remoteHold);
    } else {
      this.host.operationControl.markIoUncertain(remoteHold);
      result.observeSettlement?.(() => {
        try { this.host.operationControl.settleIo(remoteHold); }
        catch (error) {
          // Keep the exact durable hold if ownership/storage settlement fails.
          console.error(JSON.stringify({event:"push_late_settlement_failed",errorType:error instanceof Error ? error.name : "unknown"}));
        }
      });
    }
    // The provider response may arrive after a credential cutover. Its lease
    // remains subject to ordinary wake retry, but it cannot publish old-issuer
    // success, target deletion or backoff into the replacement configuration.
    if (registration.provider === "unifiedpush" &&
        ((this.host.env as Env & WebPushEnvironment).WEBPUSH_VAPID_JWK !== webpushSource ||
         (this.host.env as Env & WebPushEnvironment).WEBPUSH_VAPID_SUBJECT !== webpushSubject)) return;
    if (registration.provider === "fcm" && this.host.fcmSender === null &&
        (this.host.fcmClient?.client !== sender || !this.host.fcmClientIsCurrent(this.host.fcmClient))) return;
    if (registration.provider === "apns" && this.host.apnsSender === null &&
        (this.host.apnsClient?.client !== sender || !this.host.apnsClientIsCurrent(this.host.apnsClient))) return;
    this.finishPushAttempt({
      lifecycle,
      delivery,
      leaseId,
      snapshot,
      admissionRevision: launch.admissionRevision,
      senderLaunched: true,
      result,
      now: Date.now(),
    });
  }

  finishPushAttempt(input: {
    lifecycle: MetaRow;
    delivery: PushDeliveryRow;
    leaseId: string;
    snapshot: PushAttemptSnapshot;
    admissionRevision: number;
    senderLaunched: boolean;
    result: FcmSendResult | ApnsSendResult;
    now: number;
  }): void {
    this.host.commitAlarmMutation(() => {
      let currentLifecycle: MetaRow;
      try {
        currentLifecycle = this.host.assertSameLifecycle(input.lifecycle);
      } catch (error) {
        void error;
        return;
      }
      void currentLifecycle;
      const current = this.host.pushDelivery(
        input.delivery.event_sequence,
        input.delivery.device_id,
      );
      if (current === null || current.lease_id !== input.leaseId) return;
      const event = this.host.event(current.event_sequence);
      if (
        current.expires_at <= input.now ||
        event === null ||
        event.expires_at <= input.now
      ) {
        this.deleteLeasedPush(current, input.leaseId);
        return;
      }
      if (!input.senderLaunched && current.lease_until <= input.now) {
        this.releaseUnsentPush(current, input.leaseId);
        return;
      }
      if (!this.pushAttemptSnapshotIsCurrent(
        input.snapshot,
        current,
        event,
        input.now,
      )) {
        this.refreshLeasedPush(current, input.leaseId, input.now);
        return;
      }
      if (input.result.outcome === "success") {
        this.resetProviderAdmissionAfterSuccess(
          input.snapshot.registration.provider,
          input.admissionRevision,
          input.now,
        );
        this.host.mutateSql(
          `UPDATE push_terminal_failure_state
              SET cleared_at=?,clear_target_revision=?
            WHERE device_id=? AND device_generation=? AND cleared_at IS NULL
              AND failed_target_revision<?`,
          input.now,
          current.target_revision,
          current.device_id,
          input.snapshot.deviceGeneration,
          current.target_revision,
        );
        this.deleteLeasedPush(input.delivery, input.leaseId);
        return;
      }
      if (input.result.outcome === "permanent_invalid_target") {
        if (input.snapshot.registration.provider === "apns" &&
            (input.snapshot.registration.registered_at === null ||
             !Number.isSafeInteger(input.snapshot.registration.registered_at) ||
             input.snapshot.registration.registered_at < 0 ||
             input.snapshot.registration.registered_at > input.now ||
             !Number.isSafeInteger((input.result as ApnsSendResult).invalidatedAt) ||
             (input.result as ApnsSendResult).invalidatedAt! > input.now ||
             (input.result as ApnsSendResult).invalidatedAt! < input.snapshot.registration.registered_at)) {
          this.backOffPushConfiguration(current, input.leaseId, input.now, "apns");
          return;
        }
        const failedRows = this.host.pushCounts().exact(input.delivery.device_id);
        if (failedRows === null) {
          this.deferLeasedPush(current,input.leaseId,input.now+1000);
          return;
        }
        if (
          !Number.isSafeInteger(failedRows) || failedRows < 1 ||
          failedRows > MAX_RETAINED_EVENTS
        ) return;
        const changed = this.host.mutateSql(
          `UPDATE devices SET push_revision = push_revision + 1
           WHERE device_id = ? AND device_generation = ?
             AND push_revision = ? AND revoked_at IS NULL AND expires_at > ?`,
          input.delivery.device_id,
          input.snapshot.deviceGeneration,
          input.snapshot.pushRevision,
          input.now,
        );
        changed.toArray();
        if (changed.affectedRows < 1) return;
        this.host.mutateSql(
          `INSERT INTO push_terminal_failure_state
             (device_id,device_generation,failed_target_revision,failed_rows,
              last_failure_at,cleared_at,clear_target_revision)
           VALUES (?,?,?,?,?,NULL,NULL)
           ON CONFLICT(device_id) DO UPDATE SET
             failed_target_revision=excluded.failed_target_revision,
             failed_rows=excluded.failed_rows,
             last_failure_at=excluded.last_failure_at,
             cleared_at=NULL,clear_target_revision=NULL
           WHERE push_terminal_failure_state.device_generation=
                   excluded.device_generation
             AND push_terminal_failure_state.failed_target_revision<
                   excluded.failed_target_revision`,
          input.delivery.device_id,
          input.snapshot.deviceGeneration,
          current.target_revision,
          failedRows,
          input.now,
        );
        this.host.mutateSql(
          `DELETE FROM device_push_registrations
           WHERE device_id = ? AND token_revision = ?`,
          input.delivery.device_id,
          input.snapshot.pushRevision,
        );
        this.host.mutateSql(
          `DELETE FROM push_deliveries WHERE rowid IN (SELECT rowid FROM push_deliveries WHERE device_id=? LIMIT ${CLEANUP_BATCH_ROWS})`,
          input.delivery.device_id,
        );
        return;
      }
      if (input.result.outcome === "configuration") {
        this.backOffPushConfiguration(current, input.leaseId, input.now, input.snapshot.registration.provider);
        return;
      }
      const scope = input.result.scope ?? "job";
      const floor = input.result.floor ?? "standard";
      if (scope === "provider") {
        const admission = this.recordProviderFailure(
          input.snapshot.registration.provider,
          floor,
          input.result.providerNotBefore,
          input.now,
        );
        this.retryLeasedPush(current, input.leaseId, admission.not_before);
        return;
      }
      const delay = pushRetryDelayMs(floor, current.attempt_count);
      this.host.mutateSql(
        `UPDATE push_deliveries SET attempt_count = ?, next_attempt_at = ?,
             lease_id = NULL, lease_until = 0
         WHERE event_sequence = ? AND device_id = ? AND lease_id = ?`,
        Math.min(current.attempt_count + 1, 31),
        Math.min(current.expires_at, saturatingEpochAdd(input.now, delay)),
        current.event_sequence,
        current.device_id,
        input.leaseId,
      );
    });
  }

  backOffPushConfiguration(
    delivery: PushDeliveryRow,
    leaseId: string,
    now: number,
    provider: "fcm" | "apns" | "unifiedpush",
  ): void {
    const admission = this.recordProviderFailure(
      provider,
      "standard",
      saturatingEpochAdd(now, PUSH_CONFIGURATION_RETRY_MS),
      now,
    );
    this.retryLeasedPush(delivery, leaseId, admission.not_before);
  }

  preparePushLaunch(
    lifecycle: MetaRow,
    delivery: PushDeliveryRow,
    leaseId: string,
    snapshot: PushAttemptSnapshot,
  ): { admissionRevision: number } | null {
    return this.host.commitAlarmMutation(() => {
      try {
        this.host.assertSameLifecycle(lifecycle);
      } catch (error) {
        void error;
        return null;
      }
      const current = this.host.pushDelivery(
        delivery.event_sequence,
        delivery.device_id,
      );
      if (current === null || current.lease_id !== leaseId) return null;
      const now = Date.now();
      const event = this.host.event(current.event_sequence);
      if (
        current.expires_at <= now ||
        event === null ||
        event.expires_at <= now
      ) {
        this.deleteLeasedPush(current, leaseId);
        return null;
      }
      const admission = this.host.pushProviderAdmission(snapshot.registration.provider);
      if (admission === null) throw new Error("push_admission_missing");
      if (current.lease_until <= now) {
        this.deferLeasedPush(current, leaseId, admission.not_before);
        return null;
      }
      if (!this.pushAttemptSnapshotIsCurrent(snapshot, current, event, now)) {
        this.refreshLeasedPush(current, leaseId, now);
        return null;
      }
      if (admission.not_before > now) {
        this.deferLeasedPush(current, leaseId, admission.not_before);
        return null;
      }
      return { admissionRevision: admission.revision };
    });
  }

  pushAttemptSnapshotIsCurrent(
    snapshot: PushAttemptSnapshot,
    delivery: PushDeliveryRow,
    event: EventRow,
    now: number,
  ): boolean {
    const device = this.host.device(delivery.device_id);
    const registration = this.host.pushRegistrationRow(delivery.device_id);
    return device !== null &&
      device.revoked_at === null &&
      device.expires_at > now &&
      device.device_generation === snapshot.deviceGeneration &&
      device.revision === snapshot.deviceRevision &&
      device.capability_revision === snapshot.capabilityRevision &&
      device.push_revision === snapshot.pushRevision &&
      delivery.expires_at === snapshot.deliveryExpiresAt &&
      delivery.target_revision === snapshot.targetRevision &&
      registration !== null &&
      registration.provider === snapshot.registration.provider &&
      registration.token_revision === snapshot.pushRevision &&
      samePushRegistration(registration, snapshot.registration) &&
      sameEventMetadata(event, snapshot.event);
  }

  releaseUnsentPush(
    delivery: PushDeliveryRow,
    leaseId: string,
  ): void {
    this.deferLeasedPush(
      delivery,
      leaseId,
      this.host.pushProviderAdmission(this.host.pushRegistrationRow(delivery.device_id)?.provider ?? "fcm")?.not_before ?? 0,
    );
  }

  retryLeasedPush(
    delivery: PushDeliveryRow,
    leaseId: string,
    retryAt: number,
  ): void {
    this.host.mutateSql(
      `UPDATE push_deliveries SET attempt_count = MIN(attempt_count + 1, 31),
           next_attempt_at = MIN(expires_at, MAX(next_attempt_at, ?)),
           lease_id = NULL, lease_until = 0
       WHERE event_sequence = ? AND device_id = ? AND lease_id = ?`,
      retryAt,
      delivery.event_sequence,
      delivery.device_id,
      leaseId,
    );
  }

  deferLeasedPush(
    delivery: PushDeliveryRow,
    leaseId: string,
    retryAt: number,
  ): void {
    this.host.mutateSql(
      `UPDATE push_deliveries
       SET next_attempt_at = MIN(expires_at, MAX(next_attempt_at, ?)),
           lease_id = NULL, lease_until = 0
       WHERE event_sequence = ? AND device_id = ? AND lease_id = ?`,
      retryAt,
      delivery.event_sequence,
      delivery.device_id,
      leaseId,
    );
  }

  recordProviderFailure(
    provider: "fcm" | "apns" | "unifiedpush",
    floor: PushRetryFloor,
    providerNotBefore: number | undefined,
    now: number,
  ): PushProviderAdmissionRow {
    const current = this.host.pushProviderAdmission(provider);
    if (current === null) throw new Error("push_admission_missing");
    const localNotBefore = saturatingEpochAdd(
      now,
      pushRetryDelayMs(floor, current.failure_count),
    );
    const safeProviderNotBefore =
      typeof providerNotBefore === "number" &&
        Number.isSafeInteger(providerNotBefore)
        ? providerNotBefore
        : 0;
    const notBefore = Math.max(
      current.not_before,
      localNotBefore,
      safeProviderNotBefore,
    );
    this.host.mutateSql(
      `UPDATE push_provider_admission
       SET not_before = ?, failure_count = MIN(failure_count + 1, 31),
           revision = revision + 1
       WHERE provider = ? AND revision = ?`,
      notBefore,
      provider,
      current.revision,
    );
    const updated = this.host.pushProviderAdmission(provider);
    if (updated === null) throw new Error("push_admission_missing");
    return updated;
  }

  resetProviderAdmissionAfterSuccess(
    provider: "fcm" | "apns" | "unifiedpush",
    capturedRevision: number,
    now: number,
  ): void {
    this.host.mutateSql(
      `UPDATE push_provider_admission
       SET not_before = 0, failure_count = 0, revision = revision + 1
       WHERE provider = ? AND revision = ? AND not_before <= ?`,
      provider,
      capturedRevision,
      now,
    );
  }

  pushProviderDue(deviceId: string, cache: Map<string,number>): number {
    const cached=cache.get(deviceId);
    if(cached!==undefined) return cached;
    const due=budgetSql(this.host.ctx.storage.sql).exec<{due:number}>(`SELECT COALESCE(a.not_before,0) AS due
      FROM device_push_registrations r LEFT JOIN push_provider_admission a ON a.provider=r.provider
      WHERE r.device_id=?`,deviceId).toArray()[0]?.due ?? 0;
    cache.set(deviceId,due);
    return due;
  }

  pushServingDue(now: number): number {
    const row=budgetSql(this.host.ctx.storage.sql).exec<{due:number|null}>(`SELECT MIN(MAX(COALESCE(a.not_before,0),?)) AS due
      FROM device_push_registrations r JOIN devices d ON d.device_id=r.device_id
      LEFT JOIN push_provider_admission a ON a.provider=r.provider
      WHERE d.revoked_at IS NULL AND d.expires_at>? AND EXISTS
        (SELECT 1 FROM push_deliveries p WHERE p.device_id=r.device_id LIMIT 1)`,now,now).one();
    return row.due ?? now;
  }

  refreshLeasedPush(
    delivery: PushDeliveryRow,
    leaseId: string,
    now: number,
  ): void {
    const device = this.host.device(delivery.device_id);
    const registration = this.host.pushRegistrationRow(delivery.device_id);
    if (
      device === null ||
      device.revoked_at !== null ||
      device.expires_at <= now ||
      registration === null ||

      registration.token_revision !== device.push_revision
    ) {
      this.deleteLeasedPush(delivery, leaseId);
      return;
    }
    this.host.mutateSql(
      `UPDATE push_deliveries SET
           attempt_count = CASE WHEN target_revision = ?
             THEN attempt_count ELSE 0 END,
           target_revision = ?,
           next_attempt_at = MIN(expires_at, MAX(next_attempt_at, ?)),
           lease_id = NULL, lease_until = 0
       WHERE event_sequence = ? AND device_id = ? AND lease_id = ?`,
      registration.token_revision,
      registration.token_revision,
      this.host.pushAttemptAt(registration.provider, now, delivery.expires_at),
      delivery.event_sequence,
      delivery.device_id,
      leaseId,
    );
  }

  deleteLeasedPush(delivery: PushDeliveryRow, leaseId: string): void {
    this.host.mutateSql(
      `DELETE FROM push_deliveries
       WHERE event_sequence = ? AND device_id = ? AND lease_id = ?`,
      delivery.event_sequence,
      delivery.device_id,
      leaseId,
    );
  }

}
