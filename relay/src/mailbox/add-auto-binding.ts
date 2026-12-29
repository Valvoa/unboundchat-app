// SPDX-License-Identifier: MIT
import type { AddCodePrincipal } from "./add-code";
import { AUTO_GROUP, authorizationCount, bootstrapCount, readJobs } from "./add-auto-capacity";
import { requireCurrentAddress } from "./add-code-address";
import { chargeAddCodeQuota, requireAddCodeQuota, type AddCodeQuotaScope, type AddressIds, type AddressQuota } from "./add-code-quota";
import { contextShape, groupRoute, mode, P, planShape, same, type AutoContext, type AutoPlan, type GroupRoute } from "./add-auto-wire";
import { PairingMailbox, checkPairEnvelope } from "./pairing";
import type { MailboxStorage } from "./storage";
import { C, canonical, digest, exact, hexField, MailboxError, requireThat, uint, unhex, utf8, verify, type Device, type Envelope, type SignedList } from "./wire";

export interface BindingGroup { route: GroupRoute; hash: string; connector: Device; phase: "reserved" | "registered"; context?: AutoContext; contextIntent?: AutoContext; plan?: AutoPlan; closed?: boolean; completed?: boolean; terminalEmpty?: boolean; generation?: number; contextGeneration?: number; transcriptGeneration?: number; planGeneration?: number; proposalGenerations?: (number | null)[] }
export interface EvidenceBody { extension: string; revision: number; confirmation: string; capability: string; group_id: string; binding: string; pair_id: string | null; transcript_hash: string | null; device_id: string; request_id: string; recipient: "reserved" | "predecessor" | "proposal"; plan_id: string | null; plan_start_hash: string | null; predecessor_epoch: number; predecessor_hash: string }
export interface EvidenceRequest { body: EvidenceBody; signature: string }
export interface AutoReadJob { group: string; endpoint: string; admission: "historical" | "member"; channel: "status" | "survivor_evidence"; request: EvidenceRequest; expires: number; head?: string; currentKey?: string; retired?: boolean; response?: unknown }
const JOB = "adc7-bind:job:", QUOTA = "adc-read:quota:";
type Remote = (frame: unknown) => Promise<unknown>;

/** Only fixed enum fields cross this diagnostic boundary. Exception messages,
 * public snapshot IDs and even hashes are deliberately excluded. */
export async function autoObserved<T>(operation: "publish" | "ticket" | "read" | "notice" | "cleanup" | "cancel" | "negotiate" | "chain" | "plan", now: () => number, work: () => T | Promise<T>): Promise<T> {
  const start = now(), ordinal = Math.floor(performance.now() * 1000);
  console.log(JSON.stringify({ code: `add_auto.${operation}.started`, ordinal, side: "relay", mode: "bearer_v1" }));
  try {
    const result = await work(); console.log(JSON.stringify({ code: `add_auto.${operation}.ok`, ordinal, side: "relay", mode: "bearer_v1", duration: Math.max(0, now() - start) })); return result;
  } catch (error) {
    console.log(JSON.stringify({ code: `add_auto.${operation}.${error instanceof MailboxError && error.status < 500 ? "blocked" : "failed"}`, ordinal, side: "relay", mode: "bearer_v1", duration: Math.max(0, now() - start), errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: error instanceof MailboxError ? error.code : "temporarily_unavailable" })); throw error;
  }
}
export class AddAutoBinding {
  constructor(readonly store: MailboxStorage, readonly now = Date.now) {}
  available(): void { requireThat(!this.store.get("deleted"), "unavailable", 404); const last = this.store.get<number>("adc7-bind:clock"); requireThat(last === undefined || this.now() >= last, "unavailable", 404); }
  group(id: unknown): BindingGroup { hexField(id, 16); this.available(); const g = this.store.get<BindingGroup>(AUTO_GROUP + id); requireThat(g, "unavailable", 404); return g; }
  private save(g: BindingGroup): void { this.available(); this.store.put("adc7-bind:clock", this.now()); this.store.put(AUTO_GROUP + g.route.group_id, g); }
  private live(g: BindingGroup): void { requireThat(this.now() < g.route.expires && !g.closed, "pair_expired"); }
  charge(key: string | AddressQuota, limits: [number, number][], scope: AddCodeQuotaScope, observation = false): void { if (typeof key !== "string") requireCurrentAddress(key.ip); chargeAddCodeQuota(this.store, this.now(), typeof key === "string" ? QUOTA + key : key, QUOTA, limits, scope, observation, 2048); }
  work(p: AddCodePrincipal, observation = false): void {
    requireCurrentAddress(p.ip);
    this.charge("member-binding", [[120, 60000], [600, 600000]], "member_binding", observation);
    this.charge({ kind: "member-ip", ip: p.ip }, [[240, 60000], [1200, 600000]], "member_ip", observation);
  }
  async register(value: unknown, p: AddCodePrincipal, list: SignedList, head: string, remote: Remote, recheck: () => void, recovery = false): Promise<unknown> {
    return autoObserved("publish", this.now, async () => {
      this.available(); requireThat(p.connector, "forbidden", 403);
      const origin = (value as GroupRoute)?.r7?.header?.origin; groupRoute(value, origin);
      const r = value; same(r.binding, p.binding); const hash = await digest(C(r)); recheck(); this.available();
      let g = this.store.get<BindingGroup>(AUTO_GROUP + r.group_id);
      if (g) same(g.hash, hash);
      if (recovery) { requireThat(g?.phase === "registered", "not_found", 404); return { type: "add_auto_group_registered", group_id: r.group_id, route_hash: hash }; }
      if (!g) {
        requireThat(r.issued <= this.now() + 60000 && this.now() < r.expires, "pair_expired");
        same([r.predecessor_epoch, r.predecessor_hash, r.survivors], [list.body.epoch, head, list.body.devices]);
        requireThat(!r.survivors.some(d => d.id === list.body.connector.id), "forbidden", 403);
        this.store.transaction(() => {
          recheck();
          requireAddCodeQuota(authorizationCount(this.store) < 4096, "plan_capacity");
          requireAddCodeQuota(bootstrapCount(this.store, this.now()) < 64, "status_capacity");
          requireAddCodeQuota(this.store.scan<{ expires: number }>("pair:", 9).filter(row => row.value.expires > this.now()).length + 2 <= 8, "route_capacity");
          const pair = new PairingMailbox(this.store, this.now);
          pair.reserve(r.r6.pair_id, r.group_id, r.binding, list.body.connector, r.requester, r.expires); pair.reserve(r.r7.pair_id, r.group_id, r.binding, list.body.connector, r.requester, r.expires);
          g = { route: r, hash, connector: list.body.connector, phase: "reserved", ...(p.auto ? { generation: p.auto.generation } : {}) }; this.save(g);
          for (const slot of [r.r6, r.r7]) { this.store.put(`adc7-bind:pair:${slot.pair_id}`, r.group_id); this.store.put(`adc7-bind:ticket:${slot.ticket_id}`, r.group_id); }
        });
      }
      const response = await remote({ type: "add_auto_group_register", route: r });
      recheck(); this.available();
      same(response, { type: "add_auto_group_registered", group_id: r.group_id, route_hash: hash });
      g = this.group(r.group_id); g.phase = "registered"; this.save(g); return response;
    });
  }
  async context(value: unknown, list: SignedList, recheck: () => void, remote: Remote, recovery = false): Promise<unknown> {
    return autoObserved("publish", this.now, async () => {
      recheck(); contextShape(value); const c = value, g = this.group(c.group_id);
      requireThat(!g.terminalEmpty, "idempotency_conflict", 409); same(c.binding, g.route.binding); same(c.pair_id, (c.selected_revision === 6 ? g.route.r6 : g.route.r7).pair_id);
      requireThat(c.joiner.id !== g.connector.id && !g.route.survivors.some(d => d.id === c.joiner.id), "pair_used", 409);
      if (g.context) {
        same({ ...g.context, transcript_hash: null }, { ...c, transcript_hash: null }); requireThat(g.context.transcript_hash === null || g.context.transcript_hash === c.transcript_hash, "idempotency_conflict", 409);
      }
      this.store.transaction(() => {
        recheck(); const current = this.group(c.group_id); requireThat(!current.terminalEmpty, "idempotency_conflict",409);
        if (current.contextIntent) same(current.contextIntent, c);
        current.contextIntent = c; this.save(current);
      });
      // Origin verifies the immutable admitted fingerprint before a binding
      // snapshot may authorize reads or a Pair endpoint. Lost ACKs replay the
      // same origin snapshot; a newer control generation cannot finish it.
      const response = await remote({ type: "add_auto_origin_context", context: c }); recheck(); this.available();
      const expected = { type: "add_auto_context_registered", group_id: c.group_id, context_hash: await digest(C(c)) }; same(response, expected); recheck();
      this.store.transaction(() => {
        recheck(); const current = this.group(c.group_id); requireThat(!current.terminalEmpty, "idempotency_conflict",409);
        if (current.context) {
          same({ ...current.context, transcript_hash: null }, { ...c, transcript_hash: null });
          requireThat(current.context.transcript_hash === null || current.context.transcript_hash === c.transcript_hash, "idempotency_conflict", 409);
        }
        const generation = this.store.get<{ generation: number }>("adc7-bind:control")?.generation;
        if (!current.context && generation !== undefined) current.contextGeneration = generation;
        if (c.transcript_hash !== null && current.context?.transcript_hash !== c.transcript_hash && generation !== undefined) current.transcriptGeneration = generation;
        current.context = c; delete current.contextIntent; this.save(current);
        if (!recovery && this.now() < current.route.expires && !current.closed) {
          const pairs = new PairingMailbox(this.store, this.now); pairs.select(c.pair_id, c.joiner.id, c.joiner); pairs.fence(c.selected_revision === 6 ? current.route.r7.pair_id : current.route.r6.pair_id);
        }
      });
      return expected;
    });
  }
  terminalStatus(id: string, origin: string): void {
    const g = this.group(id); same(g.route.r7.header.origin, origin, 'unavailable');
    requireThat(this.now() < g.route.expires + 600000, 'unavailable',404);
    this.charge('verify-binding',[[120,60000],[600,600000]],'verification_binding');
    this.charge(`status-pair:${id}`,[[64,600000]],'status_pair');
  }
  async terminal(frame: Record<string, unknown>, remote: Remote, recheck: () => void): Promise<unknown> {
    const g = this.group(frame.group_id); same(g.hash, frame.route_hash);
    const response = await remote(frame); recheck();
    if (frame.type === 'add_auto_terminal_fence') {
      const ack = response as { type: string; group_id: string; route_hash: string; through: number };
      requireThat(ack.type === 'add_auto_terminal_fenced' && ack.group_id === g.route.group_id && ack.route_hash === g.hash, 'idempotency_conflict',409);
      if (ack.through === 0) this.store.transaction(() => {
        recheck(); const current = this.group(frame.group_id); requireThat(!current.context && !current.contextIntent && !current.plan, 'idempotency_conflict',409);
        current.terminalEmpty = true; this.save(current);
        const pairs = new PairingMailbox(this.store,this.now); pairs.fence(current.route.r6.pair_id); pairs.fence(current.route.r7.pair_id);
      });
    } else requireThat(this.group(frame.group_id).terminalEmpty, 'idempotency_conflict',409);
    return response;
  }
  async plan(value: unknown, list: SignedList, head: string, recheck: () => void, recovery = false): Promise<unknown> {
    return autoObserved("plan", this.now, async () => {
      planShape(value); const p = value;
      const hash = await digest(C(p)); recheck(); this.available();
      // Re-read after crypto yields: proposal keys only move null to one key.
      const g = this.group(p.group_id), c = g.context;
      requireThat(c && c.selected_revision === 7 && c.transcript_hash !== null, "unavailable", 404);
      same([p.binding, p.pair_id, p.offer_hash, p.transcript_hash, p.predecessor_epoch, p.predecessor_hash, p.survivors.map(s => s.device)], [g.route.binding, c.pair_id, c.offer_hash, c.transcript_hash, g.route.predecessor_epoch, g.route.predecessor_hash, g.route.survivors]);
      if (g.plan) {
        const strip = (v: AutoPlan) => ({ ...v, survivors: v.survivors.map(s => ({ ...s, proposal_key: null })) }); same(strip(g.plan), strip(p));
        requireThat(g.plan.survivors.every((s, i) => s.proposal_key === null || s.proposal_key === p.survivors[i]!.proposal_key), "idempotency_conflict", 409);
      } else { requireThat(!recovery, "not_found", 404); this.live(g); same([p.predecessor_epoch, p.predecessor_hash], [list.body.epoch, head]); }
      this.store.transaction(() => {
        recheck(); const generation = this.store.get<{ generation: number }>("adc7-bind:control")?.generation;
        if (generation !== undefined) {
          g.planGeneration ??= generation;
          g.proposalGenerations = p.survivors.map((s, i) => s.proposal_key === null ? null : g.proposalGenerations?.[i] ?? generation);
        }
        g.plan = p; this.save(g);
      });
      return { type: "add_auto_plan_registered", group_id: p.group_id, plan_id: p.plan_id, route_hash: hash };
    });
  }
  async close(id: unknown, hash: unknown, completed: unknown, remote: Remote, recheck: () => void): Promise<unknown> {
    return autoObserved("cleanup", this.now, async () => {
      const g = this.group(id); same(g.hash, hash); requireThat(typeof completed === "boolean"); requireThat(!g.completed || completed, "idempotency_conflict", 409);
      // Mutation admission is fenced locally before yielding to the origin. A
      // failed ACK keeps capacity reserved and retries the same monotonic close.
      this.store.transaction(() => { g.closed = true; g.completed ||= completed; this.save(g); const pairs = new PairingMailbox(this.store, this.now); if (g.completed) { pairs.fence(g.route.r6.pair_id); pairs.fence(g.route.r7.pair_id); } else { pairs.fence(g.context?.selected_revision === 6 ? g.route.r7.pair_id : g.route.r6.pair_id); if (!g.context) pairs.fence(g.route.r7.pair_id); } });
      const response = await remote({ type: "add_auto_group_close", group_id: id, route_hash: hash, completed }); recheck(); this.available();
      same(response, { type: "add_auto_group_closed", group_id: id, route_hash: hash }); return response;
    });
  }
  evidenceShape(value: unknown): asserts value is EvidenceRequest {
    exact(value, ["body", "signature"]); hexField(value.signature, 64);
    exact(value.body, [...P, "binding", "pair_id", "transcript_hash", "device_id", "request_id", "recipient", "plan_id", "plan_start_hash", "predecessor_epoch", "predecessor_hash"]);
    const b = value.body; mode(b); hexField(b.device_id, 16); hexField(b.request_id, 16); uint(b.predecessor_epoch, 1); hexField(b.predecessor_hash, 32);
    for (const k of ["pair_id", "plan_id"] as const) if (b[k] !== null) hexField(b[k], 16);
    for (const k of ["transcript_hash", "plan_start_hash"] as const) if (b[k] !== null) hexField(b[k], 32);
    requireThat((b.plan_id === null) === (b.plan_start_hash === null)); requireThat(["reserved", "predecessor", "proposal"].includes(String(b.recipient)));
  }
  private select(req: EvidenceRequest, current?: Device): { key: string; device: Device; until: number } {
    const b = req.body, g = this.group(b.group_id), r = g.route, c = g.context, p = g.plan;
    const ok = (v: unknown) => requireThat(v, "unavailable", 404);
    ok(b.binding === r.binding && b.predecessor_epoch === r.predecessor_epoch && b.predecessor_hash === r.predecessor_hash);
    let device: Device | undefined, key: string | undefined, until = Number.MAX_SAFE_INTEGER;
    if (b.recipient === "reserved") {
      ok(c && c.selected_revision === 7 && b.device_id === c.joiner.id && b.pair_id === c.pair_id && (b.transcript_hash === null || b.transcript_hash === c.transcript_hash));
      ok(b.plan_id === null || p && b.plan_id === p.plan_id && b.plan_start_hash === p.plan_start_hash);
      if (!current) { until = r.expires + 600000; ok(this.now() < until); } device = c!.joiner; key = device.enc_key;
    } else if (b.plan_id === null) {
      ok(b.recipient === "predecessor" && b.device_id === r.requester.id && (b.pair_id === null || b.pair_id === c?.pair_id) && (b.transcript_hash === null || b.transcript_hash === c?.transcript_hash)); device = r.requester; key = device.enc_key;
    } else {
      ok(c?.selected_revision === 7 && p && b.plan_id === p.plan_id && b.plan_start_hash === p.plan_start_hash && b.pair_id === p.pair_id && b.transcript_hash === p.transcript_hash);
      const saved = p!.survivors.find(s => s.device.id === b.device_id); ok(saved && (b.recipient !== "proposal" || saved.proposal_key !== null)); device = saved!.device; key = b.recipient === "proposal" ? saved!.proposal_key! : device.enc_key;
    }
    if (current) { ok(current.id === b.device_id && current.sign_key === device.sign_key); key = current.enc_key; }
    return { key, device, until };
  }
  async request(value: unknown, binding: string, ip: AddressIds, current?: () => { device: Device; head: string }, admitted?: () => void): Promise<unknown> {
    return autoObserved("read", this.now, async () => {
      this.available(); this.charge("verify-binding", [[120, 60000], [600, 600000]], "verification_binding");
      exact(value, ["type", "request", "wait_ms"]); requireThat(value.type === (current ? "add_auto_member_fetch" : "add_auto_evidence_fetch")); uint(value.wait_ms); requireThat(value.wait_ms <= 25000); requireThat(C(value).length <= 2048, "limit_exceeded", 413);
      this.evidenceShape(value.request); const req = value.request, b = req.body; requireThat(b.binding === binding, "unavailable", 404);
      const selected = this.select(req, current?.().device);
      try {
        const prefix = utf8("UnboundChat/trusted_add_auto_v1/r7/evidence-request\0"), body = C(b), bytes = new Uint8Array(prefix.length + body.length); bytes.set(prefix); bytes.set(body, prefix.length);
        const key = await crypto.subtle.importKey("raw", unhex(selected.device.sign_key), "Ed25519", false, ["verify"]);
        requireThat(await crypto.subtle.verify("Ed25519", key, unhex(req.signature), bytes), "unavailable", 404);
      } catch (error) { throw new MailboxError("unavailable", 404); }
      this.available(); const member = current?.(); this.select(req, member?.device); this.store.put("adc7-bind:clock", this.now());
      const status = b.recipient === "reserved" || b.plan_id === null;
      if (status) this.charge(`status-pair:${b.group_id}`, [[64, 600000]], "status_pair");
      else { this.charge(`evidence-endpoint:${b.device_id}`, [[6, 60000]], "evidence_endpoint"); this.charge(`evidence-plan:${b.plan_id}`, [[64, 600000]], "evidence_plan"); }
      const admission = current ? "member" : "historical", key = JOB + b.request_id;
      const sibling = this.store.get<{ expires: number }>("adc-read:job:" + b.request_id); requireThat(!sibling || this.now() >= sibling.expires, "idempotency_conflict", 409);
      if (member) for (const row of this.store.scan<AutoReadJob>(JOB, 64)) if (row.value.admission === "member" && row.value.endpoint === b.device_id && (row.value.head !== member.head || row.value.currentKey !== member.device.enc_key)) this.store.put(row.key, { ...row.value, retired: true }, row.value.expires);
      const old = this.store.get<AutoReadJob>(key);
      if (old && this.now() < old.expires) {
        requireThat(!old.retired, "unavailable", 404);
        requireThat(old.admission === admission && old.endpoint === b.device_id, "idempotency_conflict", 409); same(old.request, req);
        requireThat(!member || old.head === member.head && old.currentKey === member.device.enc_key, "unavailable", 404);
        console.log(JSON.stringify({ code: "add_auto.read.progress", phase: old.response ? "cached_retrieval" : "pending_retrieval" }));
        return old.response ?? { type: "add_auto_read_pending", request_id: b.request_id };
      }
      const jobs = readJobs(this.store); requireThat(!jobs.some(j => j.value.endpoint === b.device_id && j.value.expires > this.now() && !j.value.response && !j.value.retired), "request_in_flight", 409); requireAddCodeQuota(jobs.length < 64, "read_queue", true);
      const job: AutoReadJob = { group: b.group_id, endpoint: b.device_id, admission, request: req, channel: status ? "status" : "survivor_evidence", expires: Math.min(this.now() + 60000, selected.until), ...(member ? { head: member.head, currentKey: member.device.enc_key } : {}) };
      this.store.put(key, job, job.expires);
      // Retrieval changes neither the durable job nor C's work. Only its first
      // admission needs a wake; initial subscription/reconnect still drain all
      // saved jobs when a best-effort wake was lost. Quotas above are unchanged.
      admitted?.();
      return { type: "add_auto_read_pending", request_id: b.request_id };
    });
  }
  poll(channel: unknown, limit: unknown): unknown {
    requireThat(channel === "status" || channel === "survivor_evidence"); uint(limit, 1); requireThat(limit <= 8);
    this.available();
    const key = `adc7-bind:read-cursor:${channel}`, after = this.store.get<string>(key) ?? "";
    const jobs = this.store.scan<AutoReadJob>(JOB, 64).filter(j => this.now() < j.value.expires && !j.value.response && !j.value.retired && j.value.channel === channel);
    // A pending first page must not starve later endpoints. The cursor grants
    // no read rights and changes neither admission nor the immutable job TTL.
    const page = [...jobs.filter(j => j.key > after), ...jobs.filter(j => j.key <= after)].slice(0, limit);
    if (page.length) this.store.put(key, page.at(-1)!.key);
    return { type: "add_auto_read_requests", channel, requests: page.map(({ value: j }) => ({ endpoint: j.endpoint, admission: j.admission, request: j.request })) };
  }
  result(frame: Record<string, unknown>, current: () => { list: SignedList; head: string }): unknown {
    exact(frame, ["type", "group_id", "request_id", "response"]); hexField(frame.group_id, 16); hexField(frame.request_id, 16); const j = this.store.get<AutoReadJob>(JOB + frame.request_id); requireThat(j && !j.retired && this.now() < j.expires && j.group === frame.group_id, "unavailable", 404);
    const member = current();
    if (j.admission === "member") { const device = member.list.body.devices.find(d => d.id === j.endpoint); requireThat(device && member.head === j.head && device.enc_key === j.currentKey, "unavailable", 404); this.select(j.request, device); } else this.select(j.request);
    exact(frame.response, ["type", "request_id", "enc", "ciphertext"]); const response = frame.response;
    requireThat(response.type === "add_auto_evidence_result" && response.request_id === frame.request_id); hexField(response.enc, 32);
    requireThat(typeof response.ciphertext === "string" && /^[0-9a-f]+$/.test(response.ciphertext)); const bucket = response.ciphertext.length / 2 - 16; requireThat(bucket >= 1024 && bucket <= 131072 && Number.isInteger(Math.log2(bucket))); requireThat(C(response).length <= 270000, "limit_exceeded", 413);
    if (j.response) same(j.response, response); else this.store.put(JOB + frame.request_id, { ...j, response }, j.expires);
    return { type: "add_auto_read_result_stored", group_id: frame.group_id, request_id: frame.request_id };
  }
  *notices(device: Device, after = "", pair?: string): Generator<{ key: string; frame: Record<string, unknown> }> {
    this.available();
    let cursor = "", remaining = 4096;
    while (remaining > 0) {
      const groups = this.store.scan<BindingGroup>(AUTO_GROUP, Math.min(8, remaining), cursor);
      if (!groups.length) return;
      for (const { value: g } of groups) {
        if (this.now() >= g.route.expires + 600000 || pair && ![g.route.r6.pair_id, g.route.r7.pair_id].includes(pair)) continue;
        const target = [g.route.requester, g.context?.joiner, ...g.route.survivors].find(d => d?.id === device.id);
        if (!target || target.sign_key !== device.sign_key) continue;
        for (const row of this.store.scan<{ envelope: Envelope }>(`adc7-bind:notice:${g.route.group_id}:`, 64, after)) {
          const recipient = row.value.envelope.header.recipients[0]!;
          if (recipient.id === device.id && recipient.key_id === device.key_id) yield { key: row.key, frame: row.value };
        }
      }
      remaining -= groups.length; cursor = groups.at(-1)!.key;
    }
  }
  async notice(frame: Record<string, unknown>, list: SignedList, recheck: () => void): Promise<unknown> {
    return autoObserved("notice", this.now, async () => {
      exact(frame, ["type", "group_id", "envelope"]); const g = this.group(frame.group_id); requireThat(this.now() < g.route.expires + 600000, "unavailable", 404);
      checkPairEnvelope(frame.envelope, g.route.binding, list.body.connector.id, C(frame).length); const e = frame.envelope, recipient = e.header.recipients[0]!;
      const target = [g.route.requester, g.context?.joiner, ...g.route.survivors].find(d => d?.id === recipient.id);
      const proposal = g.plan?.survivors.find(s => s.device.id === target?.id)?.proposal_key, member = list.body.devices.find(d => d.id === target?.id);
      requireThat(target && (target.key_id === recipient.key_id || proposal && member?.enc_key === proposal && member.key_id === recipient.key_id), "forbidden", 403);
      await verify(list.body.connector.sign_key, "envelope", { header: e.header, wraps: e.wraps, ciphertext: e.ciphertext }, e.signature); recheck(); this.available(); requireThat(this.now() < g.route.expires + 600000, "unavailable", 404);
      const key = `adc7-bind:notice:${g.route.group_id}:${e.header.id}`, old = this.store.get(key); if (old) same(old, frame); else {
        const rows = this.store.scan(`adc7-bind:notice:${g.route.group_id}:`, 65); requireAddCodeQuota(rows.length < 64 && rows.reduce((n, r) => n + C(r.value).length, 0) + C(frame).length <= 1048576, "notice_capacity"); this.charge("notice", [[120, 60000], [600, 600000]], "notice"); this.store.put(key, frame, g.route.expires + 600000);
      }
      return { type: "add_auto_notice_stored", group_id: g.route.group_id, id: e.header.id };
    });
  }
}
