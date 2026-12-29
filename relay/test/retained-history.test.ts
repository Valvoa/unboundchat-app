// SPDX-License-Identifier: MIT
import { connectStockFixtureHermes, fixtureRpcOutcome, fixtureRpcValue } from "./stock-fixture";
import { evictDurableObject, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { downgradeRetentionCleanupFixture, downgradeConversationFixture } from "./retained-history-legacy-fixture";
import { withCleanupBudget, type RetentionCleanup } from "../src/retention-cleanup";
import { RetainedHistory } from "../src/retained-history";
import { observeSqlCursor } from "../src/sql-budget";
import { MAX_CHANNEL_RETAINED_BYTES, MAX_RETAINED_RECEIPTS, MAX_CHANNEL_RETAINED_RECEIPTS } from "../src/retained-limits";
import { enrollGateway, withControlledGatewayAlarms, connectHermes } from "./helpers";
describe("bounded retained history separate from active dispatch", () => {
    it("migrates genuine17 registration meters atomically without recounting retained debt", async () => {
        const gateway = await enrollGateway(), deviceId = crypto.randomUUID();
        await gateway.stub.registerDevice({ ...gateway.access, deviceId });
        await gateway.stub.registerPushToken({ ...gateway.access, deviceId, provider: "fcm", token: "synthetic-fcm-token" });
        await runInDurableObject(gateway.stub, (instance, state) => {
            const sql = state.storage.sql;
            downgradeConversationFixture(sql);
            downgradeRetentionCleanupFixture(sql);
            const total = () => sql.exec<{ bytes: number }>("SELECT bytes FROM retained_totals WHERE singleton=1").one().bytes;
            // Genuine17 seeded only FCM. The existing APNs-capable table has
            // no APNs owner row until the new migration seeds it.
            sql.exec("DELETE FROM push_provider_admission WHERE provider='apns'");
            const before = total();
            // APNs, cleanup owners and the v19 metadata-count singleton.
            const migrated = before + 128 + 4 + 3 * 8 + 160 + 144 + 128 + 6 * 8;
            // Preserve the actual prior trigger bodies while removing ONLY the
            // new nullable column's charge; this is the real v17 SQL contract.
            const originals = sql.exec<{ name: string; sql: string }>("SELECT name,sql FROM sqlite_master WHERE type='trigger' AND name GLOB 'retained_device_push_registrations_*'").toArray();
            expect(originals).toHaveLength(3);
            state.storage.transactionSync(() => {
                for (const trigger of originals) sql.exec(`DROP TRIGGER "${trigger.name}"`);
                sql.exec("ALTER TABLE device_push_registrations DROP COLUMN registered_at");
                for (const trigger of originals) {
                    let old = trigger.sql;
                    for (const prefix of ["OLD.", "NEW."]) {
                        const value = `${prefix}"registered_at"`;
                        old = old.replaceAll(`+CASE typeof(${value}) WHEN 'null' THEN 0 WHEN 'text' THEN LENGTH(CAST(${value} AS BLOB)) WHEN 'blob' THEN LENGTH(${value}) ELSE 8 END`, "");
                    }
                    expect(old).not.toContain("registered_at"); sql.exec(old);
                }
                sql.exec("DELETE FROM _sql_schema_migrations WHERE version=18");
            });
            expect(sql.exec<{ version: number }>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version).toBe(17);
            expect(sql.exec<{ name: string }>("PRAGMA table_info(device_push_registrations)").toArray().some(column => column.name === "registered_at")).toBe(false);
            expect(total()).toBe(before);
            const priorTriggers = sql.exec("SELECT name,sql FROM sqlite_master WHERE type='trigger' AND name GLOB 'retained_device_push_registrations_*' ORDER BY name").toArray();
            sql.exec("CREATE TRIGGER refuse_synthetic_v18 BEFORE INSERT ON _sql_schema_migrations WHEN NEW.version=18 BEGIN SELECT RAISE(ABORT,'synthetic_v18_commit_refused'); END");
            try {
                expect(() => instance.testRunMigrations()).toThrow("synthetic_v18_commit_refused");
                expect(sql.exec<{ version: number }>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version).toBe(17);
                expect(sql.exec<{ name: string }>("PRAGMA table_info(device_push_registrations)").toArray().some(column => column.name === "registered_at")).toBe(false);
                expect(sql.exec("SELECT name,sql FROM sqlite_master WHERE type='trigger' AND name GLOB 'retained_device_push_registrations_*' ORDER BY name").toArray()).toEqual(priorTriggers);
                expect(total()).toBe(before);
            } finally { sql.exec("DROP TRIGGER refuse_synthetic_v18"); }
            instance.testRunMigrations();
            expect(sql.exec<{ version: number }>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version).toBe(19);
            expect(sql.exec("SELECT registered_at FROM device_push_registrations").one().registered_at).toBeNull();
            expect(total()).toBe(migrated);
            sql.exec("UPDATE device_push_registrations SET registered_at=? WHERE device_id=?", Date.now(), deviceId);
            expect(total()).toBe(migrated + 8);
            sql.exec("UPDATE device_push_registrations SET registered_at=registered_at+1 WHERE device_id=?", deviceId);
            expect(total()).toBe(migrated + 8);
            sql.exec("UPDATE device_push_registrations SET registered_at=NULL WHERE device_id=?", deviceId);
            expect(total()).toBe(migrated);
            const charge = sql.exec<{ bytes: number }>("SELECT 128+LENGTH(CAST(device_id AS BLOB))+LENGTH(CAST(provider AS BLOB))+LENGTH(token_nonce)+LENGTH(token_ciphertext)+24 AS bytes FROM device_push_registrations WHERE device_id=?", deviceId).one().bytes;
            sql.exec("DELETE FROM device_push_registrations WHERE device_id=?", deviceId);
            expect(total()).toBe(migrated - charge);
            new RetainedHistory(sql).assertCoverage();
        });
    });
    it("meters changed rate-window bytes while same-charge counters avoid ledger writes", async () => {
        const gateway = await enrollGateway();
        await runInDurableObject(gateway.stub, (_instance, state) => {
            const sql = state.storage.sql;
            sql.exec("INSERT INTO rate_windows(scope,window_start,request_count) VALUES ('charge-guard',?,1)", Date.now());
            const total = () => sql.exec<{ bytes: number }>("SELECT bytes FROM retained_totals WHERE singleton=1").one().bytes;
            const original = total();
            const counter = sql.exec("UPDATE rate_windows SET request_count=100000,window_start=window_start+1 WHERE scope='charge-guard'");
            counter.toArray();
            expect(counter.rowsWritten).toBe(1);
            expect(total()).toBe(original);
            sql.exec("UPDATE rate_windows SET scope='charge-guard-longer' WHERE scope='charge-guard'");
            expect(total()).toBe(original + 7);
            sql.exec("UPDATE rate_windows SET scope='charge-guard' WHERE scope='charge-guard-longer'");
            expect(total()).toBe(original);
            sql.exec("DELETE FROM rate_windows WHERE scope='charge-guard'");
            expect(total()).toBeLessThan(original);
        });
    });
    it("keeps successful and stale CAS row authority distinct from real trigger write costs", async () => {
        const gateway = await enrollGateway();
        const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "CAS authority" });
        await runInDurableObject(gateway.stub, (instance) => {
            const mutate = Reflect.get(instance, "mutateSql");
            const changed = Reflect.apply(mutate, instance, ["UPDATE channels SET display_name='Changed' WHERE channel_id=?", channel.channelId]) as SqlStorageCursor<Record<string, SqlStorageValue>> & {
                affectedRows: number;
            };
            changed.toArray();
            expect(changed.affectedRows).toBe(1);
            expect(changed.rowsWritten).toBeGreaterThan(1);
            const stale = Reflect.apply(mutate, instance, ["UPDATE channels SET display_name='Stale' WHERE channel_id=? AND revision=-1", channel.channelId]) as SqlStorageCursor<Record<string, SqlStorageValue>> & {
                affectedRows: number;
            };
            stale.toArray();
            expect(stale.affectedRows).toBe(0);
            expect(stale.rowsWritten).toBe(0);
        });
    });
    it("rolls back dispatch references that would cross the retained channel byte ceiling", async () => {
        const gateway = await enrollGateway();
        const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Channel retained ceiling" });
        await send(gateway, "channel-ceiling-template", channel.channelId, "synthetic source event");
        await runInDurableObject(gateway.stub, (_instance, state) => {
            const sql = state.storage.sql;
            const sequence = sql.exec<{
                sequence: number;
            }>("SELECT sequence FROM app_events WHERE channel_id=?", channel.channelId).one().sequence;
            sql.exec("DELETE FROM active_event_refs WHERE sequence=?", sequence);
            for (let index = 0; index < 15; index++)
                sql.exec("INSERT INTO outbound_requests SELECT ?,channel_id,fingerprint_hash,?,expires_at,fingerprint_key_version FROM outbound_requests WHERE request_id='channel-ceiling-template'", `channel-padding-${index}`, "x".repeat(1024 * 1024));
            const before = sql.exec<{
                bytes: number;
            }>("SELECT bytes FROM retained_usage WHERE channel_id=?", channel.channelId).one().bytes;
            const old = sql.exec<{
                result_json: string;
            }>("SELECT result_json FROM outbound_requests WHERE request_id='channel-ceiling-template'").one().result_json;
            sql.exec("UPDATE outbound_requests SET result_json=? WHERE request_id='channel-ceiling-template'", "x".repeat(MAX_CHANNEL_RETAINED_BYTES - before - 50 + old.length));
            const charged = sql.exec<{
                bytes: number;
            }>("SELECT bytes FROM retained_usage WHERE channel_id=?", channel.channelId).one().bytes;
            expect(charged).toBe(MAX_CHANNEL_RETAINED_BYTES - 50);
            expect(() => state.storage.transactionSync(() => new RetainedHistory(sql).add(sequence, channel.channelId, 1))).toThrow("channel_retention_quota_exceeded");
            expect(sql.exec<{
                count: number;
            }>("SELECT COUNT(*) AS count FROM active_event_refs WHERE sequence=?", sequence).one().count).toBe(0);
            expect(sql.exec<{
                bytes: number;
            }>("SELECT bytes FROM retained_usage WHERE channel_id=?", channel.channelId).one().bytes).toBe(charged);
        });
    });
    it("persists fair channel turns across restart while keeping each channel FIFO and unACKed work", async () => {
        const gateway = await enrollGateway();
        const submittingDeviceId = crypto.randomUUID();
        await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
        const channels = [await gateway.stub.createChannel({ ...gateway.access, displayName: "Fair one" }), await gateway.stub.createChannel({ ...gateway.access, displayName: "Fair two" })];
        const [first, second] = channels;
        if (first === undefined || second === undefined)
            throw new Error("missing_fixture_channel");
        const submissions = [];
        for (const [channelId, id] of [[first.channelId, "first-1"], [first.channelId, "first-2"], [first.channelId, "first-3"], [second.channelId, "quiet-1"], [second.channelId, "quiet-2"]] as const) {
            submissions.push(await gateway.stub.submitUserMessage({ ...gateway.access,
       channelId, clientMessageId: id, text: "synthetic queued" }));
        }
        const socket = await connectStockFixtureHermes(gateway);
        socket.send({ type: "hello", platform: "relay", botId: "" });
        await socket.next();
        expect(await socket.next()).toMatchObject({ bufferId: submissions[0]!.bufferId });
        socket.send({ type: "inbound_ack", bufferId: submissions[0]!.bufferId });
        expect(await socket.next()).toMatchObject({ bufferId: submissions[3]!.bufferId });
        socket.close();
        await evictDurableObject(gateway.stub, { webSockets: "close" });
        const resumed = await connectStockFixtureHermes(gateway);
        resumed.send({ type: "hello", platform: "relay", botId: "" });
        await resumed.next();
        for (const index of [3, 1, 4, 2]) {
            expect(await resumed.next()).toMatchObject({ bufferId: submissions[index]!.bufferId });
            resumed.send({ type: "inbound_ack", bufferId: submissions[index]!.bufferId });
        }
        resumed.send({ type: "going_idle" });
        expect(await resumed.next()).toMatchObject({ type: "going_idle_ack" });
        resumed.close();
        expect((await gateway.stub.getStatus(gateway.access)).queuedMessageCount).toBe(0);
    });
    it("isolates a noisy channel's active and queue allocations from a quiet channel", async () => {
        const gateway = await enrollGateway();
        const noisy = await gateway.stub.createChannel({ ...gateway.access, displayName: "Noisy" });
        const quiet = await gateway.stub.createChannel({ ...gateway.access, displayName: "Quiet" });
        const submittingDeviceId = crypto.randomUUID();
        await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

        await withControlledGatewayAlarms(gateway, async () => {
            for (let i = 0; i < 128; i++)
                await send(gateway, `noisy-${i}`, noisy.channelId, "pending");
            await expect(send(gateway, "noisy-overflow", noisy.channelId, "pending")).rejects.toThrow("outbound_temporarily_unavailable");
            await send(gateway, "quiet-works", quiet.channelId, "quiet accepted");
            for (let i = 0; i < 64; i++)
                await gateway.stub.submitUserMessage({ ...gateway.access,
       channelId: quiet.channelId, clientMessageId: `queue-${i}`, text: "queued" });
            let refusal: unknown;
            try {
                await gateway.stub.submitUserMessage({ ...gateway.access,
       channelId: quiet.channelId, clientMessageId: "queue-overflow", text: "queued" });
            }
            catch (error) {
                refusal = error;
            }
            expect(refusal).toMatchObject({ message: "inbound_queue_quota_exceeded" });
            const third = await gateway.stub.createChannel({ ...gateway.access, displayName: "Third quiet" });
            await expect(gateway.stub.submitUserMessage({ ...gateway.access,
       channelId: third.channelId, clientMessageId: "quiet-queue", text: "queued" })).resolves.toMatchObject({ channelId: third.channelId });
            await runInDurableObject(gateway.stub, (_instance, state) => {
                expect(state.storage.sql.exec("SELECT COUNT(*) AS count FROM app_events WHERE channel_id=?", noisy.channelId).one().count).toBe(128);
                expect(state.storage.sql.exec("SELECT COUNT(*) AS count FROM outbound_requests WHERE request_id='noisy-overflow'").one().count).toBe(0);
            });
        });
    }, 30000);
    it("reserves every quiet channel's eight queue slots at the default shared-account saturation", async () => {
        const gateway = await enrollGateway();
        const channels = await gateway.stub.listChannels(gateway.access);
        while (channels.length < 32)
            channels.push(await gateway.stub.createChannel({ ...gateway.access, displayName: `Queue allocation ${channels.length}` }));
        const submittingDeviceId = crypto.randomUUID();
        await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });

        let accepted = 0;
        const submit = async (index: number, id: string) => { await gateway.stub.submitUserMessage({ ...gateway.access,
       channelId: channels[index]!.channelId, clientMessageId: id, text: "synthetic finite fair admission" }); accepted++; };
        await withControlledGatewayAlarms(gateway, async () => {
            for (let index = 0; index < 4; index++)
                for (let i = 0; i < 64; i++)
                    await submit(index, `noisy-${index}-${i}`);
            for (let i = 0; i < 28; i++)
                await submit(4, `shared-last-${i}`);
            for (let index = 5; index < 32; index++)
                for (let i = 0; i < 8; i++)
                    await submit(index, `quiet-${index}-${i}`);
            expect(accepted).toBe(500);
            let failure: unknown;
            try {
                await submit(31, "beyond-supported-account");
            }
            catch (error) {
                failure = error;
            }
            expect(failure).toMatchObject({ message: "inbound_queue_quota_exceeded" });
            expect((await gateway.stub.getStatus(gateway.access)).queuedMessageCount).toBe(500);
        });
    }, 30000);
    it("keeps retained ciphertext beyond the old byte ceiling while bounding active bytes", async () => {
        const gateway = await enrollGateway();
        const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Retained byte continuity" });
        const active = crypto.randomUUID(), offline = crypto.randomUUID();
        await gateway.stub.registerDevice({ ...gateway.access, deviceId: active });
        await gateway.stub.registerDevice({ ...gateway.access, deviceId: offline });
        await withControlledGatewayAlarms(gateway, async () => {
            for (let index = 0; index < 280; index++) {
                expect(await send(gateway, `large-${index}`, channel.channelId, "🚀".repeat(4000))).toMatchObject({ success: true });
                const page = await gateway.stub.readEvents({ ...gateway.access, deviceId: active, afterCursor: index, limit: 1 });
                await gateway.stub.acknowledge({ ...gateway.access, deviceId: active, throughCursor: page.nextCursor });
            }
            await runInDurableObject(gateway.stub, (_instance, state) => {
                const row = state.storage.sql.exec("SELECT SUM(bytes) AS bytes,SUM(active_bytes) AS active FROM retained_usage").one();
                expect(row.bytes).toBeGreaterThan(8 * 1024 * 1024);
                expect(row.active).toBe(0);
                console.log(JSON.stringify({ kind: "synthetic_retained_storage", events: 280, logicalBytes: row.bytes, sqliteBytes: state.storage.sql.databaseSize, activeBytes: row.active }));
            });
            const page = await gateway.stub.readEvents({ ...gateway.access, deviceId: offline, afterCursor: 0, limit: 1 });
            expect(page.events).toHaveLength(1);
        });
    }, 30000);
    it("separates historical submission and outbound receipts from active admission", async () => {
        const gateway = await enrollGateway();
        const submittingDeviceId = crypto.randomUUID();
        await gateway.stub.registerDevice({ ...gateway.access, deviceId: submittingDeviceId });
        const first = await gateway.stub.createChannel({ ...gateway.access, displayName: "Receipts one" });
        const second = await gateway.stub.createChannel({ ...gateway.access, displayName: "Receipts two" });
        await send(gateway, "receipt-template", first.channelId, "receipt seed");
        await gateway.stub.submitUserMessage({ ...gateway.access,
       channelId: first.channelId, clientMessageId: "submission-template", text: "submission seed" });
        await runInDurableObject(gateway.stub, (_instance, state) => {
            state.storage.sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<2000)
        INSERT INTO user_submissions SELECT channel_id,'historical-'||x,content_hash,buffer_id,event_id,event_sequence,expires_at,fingerprint_key_version FROM n,user_submissions WHERE client_message_id='submission-template'`);
            for (const channelId of [first.channelId, second.channelId])
                state.storage.sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<5000)
        INSERT INTO outbound_requests SELECT ?||'-receipt-'||x,?,fingerprint_hash,result_json,expires_at,fingerprint_key_version FROM n,outbound_requests WHERE request_id='receipt-template'`, channelId, channelId);
        });
        await expect(gateway.stub.submitUserMessage({ ...gateway.access,
       channelId: second.channelId, clientMessageId: "beyond-old-submission-cap", text: "still active" })).resolves.toMatchObject({ channelId: second.channelId });
        await expect(send(gateway, "beyond-old-outbound-cap", second.channelId, "still active")).resolves.toMatchObject({ success: true });
    });
    it("enforces default historical receipt ceilings and keeps hot send reads independent of retained receipt depth", async (ctx) => {
        const gateway = await enrollGateway();
        // The raw quota fixture must stay at exactly 100,000 receipts. Real
        // background hysteresis is exercised separately with controlled turns.
        await withControlledGatewayAlarms(gateway, async () => {
            const channels = [];
            for (let index = 0; index < 10; index++)
                channels.push(await gateway.stub.createChannel({ ...gateway.access, displayName: `Receipt partition ${index}` }));
            const metered = async (id: string, channelId: string) => runInDurableObject(gateway.stub, async (instance, state) => {
                const sql = state.storage.sql, original = sql.exec.bind(sql);
                let rowsRead = 0, rowsWritten = 0, calls = 0, truncated = false;
                Reflect.set(sql, "exec", (...args: Parameters<SqlStorage["exec"]>) => { const cursor = Reflect.apply(original, sql, args); calls++; rowsWritten += cursor.rowsWritten; return observeSqlCursor(cursor, delta => { rowsRead += delta; }, () => { truncated = true; }); });
                try {
                    expect(await Reflect.apply(Reflect.get(instance, "handleOutbound"), instance, [id, { op: "send", chat_id: channelId, content: "synthetic receipt depth" }])).toMatchObject({ success: true });
                    return { rowsRead, rowsWritten, calls, truncated };
                }
                finally {
                    Reflect.set(sql, "exec", original);
                }
            });
            const first = channels[0]!, last = channels[9]!;
            const shallow = await metered("default-receipt-template", first.channelId);
            const seed = async (channelId: string, count: number) => runInDurableObject(gateway.stub, (_instance, state) => {
                state.storage.sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<?)
                 INSERT INTO outbound_requests SELECT ?||'-retained-'||x,?,fingerprint_hash,result_json,expires_at,fingerprint_key_version FROM n,outbound_requests WHERE request_id=CASE WHEN EXISTS(SELECT 1 FROM outbound_requests WHERE request_id='default-receipt-template') THEN 'default-receipt-template' ELSE 'local-receipt-overflow' END`, count, channelId, channelId);
            });
            await seed(first.channelId, MAX_CHANNEL_RETAINED_RECEIPTS - 1);
            await expect(send(gateway, "local-receipt-overflow", first.channelId, "synthetic new content")).resolves.toMatchObject({ success: true });
            for (let index = 1; index < 9; index++)
                await seed(channels[index]!.channelId, MAX_CHANNEL_RETAINED_RECEIPTS);
            const deep = await metered("quiet-after-90k", last.channelId);
            expect(shallow.truncated || deep.truncated).toBe(false);
            expect(deep.rowsRead).toBeLessThan(shallow.rowsRead + 200);
            await ctx.annotate(JSON.stringify({ kind: "actual_hot_send_receipt_depth", shallowReceipts: 0, deepReceipts: 90000, shallow, deep }));
            await seed(last.channelId, MAX_CHANNEL_RETAINED_RECEIPTS - 1);
            await runInDurableObject(gateway.stub,(instance,_state)=> {
                const cleanup=Reflect.apply(Reflect.get(instance,"cleanup"),instance,[]) as RetentionCleanup;
                // Pin the unchanged raw SQL ceiling with a completed channel
                // ranking; separate tests exercise the temporary reserve.
                for (let page=0;page<520;page++) withCleanupBudget(()=>Reflect.apply(Reflect.get(cleanup,"prepareEvents"),cleanup,[last.channelId,Date.now()]));
            });
            // A real admission retires safe history at either hard cap. Raw
            // SQL still cannot bypass the unchanged gateway receipt ceiling.
            await expect(send(gateway, "global-receipt-overflow", last.channelId, "synthetic admitted effect")).resolves.toMatchObject({ success: true });
            await runInDurableObject(gateway.stub, (_instance, state) => {
                // Global oldest-first retirement frees the first channel;
                // the full destination also needs its own admission slot.
                expect(state.storage.sql.exec("SELECT receipts FROM retained_totals").one().receipts).toBe(MAX_RETAINED_RECEIPTS-1);
                expect(state.storage.sql.exec("SELECT COUNT(*) AS n FROM outbound_requests WHERE request_id='global-receipt-overflow'").one().n).toBe(1);
                state.storage.sql.exec(`INSERT INTO outbound_requests
                    SELECT 'unguarded-last-slot',?,fingerprint_hash,result_json,expires_at,fingerprint_key_version FROM outbound_requests LIMIT 1`,first.channelId);
                expect(state.storage.sql.exec("SELECT receipts FROM retained_totals").one().receipts).toBe(MAX_RETAINED_RECEIPTS);
                expect(() => state.storage.sql.exec(`INSERT INTO outbound_requests
                    SELECT 'unguarded-receipt-overflow',channel_id,fingerprint_hash,result_json,expires_at,fingerprint_key_version FROM outbound_requests LIMIT 1`)).toThrow("retained_receipt_quota_exceeded");
            });
        });
    }, 30000);
    it("continues past the old event ceiling while an exact offline generation still owes every event", async (ctx) => {
        const run = async () => {
            const gateway = await enrollGateway();
            const failures: unknown[] = [];
            try {
                const channel = await gateway.stub.createChannel({ ...gateway.access, displayName: "Active continuity" });
                const active = crypto.randomUUID(), offline = crypto.randomUUID();
                const offlineRegistration = await gateway.stub.registerDevice({ ...gateway.access, deviceId: offline });
                await gateway.stub.registerDevice({ ...gateway.access, deviceId: active });
                let shallow: { rowsRead: number; truncated: boolean } | undefined;
                let deep: typeof shallow;
                await withControlledGatewayAlarms(gateway, async () => {
                    try {
                        // Keep every send/read/ACK serial at the actual production methods.
                        // One native callback avoids thousands of fixture RPC crossings.
                        await runInDurableObject(gateway.stub, async (instance, state) => {
                            for (let index = 0; index < 2050; index++) {
                                ctx.signal.throwIfAborted();
                                const action = { op: "send", chat_id: channel.channelId, content: `retained text ${index}` };
                                const emit = () => Reflect.apply(Reflect.get(instance, "handleOutbound"), instance, [`retained-${index}`, action]);
                                if (index === 0 || index === 2049) {
                                    const sql = state.storage.sql, descriptor = Object.getOwnPropertyDescriptor(sql, "exec"), original = sql.exec;
                                    const measured = { rowsRead: 0, truncated: false };
                                    Reflect.set(sql, "exec", (...args: Parameters<SqlStorage["exec"]>) =>
                                        observeSqlCursor(Reflect.apply(original, sql, args), delta => { measured.rowsRead += delta; }, () => { measured.truncated = true; }));
                                    try {
                                        expect(await emit()).toMatchObject({ success: true });
                                    } finally {
                                        if (descriptor === undefined) Reflect.deleteProperty(sql, "exec");
                                        else Object.defineProperty(sql, "exec", descriptor);
                                    }
                                    if (index === 0) shallow = measured;
                                    else deep = measured;
                                } else {
                                    expect(await emit()).toMatchObject({ success: true });
                                }
                                ctx.signal.throwIfAborted();
                                const page = await instance.readEvents({ ...gateway.access, deviceId: active, afterCursor: index, limit: 1 });
                                expect(page.events).toHaveLength(1);
                                expect(page.events[0]!.sequence).toBe(index + 1);
                                ctx.signal.throwIfAborted();
                                expect(await instance.acknowledge({ ...gateway.access, deviceId: active, throughCursor: page.nextCursor })).toMatchObject({ throughCursor: page.nextCursor });
                            }
                        });
                    } catch (error) {
                        // Retain the original failure if alarm restoration also fails.
                        failures.push(error);
                        throw error;
                    }
                });
                ctx.signal.throwIfAborted();
                await evictDurableObject(gateway.stub, { webSockets: "close" });
                let cursor = 0, total = 0;
                while (total < 2050) {
                    ctx.signal.throwIfAborted();
                    const page = await gateway.stub.readEvents({ ...gateway.access, deviceId: offline, afterCursor: cursor, limit: 100 });
                    expect(page.events.length).toBeGreaterThan(0);
                    for (const event of page.events) {
                        total++;
                        expect(event.sequence).toBe(total);
                    }
                    cursor = page.nextCursor;
                }
                expect(total).toBe(2050);
                await runInDurableObject(gateway.stub, (_instance, state) => {
                    expect(state.storage.sql.exec("SELECT COUNT(*) AS count FROM event_recipients WHERE device_id=? AND device_generation=? AND acknowledged=0", offline, offlineRegistration.deviceGeneration).one().count).toBe(2050);
                });
                expect(shallow).toBeDefined();
                expect(deep).toBeDefined();
                expect(shallow!.truncated || deep!.truncated).toBe(false);
                await ctx.annotate(JSON.stringify({ kind: "actual_hot_send_offline_depth", shallowEvents: 0, deepEvents: 2049, shallow, deep }));
                expect(deep!.rowsRead).toBeLessThan(shallow!.rowsRead + 200);
            } catch (error) {
                if (!failures.includes(error)) failures.push(error);
            }
            try {
                await runInDurableObject(gateway.stub, (instance) => {
                    expect(instance.drainOperation({ kind: "gateway", ...gateway.access })).toMatchObject({ active: 0, unknown: 0, bounded: true });
                });
            } catch (error) {
                failures.push(error);
            }
            if (failures.length === 1) throw failures[0];
            if (failures.length > 1) throw new AggregateError(failures, "retained_history_original_and_cleanup_failures");
        };
        // Observe rejection immediately. Timeout/cancellation joins the original
        // run, which stops between fully awaited operations and restores alarms.
        const joined = fixtureRpcOutcome(run());
        ctx.onTestFinished(async () => {
            const outcome = await joined;
            if (ctx.signal.aborted) fixtureRpcValue(outcome);
        });
        fixtureRpcValue(await joined);
    }, 60000);
});
async function send(gateway: Awaited<ReturnType<typeof enrollGateway>>, id: string, channelId: string, content: string) {
    return runInDurableObject(gateway.stub, async (instance) => Reflect.apply(Reflect.get(instance, "handleOutbound"), instance, [id, { op: "send", chat_id: channelId, content }]));
}
