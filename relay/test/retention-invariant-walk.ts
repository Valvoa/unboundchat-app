/// <reference types="vite/client" />
import { runInDurableObject } from "cloudflare:test";
import { afterAll, expect, it, vi } from "vitest";
import { fixedBaseV2Capabilities } from "../src/app-protocol";
import { DEVICE_RETENTION_MS, INACTIVE_DEVICE_MS } from "../src/limits";
import type { RetentionCleanup } from "../src/retention-cleanup";
import { RetentionPressure } from "../src/retention-pressure";
import { connectStockFixtureHermes } from "./stock-fixture";
import { enrollGateway, qualifyMediaGateway, withControlledGatewayAlarms } from "./helpers";
import { measureRows } from "./retention-incident-fixture";
import { capturedRetentionQueries } from "./retention-query-plans";
import { assertCleanupAlarm, assertLedgerAndLinks, assertLiveWorkSurvives, fuzzLimits, injectLimits, owed, protectedEvent, protectedReceipts, rng, snapshot, type Row } from "./retention-invariant-fixture";


export const retentionInvariantParts = ["premigration", "active", "prompt", "global", "bytes"] as const;
export type RetentionInvariantPart = typeof retentionInvariantParts[number];

type WalkMode = "active" | "prompt" | "global";
type WalkCase = { baseSeed: number; mode: WalkMode; index?: number };

export function retentionInvariantWalk(seedBudget?:number, includeByteWalk=true, replay?: WalkCase, part: RetentionInvariantPart | "all" = "all"):void {
if (part !== "all" && !retentionInvariantParts.includes(part)) throw new Error("invalid_retention_invariant_part");
const baseSeeds = [160003, 0xc0ffee, 0xdecafbad];
const maxSeeds = Number(seedBudget ?? import.meta.env.VITE_RETENTION_FUZZ_SEEDS ?? process.env.RETENTION_FUZZ_SEEDS ?? 200);
if(!Number.isInteger(maxSeeds) || maxSeeds<3 || maxSeeds>200) throw new Error("invalid_retention_fuzz_seed_budget");
const timeBudget = Number(import.meta.env.VITE_RETENTION_FUZZ_TIME_MS ?? process.env.RETENTION_FUZZ_TIME_MS ?? 0);
if (!Number.isFinite(timeBudget) || timeBudget < 0) throw new Error("invalid_retention_fuzz_time_budget");
const steps = 300;
if (!replay && (part === "all" || part === "premigration")) it.each(baseSeeds)("pre-migration invariant walk base=%i",async seed=>{
  const {preMigrationWalk}=await import("./retention-premigration-walk");
  await preMigrationWalk(seed);
},120000);
const capabilities = ["history_gap_counts", "interactive_prompts", "private_media"] as const;
const acceptedCapabilities = [...fixedBaseV2Capabilities, ...capabilities];

// Default CI covers exactly two complete 300-step walks per mode, independent
// of runner speed. The separate regression suite always replays known failures.
// An explicit time budget opts into more cases after that fixed minimum.
// VITE_RETENTION_FUZZ_TIME_MS raises the per-mode budget through Vite into
// Workerd; RETENTION_FUZZ_TIME_MS also works when supplied in the worker env.
// An expanded run keeps the same 200 indices, partitioned across three modes.
const modes = ["active", "prompt", "global"] as const;
const allCases: WalkCase[] = replay ? [replay] : baseSeeds.map((baseSeed,index) => ({ baseSeed,mode:modes[index]! }));
const cases = allCases.filter(candidate => part === "all" || part === candidate.mode);
if (cases.length) it.each(cases)(
  "retention invariants base=$baseSeed: $mode pressure index=$index", async ({ baseSeed, mode, index: replayIndex }) => {
  const started = performance.now();
  let completed = 0, maxWrite = 0, maxComplex = 0, maxAlarm = 0, maxFirst = 0, actions = 0;
  for (let index=replayIndex ?? ["active", "prompt", "global"].indexOf(mode);index<(replayIndex === undefined ? maxSeeds : replayIndex+1);index+=3) {
    if (completed>=2 && (performance.now()-started)*(1+1/completed)>timeBudget) break;
    const seed = (baseSeed+index)>>>0, random = rng(seed), trace: string[] = [];
    let uuidCounter = 0;
    const uuids = vi.spyOn(crypto, "randomUUID").mockImplementation(() => `${seed.toString(16).padStart(8,"0")}-0000-4000-8000-${(++uuidCounter).toString(16).padStart(12,"0")}`);
    let now = 2000000000000;
    const clock = vi.spyOn(Date, "now").mockImplementation(() => now);
    try {
    const gateway = await enrollGateway();
    await qualifyMediaGateway(gateway);
    await gateway.stub.testSetNewHermesConnectionDescriptorProfile("rich");
    const channels: string[] = [];
    for (let i=0;i<4;i++) channels.push((await gateway.stub.createChannel({ ...gateway.access, displayName: "Fuzz "+i })).channelId);
    const devices = [crypto.randomUUID(), crypto.randomUUID()];
    for (const deviceId of devices) {
      const device = await gateway.stub.registerDevice({ ...gateway.access, deviceId });
      await gateway.stub.putCapabilityProfile({ ...gateway.access, deviceId, deviceGeneration: device.deviceGeneration, expectedRevision: 0, capabilities: [...capabilities] });
    }
    await withControlledGatewayAlarms(gateway, async alarm => {
      const socket = await connectStockFixtureHermes(gateway);
      try {
        socket.send({ type: "hello", platform: "relay", botId: "" });
        expect(await socket.next()).toMatchObject({ type: "descriptor" });
        await runInDurableObject(gateway.stub, async (instance, state) => {
          const sql = state.storage.sql, server = state.getWebSockets("hermes")[0]!;
          injectLimits(instance, sql);
          const oracle = { exec: sql.exec.bind(sql) };
          let serial = 0;
          const send = server.send.bind(server), remove = Reflect.get(instance, "removeRetainedEvent");
          const createCleanup = Reflect.get(instance, "cleanup");
          let admissionRows: ReturnType<typeof snapshot> | undefined;
          const capacityChecks = ["assertPromptCapacity", "hasEventAndByteCapacity"] as const;
          const originalCapacityChecks = capacityChecks.map(method => Reflect.get(instance, method));
          for (const [index, method] of capacityChecks.entries()) Reflect.set(instance, method, function(...args: unknown[]) {
            // Profile admission can refresh an inactive device before this
            // check, making its old unacknowledged dispatch protected again.
            // Count debt here, before the attempted payload adds any rows.
            admissionRows ??= snapshot(oracle);
            return Reflect.apply(originalCapacityChecks[index], instance, args);
          });
          const handleFrame = Reflect.get(instance, "handleHermesFrame");
          Reflect.set(instance, "handleHermesFrame", async (...args: unknown[]) => {
            try { return await Reflect.apply(handleFrame, instance, args); }
            catch (error) { trace.push(`frameFailure=${error instanceof Error ? error.message : "unknown"}`); throw error; }
          });
          let admitting = false;
          let activeRetirements: { id: SqlStorageValue; before: number; violation: boolean }[] = [];
          let requestedReceipts = 1, requestedChannelReceipts = 1;
          Reflect.set(instance, "cleanup", function() {
            const cleanup = Reflect.apply(createCleanup, instance, []) as RetentionCleanup;
            for (const method of ["compact", "compactAcknowledged", "drainPressure"] as const) {
              const original = cleanup[method].bind(cleanup);
              Reflect.set(cleanup, method, (...args: unknown[]) => {
                const before = snapshot(oracle);
                const result = Reflect.apply(original, cleanup, args);
                assertLiveWorkSurvives(before, snapshot(oracle), now);
                return result;
              });
            }
            const evict = cleanup.evictOne.bind(cleanup);
            cleanup.evictOne = (channel, at, message = null, background = false, cause = "channel", protectedChannel = null) => {
              const previous = admitting; admitting = !background;
              const before = snapshot(oracle);
              try {
                const result = evict(channel, at, message, background, cause, protectedChannel);
                assertLiveWorkSurvives(before, snapshot(oracle), at);
                return result;
              }
              finally { admitting = previous; }
            };
            return cleanup;
          });
          let lastResult: { success?: boolean; error?: unknown } | undefined;
          const losses = new Map<string, number>();
          const lossDetails = new Map<string, Set<number>>();
          const received = new Map<string, Set<number>>();
          const pendingLosses = new Map<SqlStorageValue, { channel: SqlStorageValue; sequence: number; devices: Row[] }>();
          const gapAcks = new Map<string, number>();
          const shown = new Map<string, { through: number; count: number; sequences: number[] }>();
          const mediaBody = new TextEncoder().encode("seed media");
          const mediaSha = [...new Uint8Array(await crypto.subtle.digest("SHA-256", mediaBody))].map(x => x.toString(16).padStart(2,"0")).join("");
          const key = (device: Row, channel: SqlStorageValue) => `${device.device_id}/${device.device_generation}/${channel}`;
          const settleLosses = (rows: ReturnType<typeof snapshot>) => {
            for (const [id, loss] of pendingLosses) if (!rows.app_events!.some(event=>event.event_id===id)) {
              for (const device of loss.devices) if (rows.devices!.some(current=>current.device_id===device.device_id && current.device_generation===device.device_generation)) {
                const k = key(device,loss.channel), details = lossDetails.get(k) ?? new Set<number>();
                details.add(loss.sequence); lossDetails.set(k,details); losses.set(k,details.size);
              }
            }
            pendingLosses.clear();
          };
          const forget = (id: string) => {
            for (const entry of losses.keys()) if (entry.startsWith(id+"/")) losses.delete(entry);
            for (const entry of shown.keys()) if (entry.startsWith(id+"/")) shown.delete(entry);
            for (const entry of lossDetails.keys()) if (entry.startsWith(id+"/")) lossDetails.delete(entry);
            for (const entry of received.keys()) if (entry.startsWith(id+"/")) received.delete(entry);
          };
          Reflect.set(instance, "removeRetainedEvent", function(event: Row, at: number, countMissed = true) {
            const before = snapshot(oracle), stored = before.app_events!.find(row => row.sequence === event.sequence)!;
            const recipients = countMissed && stored.event_type === "message_created" && !before.app_prompts!.some(prompt => prompt.channel_id === stored.channel_id && prompt.prompt_message_id === stored.message_id)
              ? owed(before, stored, at) : [];
            if (Number(stored.expires_at)>at && owed(before,stored,at,true).length>0) {
              const channel = before.retained_usage!.find(row => row.channel_id === stored.channel_id)!;
              const total = before.retained_totals![0]!;
              const cap = Number(channel.events)>=fuzzLimits.channelEvents || Number(total.events)>=fuzzLimits.events ||
                Number(channel.receipts)+requestedChannelReceipts>fuzzLimits.channelReceipts || Number(total.receipts)+requestedReceipts>fuzzLimits.receipts ||
                Number(channel.bytes)>=fuzzLimits.channelBytes || Number(total.bytes)>=fuzzLimits.bytes-65536;
              activeRetirements.push({ id: stored.event_id!, before: Math.max(0,...before.app_events!.map(row=>Number(row.sequence))), violation: !admitting || !cap });
            }
            Reflect.apply(remove, instance, [event, at, countMissed]);
            assertLiveWorkSurvives(before, snapshot(oracle), at);
            pendingLosses.set(stored.event_id!, { channel: event.channel_id!, sequence: Number(event.sequence), devices: recipients });
          });
          server.send = (data: string | ArrayBuffer | ArrayBufferView) => {
            if (typeof data === "string") for (const line of data.trim().split("\n")) {
              const frame = JSON.parse(line) as { type?: string; result?: typeof lastResult };
              if (frame.type === "outbound_result") lastResult = frame.result;
            }
            send(data);
          };
          const hermes = async (channel: string, prompt = false): Promise<{ success?: boolean; error?: unknown } | undefined> => {
            const id = ++serial;
            requestedReceipts = requestedChannelReceipts = prompt ? 2 : 1;
            lastResult = undefined;
            await instance.webSocketMessage(server, JSON.stringify({ type: "outbound", requestId: seed.toString(16).padStart(16,"0")+id.toString(16).padStart(16,"0"), action: prompt
              ? { op: "prompt", chat_id: channel, content: "Approve?", prompt_kind: "approval", prompt_id: "abcdef."+id.toString(16).padStart(8,"0"), timeout_s: 60,
                options: [{ id: "once", label: "Allow Once", style: "primary" }, { id: "deny", label: "Deny", style: "danger" }], reply_to: null, metadata: {} }
              : { op: "send", chat_id: channel, content: `message ${id}` } }));
            expect(server.readyState, "A: capacity refusal closed the Hermes socket").toBe(WebSocket.OPEN);
            return lastResult;
          };
          const admission = (device: Row) => ({ ...gateway.access, deviceId: String(device.device_id), deviceGeneration: String(device.device_generation),
            capabilityRevision: Number(device.capability_revision), acceptedCapabilities });
          const page = async (device: Row) => {
            const result = await instance.readEventsV2({ ...admission(device), afterCursor: Number(device.last_ack_cursor), limit: 5 });
            settleLosses(snapshot(oracle));
            gapAcks.set(String(device.device_id), result.nextCursor);
            if (result.kind === "events") {
              const k = `${device.device_id}/${device.device_generation}`, seen = received.get(k) ?? new Set<number>();
              for (const event of result.events) seen.add(event.sequence);
              received.set(k,seen);
            }
            if (result.kind === "gap") for (const missed of result.gap.missed ?? []) {
              const k = key(device, missed.channelId), previous = shown.get(k);
              const report = { through: result.nextCursor, count: missed.messageCount };
              if (previous) expect(report, "F: an unacknowledged wire report changed").toEqual({ through: previous.through, count: previous.count });
              else {
                expect(missed.messageCount, "F: first report must include the pending losses").toBe(losses.get(k) ?? 0);
                shown.set(k, { ...report, sequences: [...(lossDetails.get(k) ?? [])] });
              }
            }
            return result;
          };
          const ack = async (device: Row, through: number) => {
            const before = snapshot(oracle);
            settleLosses(before);
            const cleared = [...shown].filter(([k, report]) => k.startsWith(`${device.device_id}/${device.device_generation}/`) && report.through<=through);
            const required = before.event_recipients!.filter(row => row.device_id === device.device_id && row.responsibility === "media_required" && Number(row.event_sequence)<=through && row.acknowledged === 0);
            await instance.acknowledge({ ...admission(device), throughCursor: through,
              ...(required.length ? { mediaDispositions: required.map(row => ({
                eventId: String(before.app_events!.find(event => event.sequence === row.event_sequence)!.event_id),
                mediaId: String(row.media_id), disposition: "saved" as const, size: mediaBody.length, sha256: mediaSha,
              })) } : {}) });
            // ACK may name a gap report or a real page read before eviction.
            // Only losses actually shown by one of those receipts can clear.
            for (const [k, report] of cleared) {
              for (const sequence of report.sequences) lossDetails.get(k)?.delete(sequence);
              shown.delete(k);
            }
            const seen = received.get(`${device.device_id}/${device.device_generation}`);
            for (const [k, report] of shown) if (k.startsWith(`${device.device_id}/${device.device_generation}/`)) {
              const acknowledged = report.sequences.filter(sequence=>sequence<=through && seen?.has(sequence));
              report.count -= acknowledged.length;
              report.sequences = report.sequences.filter(sequence=>!acknowledged.includes(sequence));
              if (report.count===0) shown.delete(k);
            }
            for (const [k,details] of lossDetails) if (k.startsWith(`${device.device_id}/${device.device_generation}/`)) {
              for (const sequence of details) if (sequence<=through && seen?.has(sequence)) details.delete(sequence);
              losses.set(k,details.size);
            }
          };
          try {
            // These are reachable incident states, built with real writes and
            // one device's ACK. Every seed then perturbs them independently.
            if (mode !== "prompt") {
              for (const channel of channels.slice(0,mode === "global" ? 3 : 1)) for (let i=0;i<8;i++) {
                expect(await hermes(channel)).toMatchObject({ success: true });
              }
              const device = snapshot(oracle).devices![0]!;
              await ack(device, Number(sql.exec("SELECT MAX(sequence) AS n FROM app_events").one().n));
            } else {
              expect(await hermes(channels[0]!, true)).toMatchObject({ success: true });
              sql.exec(`WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<18)
                INSERT INTO outbound_requests(request_id,channel_id,fingerprint_hash,result_json,expires_at,fingerprint_key_version)
                SELECT 'prompt-copy-'||x,channel_id,fingerprint_hash,result_json,expires_at,fingerprint_key_version FROM n,outbound_requests LIMIT 18`);
            }
            // Give each walk real media custody and an answered prompt, so
            // those checks cannot pass just because random choices missed them.
            const currentDevice = snapshot(oracle).devices![0]!;
            const mediaActionId = crypto.randomUUID(), clientMessageId = crypto.randomUUID();
            const uploaded = await instance.uploadAppMedia({ ...admission(currentDevice), media: { mediaActionId, clientMessageId,
              channelId: channels[3]!, mediaKind: "document", mime: "text/plain", filename: "fuzz.txt", size: mediaBody.length, declaredSha256: mediaSha },
              body: new ReadableStream({ start(controller) { controller.enqueue(mediaBody); controller.close(); } }) });
            const mediaId = uploaded.status.mediaId!;
            const submitted = await instance.submitUserMedia({ ...admission(currentDevice), action: { type: "send_media", channelId: channels[3]!,
              clientMessageId, mediaActionId, mediaId, mediaKind: "document", caption: "media" } });
            await instance.webSocketMessage(server, JSON.stringify({ type: "inbound_ack", bufferId: submitted.bufferId }));
            await ack(currentDevice, submitted.sequence);
            const download = await instance.downloadStockMedia({ ...gateway.access, mediaId, rangeRequested: false });
            expect(download.status, "G: initial referenced media").toBe(200);
            expect(new TextDecoder().decode(await download.arrayBuffer())).toBe("seed media");
            expect(await hermes(channels[2]!, true)).toMatchObject({ success: true });
            const prompt = snapshot(oracle).app_prompts!.filter(row => row.channel_id === channels[2]).at(-1)!;
            const answer = await instance.submitPromptAnswer({ ...admission(currentDevice), type: "answer_prompt", channelId: channels[2]!,
              promptId: String(prompt.prompt_id), promptMessageId: String(prompt.prompt_message_id), optionId: "once", answerId: crypto.randomUUID() });
            await instance.webSocketMessage(server, JSON.stringify({ type: "inbound_ack", bufferId: answer.bufferId }));
            assertLedgerAndLinks(snapshot(oracle));
            settleLosses(snapshot(oracle));
            for (let step=0;step<steps;step++) {
              const before = snapshot(oracle), live = before.devices!.filter(device => device.revoked_at === null && Number(device.expires_at)>now);
              const device = live.length ? live[random(live.length)]! : undefined;
              const channel = channels[random(channels.length)]!;
              let operation = random(20);
              if (step === 0) operation = 0;
              if (step === 1) operation = 15;
              if (mode === "prompt" && step === 1) operation = 14;
              if (mode === "prompt" && step === 2) operation = 15;
              if (mode === "prompt" && step === 3) operation = 0;
              let target = step === 0 || mode === "prompt" && step === 3 ? channels[mode === "global" ? 3 : 0]! : channel;
              trace.push(`${step}: op=${operation} ch=${channels.indexOf(target)} dev=${device ? devices.indexOf(String(device.device_id)) : "none"} clock=${now}`);
              const previousLosses = new Map(losses);
              let rejected = false, historyWrite = false, rejectedCode = "";
              let attempted = before, capacityChannel: string | null = target, eventSlots = 1, channelReceiptSlots = 1, receiptSlots = 1;
              activeRetirements = []; requestedReceipts = requestedChannelReceipts = 1;
              admissionRows = undefined;
              const measured = await measureRows(sql, async () => {
                try {
                  if (operation<5) {
                    historyWrite = true;
                    const result = await hermes(target);
                    rejected = result?.success !== true;
                  } else if (operation === 5) {
                    historyWrite = true;
                    await instance.submitUserMessage({ ...gateway.access, channelId: target, clientMessageId: `shared-user-${random(8)}`, text: "queued" });
                  } else if (operation === 6) {
                    const queue = before.inbound_queue![random(Math.max(1,before.inbound_queue!.length))];
                    if (queue) await instance.webSocketMessage(server, JSON.stringify({ type: "inbound_ack", bufferId: queue.buffer_id }));
                  } else if (operation === 7 || operation === 18) {
                    if (device) {
                      if (operation === 7 || !gapAcks.has(String(device.device_id))) await page(device);
                      else await ack(device, gapAcks.get(String(device.device_id))!);
                    }
                  } else if (operation === 8) {
                    if (device) sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?", now+DEVICE_RETENTION_MS-INACTIVE_DEVICE_MS-1, device.device_id!);
                  } else if (operation === 9) {
                    const deviceId = devices[random(2)]!;
                    const current = before.devices!.find(row => row.device_id === deviceId && row.revoked_at === null && Number(row.expires_at)>now);
                    if (current) await page(current);
                    else {
                      const registered = await instance.registerDevice({ ...gateway.access, deviceId });
                      forget(deviceId); gapAcks.delete(deviceId);
                      await instance.putCapabilityProfile({ ...gateway.access, ...registered, expectedRevision: 0, capabilities: [...capabilities] });
                    }
                  } else if (operation === 10 || operation === 11) {
                    const deviceId = devices[random(2)]!;
                    if (operation === 10) { await instance.deleteDevice({ ...gateway.access, deviceId }); forget(deviceId); }
                    else sql.exec("UPDATE devices SET expires_at=? WHERE device_id=?", now-1, deviceId);
                    const registered = await instance.registerDevice({ ...gateway.access, deviceId });
                    forget(deviceId); gapAcks.delete(deviceId);
                    await instance.putCapabilityProfile({ ...gateway.access, ...registered, expectedRevision: 0, capabilities: [...capabilities] });
                  } else if (operation === 12) {
                    channelReceiptSlots = receiptSlots = 2;
                    historyWrite = true;
                    const result = await hermes(target, true); rejected = result?.success !== true;
                  } else if (operation === 13) {
                    const prompt = before.app_prompts!.find(row => row.state === "open" && row.owner_evidence === "matching" && Number(row.snapshot_expires_at)>now);
                    if (device && prompt) {
                      target = capacityChannel = String(prompt.channel_id);
                      historyWrite = true;
                      await instance.submitPromptAnswer({ ...admission(device), type: "answer_prompt", channelId: String(prompt.channel_id),
                        promptId: String(prompt.prompt_id), promptMessageId: String(prompt.prompt_message_id), optionId: "once", answerId: crypto.randomUUID() });
                    }
                  } else if (operation === 14) now += 61000+random(1000);
                  else if (operation === 15 || operation === 19) await alarm();
                  else if (operation === 16 && device && before.media_actions!.length<3) {
                    historyWrite = true;
                    const body = new TextEncoder().encode("seed media"), mediaActionId = crypto.randomUUID(), clientMessageId = crypto.randomUUID();
                    const sha256 = [...new Uint8Array(await crypto.subtle.digest("SHA-256", body))].map(x => x.toString(16).padStart(2,"0")).join("");
                    eventSlots = 0; capacityChannel = null;
                    const uploaded = await instance.uploadAppMedia({ ...admission(device), media: { mediaActionId, clientMessageId, channelId: target,
                      mediaKind: "document", mime: "text/plain", filename: "fuzz.txt", size: body.length, declaredSha256: sha256 },
                      body: new ReadableStream({ start(controller) { controller.enqueue(body); controller.close(); } }) });
                    attempted = snapshot(oracle); capacityChannel = target; eventSlots = 1; channelReceiptSlots = requestedChannelReceipts = 2;
                    await instance.submitUserMedia({ ...admission(device), action: { type: "send_media", channelId: target, clientMessageId, mediaActionId,
                      mediaId: uploaded.status.mediaId!, mediaKind: "document", caption: "media" } });
                  } else if (operation === 17) {
                    for (const link of before.media_links!.filter(row => (row.link_kind === "stock_safety" || row.link_kind === "inbound_queue") && Number(row.expires_at)>now)) {
                      const download = await instance.downloadStockMedia({ ...gateway.access, mediaId: String(link.media_id), rangeRequested: false });
                      expect(download.status, "G: referenced media became unavailable").toBe(200);
                      expect(new TextDecoder().decode(await download.arrayBuffer())).toBe("seed media");
                    }
                  }
                } catch (error) {
                  if (!(error instanceof Error)) throw error;
                  rejectedCode = error.message;
                  if (/(?:retained|retention|outbound_capacity|inbound_queue|active_dispatch).*quota|outbound_capacity_refused/.test(error.message)) rejected = true;
                  else if (!/^(?:prompt_unavailable|prompt_already_answered|invalid_ack_cursor|media_disposition_required|retained_content_unavailable)/.test(error.message)) throw error;
                }
              }, state.storage.kv);
              const after = snapshot(oracle);
              await assertCleanupAlarm(instance,state);
              if (operation===15 || operation===19) assertLiveWorkSurvives(before, after, now);
              settleLosses(after);
              assertLedgerAndLinks(after);
              // Check custody after every mutation, including revoke, expiry
              // and cleanup. Oracle reads stay outside the request's budget.
              const referenced = new Set(after.media_links!.filter(link =>
                ["inbound_queue","stock_safety"].includes(String(link.link_kind)) && Number(link.expires_at)>now).map(link=>String(link.media_id)));
              for (const mediaId of referenced) {
                const downloadReads = await measureRows(sql,async () => {
                  const download = await instance.downloadStockMedia({ ...gateway.access,mediaId,rangeRequested:false });
                  expect(download.status,"G: referenced media became unavailable after a mutation").toBe(200);
                  expect(new TextDecoder().decode(await download.arrayBuffer())).toBe("seed media");
                },state.storage.kv);
                expect(downloadReads.rows+downloadReads.kvReads,"D: media download reads").toBeLessThanOrEqual(3000);
              }
              const count = measured.rows+measured.kvReads;
              if (operation === 15 || operation === 19) { maxAlarm = Math.max(maxAlarm,count); expect(count,"D: alarm reads").toBeLessThanOrEqual(25000); }
              else if (historyWrite) {
                if (operation<6) maxWrite = Math.max(maxWrite,count); else maxComplex = Math.max(maxComplex,count);
                expect(count,"D: request reads").toBeLessThanOrEqual(operation<6 ? 3000 : 25000);
              }
              else { maxFirst = Math.max(maxFirst,count); expect(count,"D: non-write reads").toBeLessThanOrEqual(25000); }
              if (historyWrite && rejected) {
                // Include the attempted row(s). A full protected cap cannot
                // admit one more row; a history-only cap must admit it.
                const admission = admissionRows ?? attempted;
                const protectedCount = (scope: string | null) => admission.app_events!.filter(event => (scope === null || event.channel_id === scope) && protectedEvent(admission,event,now)).length;
                const blocked = capacityChannel !== null && (protectedCount(capacityChannel)+eventSlots>fuzzLimits.channelEvents ||
                  protectedReceipts(admission,capacityChannel,now)+channelReceiptSlots>fuzzLimits.channelReceipts) ||
                  protectedCount(null)+eventSlots>fuzzLimits.events || protectedReceipts(admission,null,now)+receiptSlots>fuzzLimits.receipts;
                if (!blocked) trace.push(JSON.stringify({ result: lastResult, rejectedCode, target: channels.indexOf(target), protectedEvents: [protectedCount(target), protectedCount(null)],
                  receipts: [protectedReceipts(admission,target,now),protectedReceipts(admission,null,now)], usage: admission.retained_usage!.map(row => ({channel: channels.indexOf(String(row.channel_id)), events:row.events, receipts:row.receipts})),
                  events: admission.app_events!.map(row => ({ seq:row.sequence,ch:channels.indexOf(String(row.channel_id)),snap:row.snapshot_count,ref:admission.active_event_refs!.some(ref=>ref.sequence===row.sequence),protected:protectedEvent(admission,row,now),active:owed(admission,row,now,true).length })) }));
                expect(blocked, "A: history alone rejected a write").toBe(true);
              }
              for (const event of before.app_events!) if (event.snapshot_count === 0 && Number(event.expires_at)>now && before.active_event_refs!.some(ref => ref.sequence === event.sequence)) {
                expect(after.app_events!.some(row => row.sequence === event.sequence), "A: deleted live dispatch without a recipient snapshot").toBe(true);
              }
              for (const retired of activeRetirements) if (!after.app_events!.some(event=>event.event_id===retired.id)) {
                expect(retired.violation, "B: background drain cannot retire active debt").toBe(false);
                expect(Math.max(0,...after.app_events!.map(row=>Number(row.sequence))), "B: active debt was retired without admitting a write").toBeGreaterThan(retired.before);
              }
              for (const deviceRow of after.devices!) for (const ch of channels) {
                const durable = after.history_gap_counts!.find(row => row.device_id === deviceRow.device_id && row.device_generation === deviceRow.device_generation && row.channel_id === ch);
                if (Number(durable?.message_count ?? 0) !== (losses.get(key(deviceRow,ch)) ?? 0)) trace.push(JSON.stringify({ durable, details:[...(lossDetails.get(key(deviceRow,ch)) ?? [])],shown:[...shown],received:[...received].map(([k,v])=>[k,[...v]]),acks:[...gapAcks] }));
                expect(Number(durable?.message_count ?? 0), "F: reported plus pending loss count").toBe(losses.get(key(deviceRow,ch)) ?? 0);
                if (durable) expect(Number(durable.reported_count), "F: reported exceeds pending total").toBeLessThanOrEqual(Number(durable.message_count));
              }
              if (step===1) {
                // Hold input still while active-device debt remains above the
                // low-water mark. Random walks alone rarely produce 12 quiet
                // alarms in a row, which let the old one-second spin escape.
                let quiet=0;
                const relevant=(rows:ReturnType<typeof snapshot>)=>JSON.stringify(
                  ["devices","app_prompts","app_prompt_answers","inbound_queue","media_links","app_events"].map(table=>
                    rows[table]!.map(row=>[row.device_id,row.device_generation,row.revoked_at,row.last_ack_cursor,
                      row.expires_at,row.state,row.key_version,row.buffer_id,row.sequence,row.event_id,row.prompt_id,
                      row.link_id,row.snapshot_expires_at])));
                for (let burst=0;burst<12;burst++) {
                  const beforeAlarm=snapshot(oracle);
                  const turn=await measureRows(sql,()=>alarm(),state.storage.kv);
                  const afterAlarm=snapshot(oracle);
                  await assertCleanupAlarm(instance,state);
                  settleLosses(afterAlarm);
                  assertLedgerAndLinks(afterAlarm);
                  assertLiveWorkSurvives(beforeAlarm,afterAlarm,now);
                  maxAlarm=Math.max(maxAlarm,turn.rows+turn.kvReads);
                  expect(turn.rows+turn.kvReads,"D: quiet alarm reads").toBeLessThanOrEqual(25000);
                  const progressed=Number(afterAlarm.retained_totals![0]!.bytes)<Number(beforeAlarm.retained_totals![0]!.bytes);
                  const changed=relevant(beforeAlarm)!==relevant(afterAlarm);
                  const shortWake=new RetentionPressure(state.storage.kv).channels().some(row=>row.due<=now+1000);
                  quiet=!progressed && !changed && shortWake ? quiet+1 : 0;
                  expect(quiet,"H: quiet alarm burst rearmed more than 8 times without progress or a state change").toBeLessThanOrEqual(8);
                  for (const retired of activeRetirements) if (!afterAlarm.app_events!.some(event=>event.event_id===retired.id)) {
                    expect(retired.violation,"B: quiet background drain retired active debt").toBe(false);
                    expect(Math.max(0,...afterAlarm.app_events!.map(row=>Number(row.sequence))),"B: active debt was retired without admission").toBeGreaterThan(retired.before);
                  }
                  actions++;
                }
              }
              actions++;
              // Keep the previous loss totals in the trace for replaying an ACK race.
              if ([...losses].some(([k,v]) => v !== previousLosses.get(k))) trace.push(`losses=${JSON.stringify([...losses])}`);
            }
            // E: release device protection, then give every pressure scan enough
            // turns to finish a whole small-cap cycle. Protected media may stay.
            for (const deviceId of devices) { await instance.deleteDevice({ ...gateway.access, deviceId }); forget(deviceId); }
            now += 3601000;
            for (const channel of [...channels,""]) new RetentionPressure(state.storage.kv).start(channel, now);
            let emptyAlarmChain = 0;
            for (let i=0;i<30;i++) {
              const beforeAlarm = snapshot(oracle);
              const measured = await measureRows(sql, () => alarm(), state.storage.kv);
              maxAlarm = Math.max(maxAlarm,measured.rows+measured.kvReads);
              expect(measured.rows+measured.kvReads,"D: progress alarm reads").toBeLessThanOrEqual(25000);
              const afterAlarm = snapshot(oracle);
              await assertCleanupAlarm(instance,state);
              assertLedgerAndLinks(afterAlarm);
              assertLiveWorkSurvives(beforeAlarm, afterAlarm, now);
              const progressed = afterAlarm.app_events!.length<beforeAlarm.app_events!.length || Number(afterAlarm.retained_totals![0]!.bytes)<Number(beforeAlarm.retained_totals![0]!.bytes);
              const shortWake = new RetentionPressure(state.storage.kv).channels().some(row=>row.due<=now+1000);
              emptyAlarmChain = !progressed && shortWake ? emptyAlarmChain+1 : 0;
              expect(emptyAlarmChain,"H: no alarm chain re-arms more than 8 times without progress or a state change").toBeLessThanOrEqual(8);
            }
            const final = snapshot(oracle);
            expect(Number(final.retained_totals![0]!.events),"E: global event drain stuck").toBeLessThanOrEqual(Math.max(
              Math.floor(fuzzLimits.events*.85),final.app_events!.filter(event=>protectedEvent(final,event,now)).length));
            expect(Number(final.retained_totals![0]!.receipts),"E: global receipt drain stuck").toBeLessThanOrEqual(Math.max(
              Math.floor(fuzzLimits.receipts*.85),protectedReceipts(final,null,now)));
            for (const usage of final.retained_usage!.filter(row => channels.includes(String(row.channel_id)))) {
              const protectedRows = final.app_events!.filter(event => event.channel_id === usage.channel_id && protectedEvent(final,event,now)).length;
              expect(Number(usage.events),"E: event drain stuck").toBeLessThanOrEqual(Math.max(Math.floor(fuzzLimits.channelEvents*.85),protectedRows));
              expect(Number(usage.receipts),"E: receipt drain stuck").toBeLessThanOrEqual(Math.max(Math.floor(fuzzLimits.channelReceipts*.85),protectedReceipts(final,String(usage.channel_id),now)));
            }
          } catch (error) {
            console.error(`RETENTION_FUZZ_FAILURE base=${baseSeed} seed=${seed} mode=${mode}\n${trace.join("\n")}`);
            throw error;
          } finally {
            server.send = send; Reflect.set(instance,"removeRetainedEvent",remove); Reflect.set(instance,"cleanup",createCleanup); Reflect.set(instance,"handleHermesFrame",handleFrame);
            for (const [index, method] of capacityChecks.entries()) Reflect.set(instance, method, originalCapacityChecks[index]);
          }
        });
      } finally { socket.close(); }
    });
    completed++;
    if (completed%10===0) (Reflect.get(globalThis,"__console") as Console ?? console).warn(`RETENTION_FUZZ_PROGRESS base=${baseSeed} mode=${mode} seeds=${completed} lastSeed=${seed}`);
    } finally { uuids.mockRestore(); clock.mockRestore(); }
  }
  console.warn(`RETENTION_QUERY_PLANS_OK statements=${capturedRetentionQueries.size}`);
  (Reflect.get(globalThis,"__console") as Console ?? console).warn(`RETENTION_FUZZ_OK base=${baseSeed} mode=${mode} seeds=${completed} steps=${actions} elapsedMs=${Math.round(performance.now()-started)} maxOrdinary=${maxWrite} maxComplex=${maxComplex} maxAlarm=${maxAlarm} maxOther=${maxFirst}`);
}, Math.max(120000, timeBudget+120000));

if(includeByteWalk && (part === "all" || part === "bytes")) it.each(baseSeeds)("retention byte pressure base=%i preserves live queued text, prompts and answers", async base => {
  const { bytePressureWalk } = await import("./retention-byte-invariant-fixture");
  await bytePressureWalk(base);
},120000);

if(includeByteWalk) afterAll(()=>(Reflect.get(globalThis,"__console") as Console ?? console).warn("RETENTION_QUERY_REGISTRY "+JSON.stringify([...capturedRetentionQueries].map(([statement,plan])=>({statement,plan})))));

}
