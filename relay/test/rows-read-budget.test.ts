// SPDX-License-Identifier: MIT
import { seedLegacyDevice } from "./legacy-cloud-fixture";
import { env, evictDurableObject, runInDurableObject } from "cloudflare:test";
import { describe, expect, it, vi } from "vitest";
import { downgradeRetainedHistoryFixture } from "./retained-history-legacy-fixture";
import { AUTHENTICATED_HERMES_FRAME_RATE_LIMIT } from "../src/limits";
import { budgetSql, observeSqlCursor, sqlBudgetFrame, sqlBudgetLabel, withSqlBudget } from "../src/sql-budget";
import { connectHermes, enrollGateway, qualifyMediaGateway } from "./helpers";

async function fixture() {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Budget" });
  const deviceId = crypto.randomUUID();
  const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
  const socket = await connectHermes(gateway.gatewayId, gateway.secret);
  socket.send({ type: "hello", platform: "relay", botId: "" });
  await socket.next();
  await runInDurableObject(gateway.stub, (_instance, state) => {
    const sql = state.storage.sql;
    const rows = `WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<1500)`;
    const expiry = Date.now() + 86_400_000;
    sql.exec(`${rows} INSERT INTO messages
      (channel_id,message_id,direction,content_hash,aad_version,key_version,nonce,ciphertext,expires_at,created_at,revision)
      SELECT ?, 'seed-'||x,'user','seed',2,1,zeroblob(12),zeroblob(16),?,?,1 FROM n`, channel.channelId, expiry, Date.now());
    sql.exec(`${rows} INSERT INTO outbound_requests(request_id,fingerprint_hash,result_json,expires_at)
      SELECT 'seed-'||x,'seed','{}',? FROM n`, expiry);
    sql.exec(`${rows} INSERT INTO app_events
      (event_id,created_at,event_type,channel_id,message_id,direction,aad_version,key_version,nonce,ciphertext,expires_at,snapshot_count,revision)
      SELECT 'seed-'||x,?,'message',?,'seed-'||x,'app_to_hermes',2,1,zeroblob(12),zeroblob(16),?,1,1 FROM n`, Date.now(), channel.channelId, expiry);
    sql.exec(`${rows} INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
      SELECT x,?,0,? FROM n`, deviceId, device.deviceGeneration);
    sql.exec(`${rows} INSERT INTO user_submissions
      (channel_id,client_message_id,content_hash,buffer_id,event_id,event_sequence,expires_at)
      SELECT ?,'seed-'||x,'seed','seed-'||x,'seed-'||x,x,? FROM n`, channel.channelId, expiry);
  });
  return { gateway, channel, deviceId, device, socket };
}

// Observe all SQL, including nested writes and quota checks, not just the hot seam.
async function measure<T>(sql: SqlStorage, work: () => Promise<T>): Promise<{ result: T; rows: number }> {
  const exec = sql.exec;
  let rows = 0;
  sql.exec = function<T extends Record<string, SqlStorageValue>>(query: string, ...values: SqlStorageValue[]) {
    const cursor = exec.call(sql, query, ...values) as SqlStorageCursor<T>;
    return observeSqlCursor(cursor, (delta) => { rows += delta; }, () => { throw new Error("measurement incomplete"); });
  };
  try {
    const result = await work();
    return { result, rows };
  } finally { sql.exec = exec; }
}

describe("retained-row read budgets", () => {
  it("keeps fifty typing frames below eighty rows per frame", async () => {
    const f = await fixture();
    const rows = await runInDurableObject(f.gateway.stub, async (instance, state) => {
      const socket = state.getWebSockets("hermes")[0]!;
      return (await measure(state.storage.sql, async () => {
        for (let i = 0; i < 50; i++) await instance.webSocketMessage(socket, JSON.stringify({
          type: "outbound", requestId: `typing-${i}`, action: { op: "typing", chat_id: f.channel.channelId },
        }));
      })).rows;
    });
    f.socket.close();
    expect(rows).toBeLessThan(4000);
  });

  it("coalesces exact inbound ACK at 1500 retained events into one alarm projection", async () => {
    const f = await fixture();
    const accepted = await f.gateway.stub.submitUserMessage({
      ...f.gateway.access, channelId: f.channel.channelId,
      clientMessageId: "coalescing-ack", text: "Synthetic ACK measurement",
    });
    const incoming = await f.socket.next();
    expect(incoming).toMatchObject({ type: "inbound", bufferId: accepted.bufferId });
    const measurements = await runInDurableObject(f.gateway.stub, async (instance, state) => {
      const project = instance["projectAlarmPlan"];
      let projections = 0;
      instance["projectAlarmPlan"] = (now: number) => {
        projections++;
        return project.call(instance, now);
      };
      const started = performance.now();
      try {
        const server = state.getWebSockets("hermes")[0]!;
        const measured = await measure(state.storage.sql, () => instance.webSocketMessage(
          server, JSON.stringify({ type: "inbound_ack", bufferId: accepted.bufferId }),
        ));
        return {
          projections, rowsRead: measured.rows, elapsedMs: performance.now() - started,
          retainedEvents: state.storage.sql.exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM app_events",
          ).one().count,
          remainingQueue: state.storage.sql.exec<{ count: number }>(
            "SELECT COUNT(*) AS count FROM inbound_queue WHERE buffer_id=?", accepted.bufferId,
          ).one().count,
          plan: project.call(instance, Date.now()),
        };
      } finally { instance["projectAlarmPlan"] = project; }
    });
    f.socket.close();
    console.log("hermes010-inbound-ack", JSON.stringify(measurements));
    expect(measurements.retainedEvents).toBeGreaterThanOrEqual(1500);
    expect(measurements.remainingQueue).toBe(0);
    expect(measurements.projections).toBe(1);
    expect(measurements.plan.inbound_queue.count).toBe(0);
  });

  it("bounds a send and a v2 catch-up page", async () => {
    const f = await fixture();
    const counts = await runInDurableObject(f.gateway.stub, async (instance, state) => {
      const socket = state.getWebSockets("hermes")[0]!;
      const send = await measure(state.storage.sql, () => instance.webSocketMessage(socket, JSON.stringify({
        type: "outbound", requestId: "budget-send", action: { op: "send", chat_id: f.channel.channelId, message_id: "budget-message", content: "hello" },
      })));
      const page = await measure(state.storage.sql, () => instance.readEventsV2({
        ...f.gateway.access, deviceId: f.deviceId, deviceGeneration: f.device.deviceGeneration,
        afterCursor: 1500, limit: 1,
      }));
      expect(page.result.events).toHaveLength(1);
      return { send: send.rows, page: page.rows };
    });
    expect(await f.socket.next()).toMatchObject({ result: { success: true } });
    f.socket.close();
    expect(counts.send).toBeLessThanOrEqual(3_000);
    expect(counts.page).toBeLessThan(500);
  });
});

it("keeps every retention minimum exact and every expiry DELETE indexed", async () => {
  const f = await fixture();
  await runInDurableObject(f.gateway.stub, (instance, state) => {
    const sql = state.storage.sql;
    const now = Date.now();
    for (let i = 0; i < 3; i++) {
      const expiry = now + 86_400_000 + (2 - i) * 1000;
      sql.exec(`INSERT INTO inbound_queue
        (buffer_id,channel_id,client_message_id,aad_version,direction,key_version,nonce,ciphertext,expires_at,created_at,revision)
        VALUES (?,? ,?,2,'app_to_hermes',1,zeroblob(12),zeroblob(16),?,?,1)`, `buffer-${i}`, f.channel.channelId, `queue-${i}`, expiry, now);
      sql.exec("INSERT INTO push_dispatches(sequence,payload_json,expires_at) VALUES (?,'{}',?)", i + 1, expiry);
      sql.exec(`INSERT INTO push_deliveries
        (event_sequence,device_id,next_attempt_at,expires_at,target_revision)
        VALUES (?,?,?, ?,1)`, i + 1, f.deviceId, now + 60_000, expiry);
      sql.exec(`INSERT INTO app_prompts
        (prompt_id,channel_id,prompt_message_id,action_fingerprint_hash,prompt_kind,owner_nonce,owner_connection_nonce,
         state,owner_evidence,aad_version,snapshot_created_at,snapshot_expires_at,snapshot_revision,created_at,expires_at,revision)
        VALUES (?,? ,?,'test','approval','owner','connection','outdated','unknown',2,?,?,1,?,?,1)`,
        `prompt-${i}`, f.channel.channelId, `prompt-message-${i}`, now, now + 60_000, now, expiry);
      sql.exec(`INSERT INTO app_prompt_answers
        (answer_id,prompt_id,channel_id,prompt_message_id,option_id,fingerprint_hash,device_id,device_generation,
         capability_revision,control_message_id,buffer_id,delivery_connection_nonces_json,state,result_json,created_at,expires_at,revision)
        VALUES (?,?,?,?,'option','test',?,?,1,?,?,'[]','outcome_unknown','{}',?,?,1)`,
        `answer-${i}`, `prompt-${i}`, f.channel.channelId, `prompt-message-${i}`, f.deviceId, f.device.deviceGeneration,
        `control-${i}`, `answer-buffer-${i}`, now, expiry);
      sql.exec(`INSERT INTO app_control_actions
        (client_action_id,fingerprint_hash,channel_id,device_id,device_generation,capability_revision,
         control_message_id,hermes_connection_nonce,state,created_at,expires_at)
        VALUES (?,'test',?,?,?,1,?,'connection','requested',?,?)`,
        `action-${i}`, f.channel.channelId, f.deviceId, f.device.deviceGeneration, `control-${i}`, now, expiry);
    }
    const plan = instance["projectAlarmPlan"](now);
    for (const table of ["messages", "inbound_queue", "app_events", "user_submissions", "app_prompts",
      "app_prompt_answers", "app_control_actions", "outbound_requests", "push_dispatches", "push_deliveries", "devices"] as const) {
      const old = sql.exec<{ due: number | null; count: number }>(`SELECT MIN(expires_at) AS due, COUNT(*) AS count FROM ${table}`).one();
      expect(old.count).toBeGreaterThan(0);
      const workDue = table === "app_events"
        ? sql.exec<{ due: number }>("SELECT due FROM retention_cleanup WHERE singleton=1").one().due
        : table === "push_deliveries" ? now + 1000 : Number.POSITIVE_INFINITY;
      // These families also own resumable compaction and orphan-push cleanup.
      expect(plan[table].due).toBe(Math.min(old.due!, workDue));
      expect(plan[table].count).toBe(old.count === 0 ? 0 : 1);
      const explain = sql.exec<{ detail: string }>(`EXPLAIN QUERY PLAN DELETE FROM ${table} WHERE expires_at <= ?`, Date.now()).toArray();
      expect(explain.some((row) => row.detail.includes("USING") && row.detail.includes("INDEX"))).toBe(true);
    }

  });
  f.socket.close();
});

it("matches the old push minimum across leases and expired rows", async () => {
  const gateway = await enrollGateway();
  await runInDurableObject(gateway.stub, (instance, state) => {
    const sql = state.storage.sql;
    const now = Date.now();
    for (const [sequence, next, lease, until, expiry] of [
      [1, now - 1000, null, 0, now + 60_000],
      [2, now - 2000, "active", now + 3000, now + 60_000],
      [3, now - 3000, "expired-lease", now - 1, now + 60_000],
      [4, now - 4000, null, 0, now - 1],
    ] as const) {
      sql.exec(`INSERT INTO push_deliveries
        (event_sequence,device_id,next_attempt_at,expires_at,target_revision,lease_id,lease_until)
        VALUES (?,'device',?,?,1,?,?)`, sequence, next, expiry, lease, until);
    }
    for (let i = 1; i <= 5; i++) {
      const old = sql.exec<{ due: number | null }>(`SELECT MIN(CASE WHEN lease_id IS NOT NULL AND lease_until > ?
        THEN lease_until ELSE next_attempt_at END) AS due FROM push_deliveries WHERE expires_at > ?`, now, now).one().due;
      expect(instance["projectAlarmPlan"](now).pushAttempt.due).toBe(old);
      sql.exec("DELETE FROM push_deliveries WHERE event_sequence=?", i);
    }
  });
});

it("moves blocked push work forward instead of refiring now", async () => {
  const gateway = await enrollGateway();
  await runInDurableObject(gateway.stub, async (instance, state) => {
    const now = Date.now();
    state.storage.sql.exec(`INSERT INTO push_deliveries
      (event_sequence,device_id,next_attempt_at,expires_at,target_revision)
      VALUES (1,'device',?,?,1)`, now - 1, now + 86_400_000);
    const original = instance["operationServingAvailable"];
    instance["operationServingAvailable"] = () => false;
    try {
      await instance["deliverDuePushes"](instance["meta"]()!, now);
      expect(instance["projectAlarmPlan"](now).pushAttempt.due).toBe(now + 30_000);
      await instance["deliverDuePushes"](instance["meta"]()!, now + 1);
      expect(instance["projectAlarmPlan"](now).pushAttempt.due).toBe(now + 30_000);
    } finally { instance["operationServingAvailable"] = original; }
  });
});

it("backs off an unchanged media chain over an hour and resets on progress", async () => {
  const gateway = await enrollGateway();
  await runInDurableObject(gateway.stub, async (instance, state) => {
    let now = Date.now() + 1000;
    const clock = vi.spyOn(Date, "now").mockImplementation(() => now);
    const canProgress = instance["mediaFenceCanProgress"];
    const fence = instance["fenceMediaObject"];
    try {
      state.storage.sql.exec(`INSERT INTO media_actions
        (media_action_id,media_id,state,device_id,device_generation,created_at,expires_at,revision)
        VALUES ('action','media','cancel_pending','device','generation',?,?,1)`, now, now + 86_400_000);
      state.storage.sql.exec(`INSERT INTO media_objects
        (media_id,media_action_id,r2_key,state,direction,plaintext_size,encoded_size,
         physical_attempt_id,envelope_key_version,created_at,expires_at,revision)
        VALUES ('media','action','key','DELETE_PENDING','app_to_hermes',1,1,'attempt',1,?,?,1)`, now, now - 1);
      instance["mediaFenceCanProgress"] = () => true;
      instance["fenceMediaObject"] = async () => false;
      instance["commitAlarmMutation"](() => {});
      await instance["settleAlarmReconciliation"]();
      const end = now + 3_600_000;
      let wakes = 0;
      while (now < end) {
        now = (await state.storage.getAlarm())!;
        await instance.alarm();
        await instance["settleAlarmReconciliation"]();
        const due = (await state.storage.getAlarm())!;
        expect(due - now).toBeGreaterThanOrEqual(2000);
        expect(due - now).toBeLessThanOrEqual(60_000);
        wakes++;
      }
      expect(wakes).toBeLessThan(70);
      // New chain progress breaks the wait immediately, even during old backoff.
      state.storage.sql.exec("UPDATE media_objects SET revision=revision+1 WHERE media_id='media'");
      instance["commitAlarmMutation"](() => {});
      await instance["settleAlarmReconciliation"]();
      expect(await state.storage.getAlarm()).toBe(now + 1000);
      // The delete family uses the same per-chain retry state, independently.
      const done = instance["beginMediaRetry"]("mediaDelete", "media", "key")!;
      done();
      expect(instance["mediaRetryDue"]("mediaDelete", "media", "key", now)).toBe(now + 2000);
      expect(instance["beginMediaRetry"]("mediaDelete", "media", "key")).toBeNull();
    } finally {
      instance["mediaFenceCanProgress"] = canProgress;
      instance["fenceMediaObject"] = fence;
      // Keep the real runtime from firing a synthetic future clock's fixture.
      state.storage.sql.exec("DELETE FROM media_objects");
      state.storage.sql.exec("DELETE FROM media_actions");
      await state.storage.deleteAlarm();
      clock.mockRestore();
    }
  });
});

it("keeps rate counts exact without projecting an alarm, including rollover", async () => {
  const gateway = await enrollGateway();
  await runInDurableObject(gateway.stub, (instance, state) => {
    const before = state.storage.kv.get("gateway-alarm-evidence:v1");
    const now = Date.now();
    const start = Math.floor(now / 60_000) * 60_000;
    const clock = vi.spyOn(Date, "now").mockReturnValue(start + 1);
    try {
      for (let i = 0; i < AUTHENTICATED_HERMES_FRAME_RATE_LIMIT; i++) expect(instance["consumeHermesFrameRate"]()).toBe(true);
      expect(instance["consumeHermesFrameRate"]()).toBe(false);
      expect(instance["consumeAppFrameRate"]()).toBe(true);
      clock.mockReturnValue(start + 60_000);
      expect(instance["consumeHermesFrameRate"]()).toBe(true);
      expect(state.storage.sql.exec<{ request_count: number }>(
        "SELECT request_count FROM rate_windows WHERE scope='authenticated_hermes_frames'").one().request_count).toBe(1);
      expect(state.storage.kv.get("gateway-alarm-evidence:v1")).toBe(before);
    } finally { clock.mockRestore(); }
  });
});

it("purges after sixty seconds of frames and on an alarm without deleting live rows", async () => {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Expiry" });
  const socket = await connectHermes(gateway.gatewayId, gateway.secret);
  socket.send({ type: "hello", platform: "relay", botId: "" });
  await socket.next();
  await runInDurableObject(gateway.stub, async (instance, state) => {
    const start = Date.now();
    const clock = vi.spyOn(Date, "now").mockReturnValue(start);
    try {
      instance["purgeExpiredRows"](start);
      for (const [id, expiry] of [["expired", start + 1], ["live", start + 120_000]] as const) {
        state.storage.sql.exec("INSERT INTO outbound_requests(request_id,fingerprint_hash,result_json,expires_at) VALUES (?,'test','{}',?)", id, expiry);
      }
      const frame = JSON.stringify({ type: "outbound", requestId: "expiry-typing", action: { op: "typing", chat_id: channel.channelId } });
      const server = state.getWebSockets("hermes")[0]!;
      clock.mockReturnValue(start + 59_999);
      await instance.webSocketMessage(server, frame);
      expect(state.storage.sql.exec("SELECT 1 FROM outbound_requests WHERE request_id='expired'").toArray()).toHaveLength(1);
      clock.mockReturnValue(start + 60_000);
      await instance.webSocketMessage(server, frame);
      expect(state.storage.sql.exec("SELECT 1 FROM outbound_requests WHERE request_id='expired'").toArray()).toHaveLength(0);
      expect(state.storage.sql.exec("SELECT 1 FROM outbound_requests WHERE request_id='live'").toArray()).toHaveLength(1);
      state.storage.sql.exec("INSERT INTO outbound_requests(request_id,fingerprint_hash,result_json,expires_at) VALUES ('alarm','test','{}',?)", start + 60_001);
      instance["commitAlarmMutation"](() => {});
      await instance["settleAlarmReconciliation"]();
      clock.mockReturnValue(start + 60_001);
      await instance.alarm();
      await instance["settleAlarmReconciliation"]();
      expect(state.storage.sql.exec("SELECT request_id FROM outbound_requests").toArray()).toEqual([{ request_id: "live" }]);
    } finally { clock.mockRestore(); }
  });
  socket.close();
});

it("logs one private-free budget after draining cursors, and separates async entries", async () => {
  const f = await fixture();
  await runInDurableObject(f.gateway.stub, async (_instance, state) => {
    const logged = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      await Promise.all([
        withSqlBudget("fetch", async () => {
          sqlBudgetLabel("projectAlarmPlan", () => {
            budgetSql(state.storage.sql).exec("SELECT * FROM messages").toArray();
            budgetSql(state.storage.sql).exec("SELECT * FROM app_events").toArray();
          });
          await Promise.resolve();
        }),
        withSqlBudget("webSocketMessage", async () => {
          sqlBudgetFrame({ action: { op: "typing", content: "PRIVATE-TEXT" } });
          sqlBudgetLabel("purgeExpiredRows", () => {
            budgetSql(state.storage.sql).exec("SELECT * FROM outbound_requests").toArray();
            budgetSql(state.storage.sql).exec("SELECT * FROM user_submissions").toArray();
          });
          await Promise.resolve();
        }),
      ]);
      expect(logged).toHaveBeenCalledTimes(2);
      const reports = logged.mock.calls.map(([line]) => JSON.parse(String(line)) as {
        kind: string; entry: string; op: string; rowsRead: number; rowsWritten:number; top: [string, number][];
      });
      expect(reports).toEqual(expect.arrayContaining([
        { kind: "sql_budget", entry: "fetch", op: "other", rowsRead: 3000, rowsWritten:0, top: [["projectAlarmPlan", 3000]] },
        { kind: "sql_budget", entry: "webSocketMessage", op: "typing", rowsRead: 3000, rowsWritten:0, top: [["purgeExpiredRows", 3000]] },
      ]));
      await withSqlBudget("alarm", async () => {
        budgetSql(state.storage.sql).exec("SELECT 1").toArray();
      });
      expect(logged).toHaveBeenCalledTimes(2);
      expect(JSON.stringify(reports)).not.toContain("PRIVATE-TEXT");
    } finally { logged.mockRestore(); }
  });
  f.socket.close();
});

it("also bounds delete wakes when a settled chain cannot reach its bucket", async () => {
  const gateway = await enrollGateway();
  await qualifyMediaGateway(gateway);
  await runInDurableObject(gateway.stub, async (instance, state) => {
    let now = Date.now() + 1000;
    const clock = vi.spyOn(Date, "now").mockImplementation(() => now);
    try {
      const meta = instance["meta"]()!;
      const qualification = instance["mediaQualification"](meta)!;
      state.storage.sql.exec(`INSERT INTO media_actions
        (media_action_id,media_id,state,device_id,device_generation,created_at,expires_at,revision)
        VALUES ('action','media','cancelled','device','generation',?,?,1)`, now, now + 86_400_000);
      state.storage.sql.exec(`INSERT INTO media_objects
        (media_id,media_action_id,r2_key,state,direction,plaintext_size,encoded_size,
         physical_attempt_id,envelope_key_version,r2_etag,created_at,expires_at,revision)
        VALUES ('media','action','key','FENCED','app_to_hermes',1,1,'attempt',1,'terminal',?,?,2)`, now, now - 1);
      for (const [id, kind, status, condition, etag, size, settled] of [
        ["initial", "INITIAL_MARKER", "SETTLED", null, "initial", 24, now],
        ["terminal", "TERMINAL_MARKER", "SETTLED", "initial", "terminal", 24, now],
        ["delete", "DELETE", "PREPARED", "terminal", null, null, null],
      ] as const) {
        state.storage.sql.exec(`INSERT INTO media_object_writes
          (write_id,media_id,r2_key,write_kind,state,condition_etag,result_etag,result_size,
           writer_may_exist,qualification_id,lifecycle_revision,object_revision,created_at,settled_at)
          VALUES (?,'media','key',?,?,?,?,?,0,?,?,1,?,?)`,
          id, kind, status, condition, etag, size, qualification.qualificationId, meta.revision, now, settled);
      }
      instance.testSetMediaBucket(null);
      instance["commitAlarmMutation"](() => {});
      await instance["settleAlarmReconciliation"]();
      expect(instance["projectAlarmPlan"](now).mediaDelete.due).toBe(now + 1000);
      const end = now + 3_600_000;
      let wakes = 0;
      while (now < end) {
        now = (await state.storage.getAlarm())!;
        await instance.alarm();
        await instance["settleAlarmReconciliation"]();
        const due = (await state.storage.getAlarm())!;
        expect(due - now).toBeGreaterThanOrEqual(2000);
        expect(due - now).toBeLessThanOrEqual(60_000);
        wakes++;
      }
      expect(wakes).toBeLessThan(70);
    } finally {
      state.storage.sql.exec("DELETE FROM media_object_writes");
      state.storage.sql.exec("DELETE FROM media_objects");
      state.storage.sql.exec("DELETE FROM media_actions");
      await state.storage.deleteAlarm();
      clock.mockRestore();
    }
  });
});

it("purges repeated device and event statements inside a real alarm budget", async () => {
  const f = await fixture();
  for (let i = 0; i < 3; i++) await seedLegacyDevice(f.gateway);
  await runInDurableObject(f.gateway.stub, async (instance, state) => {
    const now = Date.now();
    state.storage.sql.exec("UPDATE devices SET expires_at=? WHERE device_id != ?", now - 1, f.deviceId);
    state.storage.sql.exec("UPDATE app_events SET expires_at=? WHERE sequence<=3", now - 1);
    await instance.alarm();
    expect(state.storage.sql.exec("SELECT 1 FROM devices WHERE device_id != ?", f.deviceId).toArray()).toHaveLength(0);
    expect(state.storage.sql.exec("SELECT 1 FROM app_events WHERE sequence<=3").toArray()).toHaveLength(0);
  });
  f.socket.close();
});

it("never reads a cursor after its owner has released it", async () => {
  let closed = false;
  const cursor = {
    columnNames: [],
    get rowsRead() { if (closed) throw new Error("closed cursor"); return 1; },
    toArray() { if (closed) throw new Error("closed cursor"); return []; },
  };
  await expect(withSqlBudget("alarm", async () => {
    budgetSql({ exec: () => cursor } as unknown as SqlStorage).exec("DELETE");
    closed = true;
  })).resolves.toBeUndefined();
});

it("reports every seeded entry budget and the indexes chosen by real queries", async () => {
  const f = await fixture();

  await runInDurableObject(f.gateway.stub, async (instance, state) => {
    const sql = state.storage.sql;
    const exec = sql.exec;
    const plans = new Set<string>();
    sql.exec = function<T extends Record<string, SqlStorageValue>>(query: string, ...values: SqlStorageValue[]) {
      if (!query.startsWith("EXPLAIN") && /push_deliveries|event_recipients|CROSS JOIN media_actions/.test(query)) {
        for (const row of exec.call(sql, `EXPLAIN QUERY PLAN ${query}`, ...values).toArray()) {
          if (typeof row.detail === "string") plans.add(row.detail);
        }
      }
      return exec.call(sql, query, ...values) as SqlStorageCursor<T>;
    };
    try {
      const server = state.getWebSockets("hermes")[0]!;
      const entry = async (op: string, work: () => Promise<unknown>) => {
        const measured = await measure(sql, work);
        console.log(JSON.stringify({ kind: "sql_budget", entry: "fixture", op, rowsRead: measured.rows, top: [["wholeEntry", measured.rows]] }));
      };
      await entry("typing", () => instance.webSocketMessage(server, JSON.stringify({
        type: "outbound", requestId: "measure-typing", action: { op: "typing", chat_id: f.channel.channelId },
      })));
      await entry("send", () => instance.webSocketMessage(server, JSON.stringify({
        type: "outbound", requestId: "measure-send", action: { op: "send", chat_id: f.channel.channelId, message_id: "measure-send", content: "hi" },
      })));
      await entry("app_send", () => withSqlBudget("fetch", () => instance.submitUserMessage({
        ...f.gateway.access, channelId: f.channel.channelId, clientMessageId: "measure-app", text: "hi",
      })));
      await entry("readEventsV2", () => instance.readEventsV2({
        ...f.gateway.access, deviceId: f.deviceId, deviceGeneration: f.device.deviceGeneration, afterCursor: 1500, limit: 1,
      }));
      await entry("registerDevice", () => withSqlBudget("fetch", () => instance.registerDevice({ ...f.gateway.access, deviceId: f.deviceId })));
      await entry("getStatus", () => withSqlBudget("fetch", () => instance.getStatus(f.gateway.access)));
      await entry("alarm", () => instance.alarm());
      instance["backfillPushDeliveries"](Date.now(), f.deviceId);
      instance["deleteCompletedEvents"](Date.now(), f.deviceId, 1500);
      console.log(JSON.stringify({ kind: "query_plans", plans: [...plans].sort() }));
      expect([...plans].some((detail) => detail.includes("event_recipients_device_ack"))).toBe(true);
      expect([...plans].some((detail) => /SEARCH action USING INDEX .* \(media_id=\?\)/.test(detail))).toBe(true);
      const indexes = sql.exec<{ name: string }>("PRAGMA index_list(push_deliveries)").toArray();
      for (const { name } of indexes) {
        if (name.startsWith("sqlite_autoindex")) continue;
        expect([...plans].some((detail) => detail.includes(name)), name).toBe(true);
      }
    } finally { sql.exec = exec; }
  });
  f.socket.close();
});

it("stops media proof work once each family's earliest due is known", async () => {
  const gateway = await enrollGateway();
  await runInDurableObject(gateway.stub, (instance, state) => {
    const now = Date.now();
    for (let i = 0; i < 3; i++) {
      state.storage.sql.exec(`INSERT INTO media_actions
        (media_action_id,media_id,state,device_id,device_generation,created_at,expires_at,revision)
        VALUES (?,?,'cancel_pending','device','generation',?,?,1)`, `action-${i}`, `media-${i}`, now, now + 86_400_000);
      state.storage.sql.exec(`INSERT INTO media_objects
        (media_id,media_action_id,r2_key,state,direction,plaintext_size,encoded_size,
         physical_attempt_id,envelope_key_version,created_at,expires_at,revision)
        VALUES (?,?,?,'DELETE_PENDING','app_to_hermes',1,1,'attempt',1,?,?,1)`, `media-${i}`, `action-${i}`, `key-${i}`, now, now - 1);
    }
    const fence = vi.spyOn(instance as unknown as { mediaFenceCanProgress: () => boolean }, "mediaFenceCanProgress").mockReturnValue(true);
    const candidates = vi.spyOn(instance as unknown as { settledMediaCandidates: () => { media_id: string; r2_key: string }[] }, "settledMediaCandidates").mockReturnValue([
      { media_id: "one", r2_key: "one" }, { media_id: "two", r2_key: "two" },
    ]);
    const proof = vi.spyOn(instance as unknown as { settledMediaChain: () => { deletion: null } }, "settledMediaChain").mockReturnValue({ deletion: null });
    try {
      const plan = instance["projectAlarmPlan"](now);
      expect(plan.mediaFence.due).toBe(now + 1000);
      expect(plan.mediaDelete.due).toBe(now + 1000);
      expect(fence).toHaveBeenCalledTimes(1);
      expect(proof).toHaveBeenCalledTimes(1);
    } finally { fence.mockRestore(); candidates.mockRestore(); proof.mockRestore(); }
    state.storage.sql.exec("UPDATE media_objects SET state='FENCED' WHERE media_id='media-1'");
    state.storage.sql.exec("UPDATE media_actions SET media_id=NULL WHERE media_action_id='action-2'");
    const old = state.storage.sql.exec<{ due: number | null }>(`SELECT MIN(action.created_at+?) AS due
      FROM media_actions action LEFT JOIN media_objects object ON object.media_id=action.media_id
      WHERE action.media_id IS NULL OR object.state='FENCED'`, 30 * 86_400_000).one().due;
    expect(instance["projectAlarmPlan"](now).mediaCeiling.due).toBe(old);
  });
});

it("bounds budget labels, picks the costly op, and survives a failed log sink", async () => {
  const f = await fixture();
  await runInDurableObject(f.gateway.stub, async (_instance, state) => {
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      await withSqlBudget("webSocketMessage", async () => {
        sqlBudgetFrame({ action: { op: "prompt" } });
        for (let i = 0; i < 40; i++) sqlBudgetLabel(`label-${i}`, () => {
          for (const row of budgetSql(state.storage.sql).exec("SELECT 1 FROM messages")) void row;
        });
        sqlBudgetFrame({ action: { op: "typing" } });
        budgetSql(state.storage.sql).exec("SELECT 1").one();
      });
      expect(log).toHaveBeenCalledTimes(1);
      const report = JSON.parse(log.mock.calls[0]![0] as string);
      expect(report).toMatchObject({ op: "prompt", rowsRead: 60_000, truncated: true });
      expect(report.top.length).toBeLessThanOrEqual(32);
      log.mockImplementation(() => { throw new Error("log unavailable"); });
      await expect(withSqlBudget("alarm", async () => {
        budgetSql(state.storage.sql).exec("SELECT 1 FROM messages").toArray();
        budgetSql(state.storage.sql).exec("SELECT 1 FROM app_events").toArray();
        return "done";
      })).resolves.toBe("done");
    } finally { log.mockRestore(); }
  });
  f.socket.close();
});

it("does not skip purge after a backwards clock step", async () => {
  const gateway = await enrollGateway();
  await runInDurableObject(gateway.stub, (instance, state) => {
    const now = Date.now();
    instance["purgeExpiredRows"](now + 1000);
    state.storage.sql.exec("INSERT INTO outbound_requests(request_id,fingerprint_hash,result_json,expires_at) VALUES ('past','test','{}',?)", now - 1);
    instance["purgeExpiredRowsThrottled"](now);
    expect(state.storage.sql.exec("SELECT 1 FROM outbound_requests WHERE request_id='past'").toArray()).toHaveLength(0);
  });
});

it("reuses an expired send key inside the purge throttle", async () => {
  const gateway = await enrollGateway();
  const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Reuse" });
  const socket = await connectHermes(gateway.gatewayId, gateway.secret);
  socket.send({ type: "hello", platform: "relay", botId: "" });
  await socket.next();
  const frame = { type: "outbound", requestId: "reuse-send", action: { op: "send", chat_id: channel.channelId, content: "hi" } };
  socket.send(frame);
  expect(await socket.next()).toMatchObject({ result: { success: true } });
  await runInDurableObject(gateway.stub, async (instance, state) => {
    instance["purgeExpiredRows"](Date.now());
    state.storage.sql.exec("UPDATE outbound_requests SET expires_at=? WHERE request_id='reuse-send'", Date.now() - 1);
    state.storage.sql.exec("UPDATE messages SET expires_at=? WHERE message_id='reuse-send'", Date.now() - 1);
    state.storage.sql.exec("UPDATE app_events SET expires_at=? WHERE message_id='reuse-send'", Date.now() - 1);
    await instance.webSocketMessage(state.getWebSockets("hermes")[0]!, JSON.stringify({ ...frame, action: { ...frame.action, content: "new body" } }));
    expect(state.storage.sql.exec<{ expires_at: number }>("SELECT expires_at FROM outbound_requests WHERE request_id='reuse-send'").one().expires_at).toBeGreaterThan(Date.now());
  });
  expect(await socket.next()).toMatchObject({ result: { success: true } });
  socket.close();
});

it("budgets app RPC work once without an extra fetch wrapper", async () => {
  const f = await fixture();
  await runInDurableObject(f.gateway.stub, async (instance, state) => {
    // Force a measured workload above the log threshold. Status uses ledger
    // counters now, so its natural row count correctly stays below it.
    const original=instance["undeliveredBytes"].bind(instance);
    const workload=vi.spyOn(instance as unknown as {undeliveredBytes:()=>number},"undeliveredBytes").mockImplementation(()=>{
      budgetSql(state.storage.sql).exec("SELECT * FROM messages").toArray();
      budgetSql(state.storage.sql).exec("SELECT * FROM app_events").toArray();
      return original();
    });
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    try {
      await instance.getStatus(f.gateway.access);
      expect(log).toHaveBeenCalledTimes(1);
      expect(JSON.parse(log.mock.calls[0]![0] as string)).toMatchObject({ kind: "sql_budget", entry: "fetch" });
      log.mockClear();
      await withSqlBudget("fetch", () => instance.getStatus(f.gateway.access));
      expect(log).toHaveBeenCalledTimes(1);
    } finally { log.mockRestore(); workload.mockRestore(); }
  });
  f.socket.close();
});

it("checks only newly acknowledged events when another device holds old events", async () => {
  const f = await fixture();
  const otherId = crypto.randomUUID();
  await f.gateway.stub.registerDevice({ ...f.gateway.access, deviceId: otherId });
  await runInDurableObject(f.gateway.stub, async (instance, state) => {
    state.storage.sql.exec(`INSERT INTO event_recipients(event_sequence,device_id,acknowledged,device_generation)
      SELECT sequence,?,0,(SELECT device_generation FROM devices WHERE device_id=?) FROM app_events`, otherId, otherId);
    state.storage.sql.exec("UPDATE app_events SET snapshot_count=2");
    state.storage.sql.exec("UPDATE event_recipients SET acknowledged=1 WHERE device_id=? AND event_sequence<1500", f.deviceId);
    state.storage.sql.exec("UPDATE devices SET last_ack_cursor=1499 WHERE device_id=?", f.deviceId);
    const measured = await measure(state.storage.sql, () => instance.acknowledge({
      ...f.gateway.access, deviceId: f.deviceId, throughCursor: 1500,
    }));
    expect(measured.rows).toBeLessThan(1000);
    expect(state.storage.sql.exec("SELECT COUNT(*) AS count FROM app_events").one().count).toBe(1500);
  });
  f.socket.close();
});

it("reads undelivered bytes from the maintained ledger, not a payload scan", async () => {
  const f = await fixture();
  await runInDurableObject(f.gateway.stub, async (instance, state) => {
    const sql = state.storage.sql;
    const scan = () => sql.exec<{ bytes: number }>(`SELECT
      COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM messages), 0) +
      COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM inbound_queue), 0) +
      COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM app_events), 0) +
      COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM app_prompts), 0) AS bytes`).one().bytes;
    const read = () => measure(sql, async () => instance["undeliveredBytes"]() as number);
    const first = await read();
    expect(first.result).toBe(scan());
    expect(first.result).toBe(2 * 1500 * 28);
    expect(first.rows).toBeLessThanOrEqual(1);
    // Every write shape the relay uses keeps the ledger exact: inserts, a
    // payload rewrite, a payload clear and bulk deletes.
    sql.exec(`INSERT INTO inbound_queue
      (buffer_id,channel_id,client_message_id,aad_version,direction,key_version,nonce,ciphertext,expires_at,created_at,revision)
      VALUES ('ledger',?,'ledger',2,'app_to_hermes',1,zeroblob(12),zeroblob(40),?,?,1)`,
    f.channel.channelId, Date.now() + 86_400_000, Date.now());
    sql.exec("UPDATE messages SET nonce=zeroblob(12), ciphertext=zeroblob(99) WHERE message_id='seed-1'");
    sql.exec("UPDATE messages SET nonce=NULL, ciphertext=NULL WHERE message_id='seed-2'");
    sql.exec("UPDATE app_events SET snapshot_count=2 WHERE sequence<=10");
    sql.exec("DELETE FROM app_events WHERE sequence<=100");
    expect((await read()).result).toBe(scan());
    const status = await measure(sql, () => instance.getStatus(f.gateway.access));
    expect(status.result.undeliveredBytes).toBe(scan());
    // The remaining cost is row counts, not a SUM over every retained payload.
    expect(status.rows).toBeLessThan(2_000);
  });
  f.socket.close();
});

it("rebuilds the undelivered byte ledger for pre-ledger and partially covered schemas", async () => {
  const f = await fixture();
  f.socket.close();
  const scan = (sql: SqlStorage) => sql.exec<{ bytes: number }>(`SELECT
    COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM messages), 0) +
    COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM inbound_queue), 0) +
    COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM app_events), 0) +
    COALESCE((SELECT SUM(LENGTH(nonce) + LENGTH(ciphertext)) FROM app_prompts), 0) AS bytes`).one().bytes;
  const triggers = (sql: SqlStorage) => sql.exec<{ name: string }>(
    "SELECT name FROM sqlite_master WHERE type='trigger' AND name GLOB 'undelivered_bytes_*'",
  ).toArray().map((row) => row.name);
  // Pre-ledger shape: no triggers, no column, and payload written meanwhile.
  await runInDurableObject(f.gateway.stub, (_instance, state) => {
    const sql = state.storage.sql;
    expect(triggers(sql)).toHaveLength(12);
    // The old undelivered-byte schema also predates v17 retained ownership.
    downgradeRetainedHistoryFixture(sql);
    for (const name of triggers(sql)) sql.exec(`DROP TRIGGER ${name}`);
    sql.exec("ALTER TABLE gateway_meta DROP COLUMN undelivered_bytes");
    sql.exec("DELETE FROM messages WHERE message_id='seed-3'");
  });
  await evictDurableObject(f.gateway.stub);
  await runInDurableObject(f.gateway.stub, async (instance, state) => {
    const sql = state.storage.sql;
    expect(triggers(sql)).toHaveLength(12);
    expect(sql.exec("SELECT undelivered_bytes AS bytes FROM gateway_meta").one().bytes).toBe(scan(sql));
    expect((await instance.getStatus(f.gateway.access)).undeliveredBytes).toBe(scan(sql));
    // One lost trigger means writes may have been missed: never trust the total.
    sql.exec("DROP TRIGGER undelivered_bytes_app_events_delete");
    sql.exec("DELETE FROM app_events WHERE sequence<=5");
    sql.exec("UPDATE gateway_meta SET undelivered_bytes = 7");
  });
  await evictDurableObject(f.gateway.stub);
  await runInDurableObject(f.gateway.stub, async (instance, state) => {
    const sql = state.storage.sql;
    expect(triggers(sql)).toHaveLength(12);
    expect((await instance.getStatus(f.gateway.access)).undeliveredBytes).toBe(scan(sql));
  });
});

it("verifies the account schema once per instance, not on every route", async () => {
  const gateway = await enrollGateway();
  const { accountId } = gateway.access;
  await runInDurableObject(env.RELAY_ACCOUNT.getByName(accountId), async (instance, state) => {
    const route = () => measure(state.storage.sql, async () => {
      expect(instance.consumeAppRate({ accountId, kind: "read" })).toMatchObject({ allowed: true });
      expect(instance.getActiveGateway(accountId, gateway.gatewayId)).toEqual(gateway.access);
      expect(instance.listGateways(accountId)).toHaveLength(1);
    });
    await route();
    const warm = await route();
    // Only the account's own rows (meta, reservations, rate window): 19 when
    // written, 90 when every existence check rescanned sqlite_master.
    expect(warm.rows).toBeLessThanOrEqual(24);
  });
});
