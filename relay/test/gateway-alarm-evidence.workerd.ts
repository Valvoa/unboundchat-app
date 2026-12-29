// SPDX-License-Identifier: MIT
/** Listener-free workerd suite. All identities, keys and SQL rows are synthetic.
 * Bundle with esbuild; execute test/gateway-alarm-evidence.workerd.capnp with workerd test.
 * The subclass exists only in this test module; no production RPC is added.
 */
import { ABSOLUTE_MAX_RETENTION_MS } from "../src/limits";
import { GatewayRelay } from "../src/gateway-relay";
import { downgradeRetainedHistoryFixture } from "./retained-history-legacy-fixture";
import {
  ALARM_EVIDENCE_KEY, ALARM_FAMILIES, ALARM_LATE_MS, ALARM_RUNNING_MS,
  ALARM_RECONCILE_LIMIT, assertAlarmEvidenceBytes, alarmHealth, alarmProjection, createAlarmEvidence,
  emptyAlarmPlan, encodeAlarmEvidence, projectAlarmEvidence, readAlarmEvidence,
  type AlarmEvidence, type AlarmFamily,
} from "../src/gateway-alarm-evidence";

function assert(value: unknown, message: string): asserts value {
  if (!value) throw new Error(message);
}
function equal(a: unknown, b: unknown, message: string) {
  assert(JSON.stringify(a) === JSON.stringify(b), message);
}
function throws(work: () => unknown, message: string) {
  let threw = false;
  try { work(); } catch { threw = true; }
  assert(threw, message);
}
const uuid = "11111111-1111-4111-8111-111111111111";
const cases = [
  "fresh", "legacy", "missing", "malformed", "conflicting", "rollback", "overflow",
  "canonical", "byte-boundary", "immediates", "absence", "set-failure", "delete-failure",
  "readback", "stale-set", "stale-delete", "exhaustion", "sync-tail", "logical-physical",
  "claim-on-time", "claim-late", "claim-pending", "claim-future", "claim-orphan",
  "callback-rethrow", "failure-new-obligation", "running-null", "running-age", "purge-retry",
  "purge-recovery", "terminal-malformed", "quarantine", "inspection-drift",
  ...ALARM_FAMILIES.map((family) => `family-${family}`),
] as const;

export class AlarmTestGateway extends GatewayRelay {
  async runCase(name: string, gatewayId: string): Promise<void> {
    const input = { accountId: uuid, accountGeneration: uuid, gatewayId,
      gatewayGeneration: uuid, activationId: uuid, secret: "synthetic-secret-000000000000",
      deliveryKey: "synthetic-delivery-0000000000", tenant: "synthetic-tenant", ownerId: "synthetic" };
    const identity = { kind: "gateway" as const, accountId: uuid, accountGeneration: uuid, gatewayId, gatewayGeneration: uuid };
    assert(await this.initializeEnrollment(input), "initialize");
    assert(this.activateEnrollment({ ...input, reservationId: uuid, tokenDoId: uuid, tokenGeneration: uuid }), "activate");
    await this["reconcileAlarm"]();
    const storage = this.ctx.storage;
    const raw = () => storage.kv.get(ALARM_EVIDENCE_KEY);
    const read = () => {
      const value = readAlarmEvidence(raw(), input);
      assert(value !== null, "valid durable record");
      return value;
    };
    const put = (value: AlarmEvidence) => storage.kv.put(ALARM_EVIDENCE_KEY, encodeAlarmEvidence(value));
    const originalSet = storage.setAlarm.bind(storage), originalDelete = storage.deleteAlarm.bind(storage);
    const originalGet = storage.getAlarm.bind(storage);
    const now = Date.now();
    const originalNow = Date.now;
    Date.now = () => now;
    const add = (due = now + 120_000) => this["mutateSql"](
      "INSERT OR REPLACE INTO outbound_requests(request_id,channel_id,fingerprint_hash,result_json,expires_at) VALUES ('synthetic',NULL,'synthetic','{}',?)", due);
    const remove = () => this["mutateSql"]("DELETE FROM outbound_requests");
    // Fixture writes do not race the reconciler unless the case explicitly enables it.
    this["alarmCallbackActive"] = true;
    const apply = async () => {
      this["alarmCallbackActive"] = false;
      const result = await this["reconcileAlarm"]();
      this["alarmCallbackActive"] = true;
      return result;
    };
    const appliedDue = (due: number): AlarmEvidence => {
      add(due);
      const value = read();
      value.application = "APPLIED"; value.physicalDueAt = due;
      value.appliedRevision = value.revision; value.appliedAt = now;
      put(value);
      return value;
    };
    try {
      if (name.startsWith("family-")) {
        const family = name.slice(7) as AlarmFamily;
        const due = now + 1000;
        const seed = (table: string, overrides: Record<string, SqlStorageValue> = {}) => {
          const columns = storage.sql.exec<{ name: string; type: string; notnull: number; pk: number; dflt_value: string | null }>(
            `PRAGMA table_info(${table})`).toArray();
          const values: Record<string, SqlStorageValue> = {};
          for (const c of columns) {
            if ((!c.notnull && !c.pk) || c.dflt_value !== null) continue;
            values[c.name] = c.type === "INTEGER" ? 1 : c.type === "BLOB" ? new Uint8Array([0]) : uuid;
          }
          for (const c of columns) {
            if (c.name === "expires_at") values[c.name] = now + 120000;
            if (c.name.endsWith("created_at")) values[c.name] = now;
          }
          const has = (key: string, value: SqlStorageValue) => { if (columns.some((c) => c.name === key)) values[key] = value; };
          has("direction", table === "messages" ? "user" : "app_to_hermes"); has("prompt_kind", "approval"); has("owner_evidence", "unknown");
          has("snapshot_expires_at", now + 120000); has("next_attempt_at", now + 120000);
          if (table === "app_prompts") has("state", "open");
          if (table === "app_prompt_answers") has("state", "submitted");
          if (table === "app_control_actions") has("state", "reserved");
          if (table === "media_actions") has("state", "cleanup_pending");
          if (table === "media_objects") has("state", "PREPARING");
          Object.assign(values, overrides);
          this["mutateSql"](`INSERT INTO ${table} (${Object.keys(values).join(",")}) VALUES (${Object.keys(values).map(() => "?").join(",")})`, ...Object.values(values));
        };
        this["commitAlarmMutation"](() => {
          if (family === "pushAttempt") seed("push_deliveries", { next_attempt_at: due });
          else if (family === "promptSnapshot") seed("app_prompts", {
            snapshot_expires_at: due, key_version: 1, nonce: new Uint8Array([0]), ciphertext: new Uint8Array([0]),
          });
          else if (family === "mediaAck") seed("devices", { media_ack_replay_expires_at: due });
          else if (family === "mediaExpiry") seed("media_objects", { expires_at: due });
          else if (family === "mediaCeiling") seed("media_actions", { created_at: due - ABSOLUTE_MAX_RETENTION_MS });
          else if (family === "mediaFence") {
            seed("media_actions", { media_action_id: uuid });
            seed("media_objects", { media_action_id: uuid });
            this["mediaFenceCanProgress"] = () => true;
          } else if (family === "mediaDelete") {
            // This case isolates scheduling's independently actionable chain result;
            // chain authenticity itself is covered by the existing media suites.
            this["hasOrphanMediaWrite"] = () => false;
            this["settledMediaCandidates"] = () => [{ media_id: uuid, r2_key: "synthetic" }];
            Reflect.set(this, "settledMediaChain", () => ({ deletion: null }));
          } else seed(family, { expires_at: due });
        });
        equal(read().plan[family].due, due, "SQL family projected in business commit");
        equal(read().logicalDueAt, due, "SQL family minimum");
        assert(read().pendingRows >= 1, "SQL obligation count");
        return;
      }
      switch (name) {
        case "fresh":
          equal(read().coverage, "COMPLETE", "fresh complete");
          equal(read().application, "APPLIED", "fresh null ack");
          equal(await originalGet(), null, "fresh physical null");
          equal(alarmHealth(alarmProjection(read()), null, now), "HEALTHY", "fresh healthy");
          equal(storage.sql.exec("SELECT MAX(version) AS v FROM _sql_schema_migrations").one(), { v: 17 }, "schema17");
          break;
        case "legacy":
          storage.kv.delete(ALARM_EVIDENCE_KEY);
          downgradeRetainedHistoryFixture(storage.sql);
          storage.sql.exec("DELETE FROM _sql_schema_migrations WHERE version=16");
          this["migrate"]();
          equal(read().coverage, "INCOMPLETE", "legacy incomplete");
          await apply();
          equal(read().coverage, "INCOMPLETE", "ack cannot qualify");
          break;
        case "missing":
          storage.kv.delete(ALARM_EVIDENCE_KEY);
          equal(this["currentAlarmEvidence"](), null, "missing unknown");
          add(); await apply();
          equal(read().coverage, "INCOMPLETE", "missing never fresh");
          break;
        case "malformed":
        case "conflicting": {
          const value = read();
          if (name === "conflicting") value.identity.gatewayGeneration = "22222222-2222-4222-8222-222222222222";
          storage.kv.put(ALARM_EVIDENCE_KEY, name === "malformed" ? "{bad" : encodeAlarmEvidence(value));
          equal(this["currentAlarmEvidence"](), null, "unreadable record is unknown");
          // No repair authority: the record is superseded, never repaired into
          // COMPLETE coverage, and business writes are not frozen behind it.
          add();
          equal(storage.sql.exec("SELECT COUNT(*) AS n FROM outbound_requests").one(), { n: 1 }, "SQL still commits");
          equal(read().coverage, "INCOMPLETE", "superseded record is incomplete");
          equal(read().qualification, null, "no creation marker");
          equal(read().revision, 2, "superseded record restarts its revision");
          assert(await apply(), "superseded record schedules");
          equal(read().coverage, "INCOMPLETE", "apply never completes coverage");
          break;
        }
        case "rollback": {
          const before = raw();
          throws(() => this["commitAlarmMutation"](() => { add(); throw new Error("synthetic"); }), "rollback throw");
          equal(raw(), before, "KV rolled back");
          equal(storage.sql.exec("SELECT COUNT(*) AS n FROM outbound_requests").one(), { n: 0 }, "SQL rolled back");
          break;
        }
        case "overflow": {
          const value = read(); value.revision = Number.MAX_SAFE_INTEGER;
          value.appliedRevision = value.revision; put(value);
          throws(() => add(), "overflow aborts");
          equal(storage.sql.exec("SELECT COUNT(*) AS n FROM outbound_requests").one(), { n: 0 }, "overflow SQL rollback");
          break;
        }
        case "canonical": {
          const value = read(); const json = encodeAlarmEvidence(value);
          equal(readAlarmEvidence(json), value, "canonical roundtrip");
          equal(readAlarmEvidence(json + " "), null, "noncanonical rejected");
          equal(readAlarmEvidence(JSON.stringify({ ...value, content: "private" })), null, "extra key");
          const { updatedAt: _at, ...missing } = value;
          equal(readAlarmEvidence(JSON.stringify(missing)), null, "missing key");
          throws(() => encodeAlarmEvidence({ ...value, updatedAt: -1 }), "chronology");
          throws(() => encodeAlarmEvidence({ ...value, pendingRows: Number.MAX_SAFE_INTEGER + 1 }), "unsafe integer");
          equal(readAlarmEvidence("x".repeat(4097)), null, "oversize");
          break;
        }
        case "byte-boundary": {
          // The fixed record grammar is itself smaller than 4 KiB. Test the byte
          // guard directly at the boundary without adding a padding/content field.
          const atLimit = "é".repeat(2048), overLimit = atLimit + "a";
          equal(new TextEncoder().encode(atLimit).length, 4096, "UTF8 exact4096");
          assertAlarmEvidenceBytes(atLimit);
          throws(() => assertAlarmEvidenceBytes(overLimit), "UTF8 exact4097 rejected");
          equal(readAlarmEvidence(atLimit), null, "4096 still requires closed JSON");
          equal(readAlarmEvidence(overLimit), null, "4097 rejected before parse");
          const exact = read(); exact.identity.gatewayId = "gw-" + "a".repeat(4097);
          const before = raw();
          throws(() => this["commitAlarmMutation"](() => { add(); put(exact!); }), "oversize transactional abort");
          equal(raw(), before, "oversize KV rollback");
          equal(storage.sql.exec("SELECT COUNT(*) AS n FROM outbound_requests").one(), { n: 0 }, "oversize SQL rollback");
          break;
        }
        case "immediates": {
          let value = read();
          const project = (fence: boolean, deletion: boolean, at: number) => {
            const plan = emptyAlarmPlan();
            if (fence) plan.mediaFence = { due: at + 1000, count: 1, generation: 0 };
            if (deletion) plan.mediaDelete = { due: at + 1000, count: 1, generation: 0 };
            value = projectAlarmEvidence(value, plan, at);
          };
          project(true, false, now); const first = value.plan.mediaFence.due;
          project(true, true, now + 1000); const second = value.plan.mediaDelete.due;
          for (let i = 2; i < 20; i++) project(true, true, now + i * 1000);
          equal(value.plan.mediaFence.due, first, "continuous fence due");
          equal(value.plan.mediaDelete.due, second, "independent deletion due");
          project(false, true, now + 20000); equal(value.logicalDueAt, second, "delete survives fence removal");
          project(true, false, now + 21000); assert(value.plan.mediaFence.due! > first!, "new generation");
          break;
        }
        case "absence": {
          let value = appliedDue(now - ALARM_LATE_MS - 1);
          value = projectAlarmEvidence(value, value.plan, now);
          const failed = value.failure; assert(failed !== null, "late retained");
          const plan = emptyAlarmPlan(); plan.outbound_requests = { due: failed.due! - 1, count: 2, generation: 0 };
          value = projectAlarmEvidence(value, plan, now);
          equal(value.failure?.absentAt, null, "lower minimum cannot prove absence");
          break;
        }
        case "set-failure":
          add(); storage.setAlarm = async () => { throw new Error("PRIVATE-ERROR"); };
          equal(await apply(), false, "set failure");
          equal(read().failure?.kind, "SET", "fixed set failure");
          assert(!String(raw()).includes("PRIVATE"), "no raw error");
          break;
        case "delete-failure":
          remove(); storage.deleteAlarm = async () => { throw new Error("synthetic"); };
          // Force a pending delete; already APPLIED null needs no physical effect.
          { const value = read(); value.application = "PENDING"; put(value); }
          equal(await apply(), false, "delete failure");
          equal(read().failure?.kind, "DELETE", "fixed delete failure");
          break;
        case "readback":
          add(); storage.getAlarm = async () => 7;
          equal(await apply(), false, "readback mismatch");
          equal(read().application, "UNKNOWN", "readback stays unknown");
          break;
        case "stale-set": {
          add(now + 120000); let once = true;
          storage.setAlarm = async (due) => { if (once) { once = false; add(now + 240000); } await originalSet(due); };
          assert(await apply(), "stale set repaired");
          equal(await originalGet(), now + 240000, "latest physical set");
          equal(read().physicalDueAt, now + 240000, "latest ack");
          break;
        }
        case "stale-delete": {
          const value = read(); value.application = "PENDING"; put(value); let once = true;
          storage.deleteAlarm = async () => { if (once) { once = false; add(now + 240000); } await originalDelete(); };
          assert(await apply(), "stale delete repaired");
          equal(await originalGet(), now + 240000, "delete restores newest set");
          break;
        }
        case "exhaustion": {
          add(); let writes = 0;
          storage.setAlarm = async (due) => { add(now + 240000 + ++writes); await originalSet(due); };
          equal(await apply(), false, "loop bounded");
          equal(writes, ALARM_RECONCILE_LIMIT, "bounded calls");
          equal(read().uncertainty, "EXHAUSTED", "durable exhaustion");
          break;
        }
        case "sync-tail":
          this["alarmCallbackActive"] = false;
          add(); // No scheduler tail; same caught waitUntil reconciler.
          await this["reconcileAlarm"]();
          equal(read().application, "APPLIED", "sync dispatch");
          equal(await originalGet(), read().physicalDueAt, "sync physical ack");
          break;
        case "logical-physical":
          add(now - ALARM_LATE_MS - 1); await apply();
          equal(read().logicalDueAt, now - ALARM_LATE_MS - 1, "logical retained");
          assert(read().physicalDueAt! >= now, "physical rescheduled now");
          break;
        case "claim-on-time":
        case "claim-late": {
          const due = name === "claim-late" ? now - ALARM_LATE_MS - 1 : now;
          appliedDue(due);
          const claim = this["claimAlarm"](now); assert(claim !== null, "claim attributed");
          equal(read().running, claim, "claim persisted synchronously");
          this["settleAlarmClaim"](claim, false);
          equal(read().failure?.clearedAt ?? null, null, "completion cannot clear itself");
          if (name === "claim-late") equal(read().failure?.kind, "LATE", "late retained");
          break;
        }
        case "claim-pending":
          add(now); equal(this["claimAlarm"](now), null, "pending not attributable");
          equal(read().uncertainty, "UNATTRIBUTED", "pending unknown"); break;
        case "claim-future":
          appliedDue(now + 60000); equal(this["claimAlarm"](now), null, "future not attributable"); break;
        case "claim-orphan": {
          appliedDue(now); this["claimAlarm"](now); this["recoverAlarmClaim"]();
          equal(read().uncertainty, "ORPHAN", "restart preserves unknown");
          equal(read().running, null, "dead claim released");
          equal(read().failure?.kind, "CALLBACK", "unsettled callback retained as failure");
          equal(read().failure?.due, now, "failure names the orphaned obligation");
          storage.setAlarm = async () => {};
          storage.getAlarm = async () => read().physicalDueAt;
          await apply();
          equal(read().uncertainty, "NONE", "new applied revision settles uncertainty");
          equal(alarmHealth(alarmProjection(read()), read().physicalDueAt, now), "FAILED", "orphan not healed by reschedule");
          // The same obligation cannot clear it; a strictly newer on-time one can.
          const same = this["claimAlarm"](now); assert(same !== null, "attributable again");
          this["settleAlarmClaim"](same, false);
          equal(read().failure?.clearedAt, null, "same due keeps failure");
          remove(); appliedDue(now + 1); const newer = this["claimAlarm"](now + 1);
          assert(newer !== null, "newer claim"); this["settleAlarmClaim"](newer, false);
          equal(read().failure?.clearedAt, now, "newer on-time obligation clears");
          equal(alarmHealth(alarmProjection(read()), read().physicalDueAt, now + 1), "UNKNOWN", "settled claim awaits reapply");
          break;
        }
        case "callback-rethrow": {
          appliedDue(now); const failure = new Error("synthetic-callback");
          this["expirePrompts"] = async () => { throw failure; };
          let caught: unknown;
          try { await this.alarm(); } catch (error) { caught = error; }
          equal(caught, failure, "callback rethrows");
          equal(read().failure?.kind, "CALLBACK", "callback fixed evidence");
          break;
        }
        case "failure-new-obligation": {
          appliedDue(now - ALARM_LATE_MS - 1);
          const claim = this["claimAlarm"](now); this["settleAlarmClaim"](claim, false);
          add(now - ALARM_LATE_MS - 1);
          equal(read().failure?.clearedAt, null, "same due cannot clear via revision");
          remove(); assert(read().failure?.absentAt !== null, "absence committed");
          appliedDue(now); const newer = this["claimAlarm"](now);
          assert(newer !== null, "new claim"); this["settleAlarmClaim"](newer, false);
          equal(read().failure?.clearedAt, now, "new on-time obligation clears");
          break;
        }
        case "running-null":
        case "running-age": {
          appliedDue(now); this["claimAlarm"](now); await originalDelete();
          const at = name === "running-age" ? now + ALARM_RUNNING_MS + 1 : now;
          equal(alarmHealth(alarmProjection(read()), await originalGet(), at),
            name === "running-age" ? "UNKNOWN" : "HEALTHY", "running null age rule"); break;
        }
        case "purge-retry":
        case "purge-recovery": {
          add(); await apply(); storage.deleteAlarm = async () => { throw new Error("synthetic-delete"); };
          this["alarmCallbackActive"] = false;
          // The committed tombstone is the purge result; the failed physical
          // delete stays visible as retained evidence until recovery settles it.
          assert(await this["purgeExact"](input, null, null), "purge committed despite failed ack");
          assert(read().terminal, "terminal retained after SQL deletion");
          equal(read().application, "UNKNOWN", "failed ack not applied");
          equal(read().failure?.kind, "DELETE", "delete failure retained");
          storage.deleteAlarm = originalDelete;
          if (name === "purge-recovery") {
            // New instance constructor against the same durable state.
            const recovered = new GatewayRelay(this.ctx, this.env);
            await recovered["reconcileAlarm"]();
          } else assert(await this["purgeExact"](input, null, null), "same-instance retry");
          equal(await originalGet(), null, "terminal null readback");
          equal(read().application, "APPLIED", "terminal acknowledged"); break;
        }
        case "terminal-malformed":
          this["alarmCallbackActive"] = false;
          assert(await this["purgeExact"](input, null, null), "purge");
          storage.kv.put(ALARM_EVIDENCE_KEY, "bad");
          assert(await this["purgeExact"](input, null, null), "SQL tombstone still answers purge");
          equal(storage.kv.get(ALARM_EVIDENCE_KEY), "bad", "malformed evidence is not repaired");
          equal(readAlarmEvidence(storage.kv.get(ALARM_EVIDENCE_KEY)), null, "malformed stays UNKNOWN");
          equal(storage.sql.exec("SELECT COUNT(*) AS n FROM gateway_tombstones").one(), { n: 1 }, "SQL tombstone valid"); break;
        case "quarantine": {
          const before = raw(); const count = storage.sql.exec("SELECT total_changes() AS n").one();
          const observer = new GatewayRelay(this.ctx, { ...this.env, RELAY_OPERATIONS_MODE: "quarantine" });
          await observer.inspectOperationHealth(identity);
          equal(raw(), before, "quarantine KV read-only");
          equal(storage.sql.exec("SELECT total_changes() AS n").one(), count, "quarantine SQL read-only"); break;
        }
        case "inspection-drift": {
          storage.getAlarm = async () => { add(); return originalGet(); };
          const result = await this.inspectOperationHealth(identity);
          assert(result.evidence !== null, "closed health envelope");
          const alarm = result.evidence.alarm;
          assert("version" in alarm && alarm.state === "UNKNOWN" && alarm.projection === null, "drift unknown"); break;
        }
        default: throw new Error("unknown test");
      }
    } finally {
      this["alarmCallbackActive"] = true;
      await this["alarmReconciliation"];
      Date.now = originalNow;
      storage.setAlarm = originalSet; storage.deleteAlarm = originalDelete; storage.getAlarm = originalGet;
      // Leave no live alarm to trigger unrelated cleanup after a test.
      this["alarmCallbackActive"] = true;
      await originalDelete();
    }
  }
}

export default {
  async test(_controller: unknown, env: { GATEWAY_RELAY: DurableObjectNamespace<AlarmTestGateway> }) {
    let passed = 0;
    for (const name of cases) {
      const gatewayId = `gw-alarm-test-${name}`;
      await env.GATEWAY_RELAY.getByName(gatewayId).runCase(name, gatewayId);
      console.log(`PASS ${name}`); passed++;
    }
    console.log(`Alarm contract: ${passed} runtime cases passed`);
  },
};
