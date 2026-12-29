// SPDX-License-Identifier: MIT
import type { AutoContext } from "./add-auto-wire";
import { AUTO_GROUP, authorizationCount, bootstrapCount, groupedPair, hasLegacyPlanPair, readJobs } from "./add-auto-capacity";
import { prepareDeviceAddress, requireCurrentAddress, type AddressBucket, type DeviceAddress, type DeviceAddressKeys } from "./add-code-address";
import { chargeAddCodeQuota, handOffAddressQuota, requireAddCodeQuota, type AddCodeQuotaScope, type AddressHandoff, type AddressIds, type AddressQuota } from "./add-code-quota";
import { checkPairEnvelope } from "./pairing";
import { verify } from "./wire";
import type { Session } from "./auth";
import type { MailboxStorage } from "./storage";
import { C, MailboxError, canonical, checkDevice, exact, gateway, hexField, randomHex, requireThat, uint, unhex, utf8, type Device, type SignedList } from "./wire";

const MINUTE = 60_000, GRACE = 10 * MINUTE;
const STATUS = "adc-read:status:", PLAN = "adc-read:plan:", JOB = "adc-read:job:", QUOTA = "adc-read:quota:";
const MAX_STATUS = 64, MAX_PLANS = 4096, MAX_JOBS = 64, MAX_QUOTAS = 2048;
const ADDRESS_BUCKETS: readonly AddressBucket[] = [[QUOTA, "member-ip", 10 * MINUTE], [QUOTA, "verify-ip", MINUTE]];
type Kind = "a_status" | "join_status" | "member_status" | "terminal";
interface StatusRoute {
  pair_id: string; offer_hash: string; issued: number; expires: number;
  requester: Device; joiner: Device; transcript_hash: string | null;
}
interface PlanRoute {
  plan_id: string; pair_id: string; offer_hash: string; plan_binding_hash: string;
  predecessor_epoch: number; predecessor_hash: string;
  survivors: { device: Device; proposal_key: string | null }[];
  status?: StatusRoute;
}
interface Job {
  kind: Kind; endpoint: string; request: unknown; request_id: string; expires: number; response?: unknown;
  queued_at?: number;
}
export const addCodeReadMember = (type: unknown): boolean => typeof type === "string" && ["add_code_status_register", "add_code_plan_register", "add_code_status_fetch", "add_code_read_poll", "add_code_read_result"].includes(type);

/** Binding-local queues contain public authorization snapshots and sealed replies.
 * The connector owns durable receipts and must repeat all protocol authorization.
 * Neither queued requests nor cached replies are membership or cleanup authority. */
export class AddCodeReadMailbox {
  constructor(readonly store: MailboxStorage, readonly now = Date.now) {}
  async observed<T>(operation: string, work: () => T | Promise<T>): Promise<T> {
    const started = this.now(), operationId = randomHex(16);
    console.log(JSON.stringify({ code: "add_code.read.started", operation, operationId }));
    try {
      const result = await work();
      console.log(JSON.stringify({ code: "add_code.read.ok", operation, operationId, elapsedMs: Math.max(0, this.now() - started) }));
      return result;
    } catch (error) {
      console.log(JSON.stringify({ code: "add_code.read.failed", operation, operationId, elapsedMs: Math.max(0, this.now() - started), errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: error instanceof MailboxError ? error.code : "temporarily_unavailable" }));
      throw error instanceof MailboxError ? error : new MailboxError("temporarily_unavailable", 503);
    }
  }
  private charge(key: string | AddressQuota, limits: [number, number][], reserve = false): void {
    const scopes: Record<string, AddCodeQuotaScope> = {
      "member-binding": "member_binding", "member-ip": "member_ip", "verify-ip": "verification_ip", "verify-binding": "verification_binding",
      "evidence-endpoint": "evidence_endpoint", "evidence-plan": "evidence_plan", "status-pair": "status_pair", notice: "notice",
    };
    const scope = scopes[typeof key === "string" ? key.split(":", 1)[0]! : key.kind]!;
    if (typeof key !== "string") requireCurrentAddress(key.ip);
    chargeAddCodeQuota(this.store, this.now(), typeof key === "string" ? QUOTA + key : key, QUOTA, limits, scope, reserve, MAX_QUOTAS);
  }
  /** Moves this member store's address history (also charged by
   * AddAutoBinding) from a retired identifier to the active one. */
  handOffAddress(retired: AddressHandoff): void {
    handOffAddressQuota(this.store, this.now(), ADDRESS_BUCKETS, retired);
  }
  /** Readies this member store before a keyed charge of `address`. */
  prepareAddress(keys: DeviceAddressKeys, address: DeviceAddress): Promise<void> {
    return prepareDeviceAddress(this.store, ADDRESS_BUCKETS, MAX_QUOTAS, keys, address, retired => this.handOffAddress(retired));
  }
  private available(): void { requireThat(!this.store.get("deleted"), "unavailable", 404); }
  private status(pair: unknown): StatusRoute {
    hexField(pair, 16);
    const r = this.store.get<StatusRoute>(STATUS + pair);
    requireThat(r && this.now() < r.expires + GRACE, "unavailable", 404); return r;
  }
  private jobs(): { key: string; value: Job }[] { return this.store.scan<Job>(JOB, MAX_JOBS); }
  private enqueue(kind: Kind, request: unknown, request_id: string, endpoint: string, until: number): unknown {
    const key = JOB + request_id, old = this.store.get<Job>(key);
    const sibling = this.store.get<{ expires: number }>(`adc7-bind:job:${request_id}`); requireThat(!sibling || this.now() >= sibling.expires, "idempotency_conflict", 409);
    if (old && old.expires > this.now()) {
      requireThat(old.kind === kind && old.endpoint === endpoint && canonical(old.request) === canonical(request), "idempotency_conflict", 409);
      return old.response ?? { type: "add_code_read_pending", request_id };
    }
    // One pending request per historical endpoint, across all plans. Cached
    // replies do not prevent a new query observing a later connector outcome.
    const jobs = readJobs(this.store).filter(row => row.value.expires > this.now());
    if (kind === "terminal" || groupedPair(this.store, (request as { pair_id?: string; request?: { body?: { pair_id?: string } } }).pair_id ?? (request as { request?: { body?: { pair_id?: string } } }).request?.body?.pair_id ?? "")) requireThat(!jobs.some(row => row.value.endpoint === endpoint && !row.value.response && !row.value.retired), "request_in_flight", 409);
    requireAddCodeQuota(readJobs(this.store).length < MAX_JOBS, "read_queue", kind !== "terminal");
    const expires = Math.min(this.now() + MINUTE, until);
    requireThat(expires > this.now(), "unavailable", 404);
    this.store.put(key, { kind, endpoint, request, request_id, expires, queued_at: this.now() } satisfies Job, expires);
    return { type: "add_code_read_pending", request_id };
  }
  /** Notices have their own bounded retry cache, independent of frozen Pair. */
  async notice(input: unknown, session: Session, list: SignedList, recheck: () => void): Promise<unknown> {
    return this.observed("notice", async () => {
      this.available(); recheck();
      requireThat(session.endpoint === list.body.connector.id, "forbidden", 403);
      exact(input, ["type", "pair_id", "envelope"]); hexField(input.pair_id, 16);
      requireThat(input.type === "add_code_notice");
      checkPairEnvelope(input.envelope, session.binding, session.endpoint, C(input).length);
      const e = input.envelope as import("./wire").Envelope;
      const bootstrap = this.store.get<StatusRoute>(STATUS + input.pair_id);
      const plan = this.store.scan<PlanRoute>(PLAN, MAX_PLANS).find(p => p.value.pair_id === input.pair_id)?.value;
      const pair = this.store.get<{ binding: string; admin: Device; expires: number }>(`pair:${input.pair_id}`);
      const status = bootstrap ?? plan?.status ?? (pair?.binding === session.binding ? { requester: pair.admin, joiner: null, expires: pair.expires } : undefined);
      requireThat(status && this.now() < status.expires + GRACE, "unavailable", 404);
      const target = [status.requester, status.joiner, ...(plan?.survivors.map(s => s.device) ?? [])].find(d => d?.id === e.header.recipients[0]!.id);
      // A terminal notice may target a survivor's accepted proposal encryption key.
      const proposal = plan?.survivors.find(s => s.device.id === target?.id)?.proposal_key;
      const current = list.body.devices.find(d => d.id === target?.id);
      requireThat(target && (target.key_id === e.header.recipients[0]!.key_id || proposal && current?.enc_key === proposal && current.key_id === e.header.recipients[0]!.key_id), "forbidden", 403);
      await verify(list.body.connector.sign_key, "envelope", { header: e.header, wraps: e.wraps, ciphertext: e.ciphertext }, e.signature);
      this.available(); recheck();
      requireThat(this.now() < status.expires + GRACE, "unavailable", 404);
      return this.store.transaction(() => {
        const group = groupedPair(this.store, input.pair_id as string), prefix = group ? `adc7-bind:notice:${group.group_id}:` : `adc-read:notice:${input.pair_id}:`;
        const key = prefix + e.header.id, old = this.store.get<unknown>(key);
        requireThat(!old || canonical(old) === canonical(input), "idempotency_conflict", 409);
        if (!old) {
          const rows = this.store.scan<unknown>(prefix, 65);
          requireAddCodeQuota(rows.length < 64 && rows.reduce((n, row) => n + C(row.value).length, 0) + C(input).length <= 1048576, "notice_capacity");
          this.charge("notice", [[120, MINUTE], [600, 10 * MINUTE]]);
          this.store.put(key, input, status.expires + GRACE);
        }
        return { type: "add_code_notice_stored", pair_id: input.pair_id, id: e.header.id };
      });
    });
  }
  /** Deliberately independent of current membership and App stream cursors. */
  async request(input: unknown, binding: string, ip: AddressIds): Promise<unknown> {
    return this.observed("request", async () => {
      this.available();
      this.charge({ kind: "verify-ip", ip }, [[30, MINUTE]]);
      this.charge("verify-binding", [[120, MINUTE], [600, 10 * MINUTE]]);
      exact(input, ["type", "request"]);
      const terminal = input.type === "add_terminal_fetch";
      requireThat(terminal || input.type === "add_code_join_status", "unknown_operation");
      requireThat(C(input).length <= (terminal ? 2048 : 1024), "limit_exceeded", 413);
      exact(input.request, ["body", "signature"]);
      const req = input.request; hexField(req.signature, 64);
      exact(req.body, terminal ? ["extension", "revision", "binding", "pair_id", "offer_hash", "plan_id", "plan_binding_hash", "predecessor_epoch", "predecessor_hash", "device_id", "request_id", "recipient"] : ["extension", "revision", "binding", "pair_id", "offer_hash", "transcript_hash", "device_id", "request_id"]);
      const b = req.body;
      requireThat(b.extension === "trusted_add_code_v1" && b.revision === 6, "unsupported_version");
      gateway(b.binding); hexField(b.pair_id, 16); hexField(b.offer_hash, 32); hexField(b.device_id, 16); hexField(b.request_id, 16);
      requireThat(b.binding === binding, "unavailable", 404);
      let key: string, until = Number.MAX_SAFE_INTEGER;
      if (terminal) {
        hexField(b.plan_id, 16); hexField(b.plan_binding_hash, 32); uint(b.predecessor_epoch, 1); hexField(b.predecessor_hash, 32);
        requireThat(b.recipient === "predecessor" || b.recipient === "proposal");
        const plan = this.store.get<PlanRoute>(PLAN + b.plan_id);
        requireThat(plan && ["pair_id", "offer_hash", "plan_binding_hash", "predecessor_epoch", "predecessor_hash"].every(field => Reflect.get(plan, field) === b[field]), "unavailable", 404);
        const survivor = plan.survivors.find(s => s.device.id === b.device_id);
        requireThat(survivor && (b.recipient === "predecessor" || survivor.proposal_key !== null), "unavailable", 404);
        key = survivor.device.sign_key;
      } else {
        if (b.transcript_hash !== null) hexField(b.transcript_hash, 32);
        const r = this.status(b.pair_id);
        requireThat(r.offer_hash === b.offer_hash && r.joiner.id === b.device_id && (b.transcript_hash === null || b.transcript_hash === r.transcript_hash), "unavailable", 404);
        key = r.joiner.sign_key; until = r.expires + GRACE;
      }
      // r6 domain separation is distinct from frozen e2e_v1 transport auth.
      try {
        const prefix = utf8(`UnboundChat/trusted_add_code_v1/r6/${terminal ? "survivor-evidence-request" : "join-status"}\0`), body = C(b);
        const bytes = new Uint8Array(prefix.length + body.length); bytes.set(prefix); bytes.set(body, prefix.length);
        const publicKey = await crypto.subtle.importKey("raw", unhex(key), "Ed25519", false, ["verify"]);
        requireThat(await crypto.subtle.verify("Ed25519", publicKey, unhex(req.signature), bytes), "unavailable", 404);
      } catch (error) { throw new MailboxError("unavailable", 404); }
      // Crypto yields: fence deletion/expiry again before synchronous admission.
      // Charge authenticated budgets outside the enqueue transaction so refused
      // retries still count; invalid proofs consume only verification budgets.
      this.available();
      if (terminal) {
        this.charge(`evidence-endpoint:${b.device_id}`, [[6, MINUTE]]);
        this.charge(`evidence-plan:${b.plan_id}`, [[64, 10 * MINUTE]]);
      } else {
        this.status(b.pair_id);
        this.charge(`status-pair:${groupedPair(this.store, b.pair_id as string)?.group_id ?? b.pair_id}`, [[64, 10 * MINUTE]]);
      }
      return this.store.transaction(() => this.enqueue(terminal ? "terminal" : "join_status", input, b.request_id as string, b.device_id as string, until));
    });
  }
  async member(input: unknown, session: Session, list: SignedList, recheck: () => void, ip: AddressIds, reservePolling = false, groupId?: string, recovery = false, excludeGrouped = false, workCharged = false): Promise<unknown> {
    return this.observed("member", () => {
      this.available(); recheck();
      // Shipped connectors poll once per second. Their original allowance
      // must survive rolling relay deployment before push negotiation exists.
      const observation = reservePolling && (input as { type?: unknown })?.type === "add_code_read_poll" || (input as { type?: unknown })?.type === "add_code_status_fetch";
      // The correlated r7 bridge already debited these same shared counters.
      if (!workCharged) {
        requireCurrentAddress(ip);
        this.charge("member-binding", [[120, MINUTE], [600, 10 * MINUTE]], observation);
        this.charge({ kind: "member-ip", ip }, [[240, MINUTE], [1200, 10 * MINUTE]], observation);
      }
      requireThat(C(input).length <= 160000, "limit_exceeded", 413);
      requireThat(input && typeof input === "object"); exact(input, Object.keys(input));
      const f = input;
      const association = groupId ? this.store.get<{ route: import("./add-auto-wire").GroupRoute; context?: AutoContext; closed?: boolean }>(AUTO_GROUP + groupId) : undefined;
      if (groupId) requireThat(association?.context?.selected_revision === 6, "unavailable", 404);
      const belongs = (request: unknown): boolean => {
        const f = request as { pair_id?: string; request?: { body?: { pair_id?: string } } };
        const pair = f.pair_id ?? f.request?.body?.pair_id;
        return association ? pair === association.route.r6.pair_id : !excludeGrouped || !pair || !groupedPair(this.store, pair);
      };
      if (f.type === "add_code_status_fetch") {
        exact(f, ["type", "pair_id", "offer_hash", "request_id"]); hexField(f.pair_id, 16); hexField(f.offer_hash, 32); hexField(f.request_id, 16);
        const bootstrap = this.store.get<StatusRoute>(STATUS + f.pair_id);
        const r = bootstrap && this.now() < bootstrap.expires + GRACE ? bootstrap : this.store.scan<PlanRoute>(PLAN, MAX_PLANS).find(p => p.value.pair_id === f.pair_id)?.value.status;
        requireThat(r && r.offer_hash === f.offer_hash && (r.requester.id === session.endpoint || r.joiner.id === session.endpoint) && list.body.devices.some(d => d.id === session.endpoint), "unavailable", 404);
        this.charge(`status-pair:${groupedPair(this.store, f.pair_id as string)?.group_id ?? f.pair_id}`, [[64, 10 * MINUTE]]);
        // Beyond grace only current ordinary member admission reaches this
        // branch. Historical membership never opens a bootstrap status route.
        const until = bootstrap && this.now() < bootstrap.expires + GRACE ? bootstrap.expires + GRACE : Number.MAX_SAFE_INTEGER;
        return this.enqueue(r.requester.id === session.endpoint ? "a_status" : "member_status", f, f.request_id, session.endpoint, until);
      }
      requireThat(session.endpoint === list.body.connector.id, "forbidden", 403);
      if (f.type === "add_code_status_register") {
        exact(f, ["type", "route"]);
        exact(f.route, ["pair_id", "offer_hash", "issued", "expires", "requester", "joiner", "transcript_hash"]);
        const r = f.route; hexField(r.pair_id, 16);
        const group = groupedPair(this.store, r.pair_id as string);
        if (group) {
          const context = this.store.get<{ context?: AutoContext }>(AUTO_GROUP + group.group_id)?.context;
          requireThat(context?.selected_revision === 6 && r.pair_id === group.r6.pair_id && context.pair_id === r.pair_id, "pair_used", 409);
          requireThat(r.issued === group.issued && r.expires === group.expires && canonical(r.requester) === canonical(group.requester) && r.offer_hash === context.offer_hash && canonical(r.joiner) === canonical(context.joiner) && (r.transcript_hash === null || context.transcript_hash === null || r.transcript_hash === context.transcript_hash), "idempotency_conflict", 409);
        }
        hexField(r.offer_hash, 32); uint(r.issued); uint(r.expires);
        checkDevice(r.requester); checkDevice(r.joiner); requireThat(!r.joiner.admin && r.joiner.id !== r.requester.id && r.joiner.id !== list.body.connector.id);
        if (r.transcript_hash !== null) hexField(r.transcript_hash, 32);
        const old = this.store.get<StatusRoute>(STATUS + r.pair_id);
        if (association) {
          requireThat(r.pair_id === association.route.r6.pair_id && canonical(r.transcript_hash) === canonical(association.context!.transcript_hash), "idempotency_conflict", 409);
          if (!recovery && (!old || old.transcript_hash !== r.transcript_hash)) requireThat(!association.closed && this.now() < association.route.expires, "pair_expired");
        }
        if (old) {
          requireThat(canonical({ ...old, transcript_hash: null }) === canonical({ ...r, transcript_hash: null }) && (old.transcript_hash === null || old.transcript_hash === r.transcript_hash), "idempotency_conflict", 409);
          requireThat(this.now() < old.expires + GRACE, "unavailable", 404);
        } else if (recovery && association) {
          requireThat(this.now() < association.route.expires + GRACE, "unavailable", 404);
        } else {
          requireThat(r.issued <= this.now() + MINUTE && r.expires > this.now() && r.expires > r.issued && r.expires - r.issued <= 600000, "pair_expired");
          const joinerId = r.joiner.id;
          requireThat(!list.body.devices.some(d => d.id === joinerId), "pair_used", 409);
          requireThat(list.body.devices.some(d => d.admin && canonical(d) === canonical(r.requester)), "forbidden", 403);
          if (!group) {
            requireAddCodeQuota(bootstrapCount(this.store, this.now()) < MAX_STATUS, "status_capacity");
            // Ungrouped staging reserves its lifetime slot before offering work.
            requireAddCodeQuota(authorizationCount(this.store) < MAX_PLANS, "plan_capacity");
          }
        }
        this.store.transaction(() => {
          recheck(); this.store.put(STATUS + r.pair_id, r, (r.expires as number) + GRACE);
          if (groupId) {
            const saved = this.store.get<Record<string, unknown>>(AUTO_GROUP + groupId)!;
            const generation = this.store.get<{ generation: number }>("adc7-bind:control")?.generation;
            this.store.put(AUTO_GROUP + groupId, { ...saved, legacyStatusGeneration: saved.legacyStatusGeneration ?? generation, ...(r.transcript_hash !== null && old?.transcript_hash !== r.transcript_hash ? { legacyTranscriptGeneration: generation } : {}) });
          }
        });
        return { type: "add_code_status_registered", pair_id: r.pair_id };
      }
      if (f.type === "add_code_plan_register") {
        exact(f, ["type", "route"]);
        exact(f.route, ["plan_id", "pair_id", "offer_hash", "plan_binding_hash", "predecessor_epoch", "predecessor_hash", "survivors"]);
        const r = f.route; hexField(r.plan_id, 16); hexField(r.pair_id, 16); hexField(r.offer_hash, 32); hexField(r.plan_binding_hash, 32); uint(r.predecessor_epoch, 1); hexField(r.predecessor_hash, 32);
        requireThat(Array.isArray(r.survivors) && r.survivors.length >= 1 && r.survivors.length <= 32);
        for (const s of r.survivors) { exact(s, ["device", "proposal_key"]); checkDevice(s.device); if (s.proposal_key !== null) hexField(s.proposal_key, 32); }
        const route = r as unknown as PlanRoute;
        requireThat(route.survivors.every((s, i) => i === 0 || s.device.id > route.survivors[i - 1]!.device.id));
        const old = this.store.get<PlanRoute>(PLAN + r.plan_id);
        let status = old?.status;
        if (old) {
          const withoutProposals = (p: PlanRoute) => { const { status: savedStatus, ...metadata } = p; return { ...metadata, survivors: p.survivors.map(s => ({ ...s, proposal_key: null })) }; };
          requireThat(canonical(withoutProposals(old)) === canonical(withoutProposals(route)) && old.survivors.every((s, i) => s.proposal_key === null || s.proposal_key === route.survivors[i]!.proposal_key), "idempotency_conflict", 409);
        } else {
          requireThat(!recovery, "not_found", 404);
          if (association) requireThat(!association.closed && association.context!.transcript_hash !== null && association.context!.pair_id === r.pair_id && this.now() < association.route.expires, "pair_expired");
          status = this.status(r.pair_id);
          if (association) requireThat(status.transcript_hash !== null && status.transcript_hash === association.context!.transcript_hash, "unavailable", 404);
          requireThat(this.now() < status.expires && status.offer_hash === r.offer_hash, "pair_expired");
          requireThat(r.predecessor_epoch === list.body.epoch && r.predecessor_hash === session.listHash && canonical(route.survivors.map(s => s.device)) === canonical(list.body.devices) && !route.survivors.some(s => s.device.id === status!.joiner.id), "unavailable", 404);
          // The saved status/group already owns this lifetime reservation.
          requireAddCodeQuota(authorizationCount(this.store) <= MAX_PLANS, "plan_capacity");
          requireThat(!hasLegacyPlanPair(this.store, route.pair_id), "idempotency_conflict", 409);
        }
        // No expiry: historical authorization lasts until binding deletion. No
        // receipt or private material is stored here; new plans never evict it.
        this.store.transaction(() => {
          recheck(); this.store.put(PLAN + r.plan_id, { ...route, status });
          if (groupId) {
            const saved = this.store.get<Record<string, unknown> & { legacyProposalGenerations?: (number | null)[] }>(AUTO_GROUP + groupId)!;
            const generation = this.store.get<{ generation: number }>("adc7-bind:control")?.generation;
            this.store.put(AUTO_GROUP + groupId, { ...saved, legacyPlanGeneration: saved.legacyPlanGeneration ?? generation, legacyProposalGenerations: route.survivors.map((s, i) => s.proposal_key === null ? null : saved.legacyProposalGenerations?.[i] ?? generation ?? null) });
          }
        });
        return { type: "add_code_plan_registered", plan_id: r.plan_id };
      }
      if (f.type === "add_code_read_poll") {
        exact(f, ["type", "limit"]); uint(f.limit, 1); requireThat(f.limit <= 8, "limit_exceeded");
        const jobs = this.jobs().filter(row => row.value.expires > this.now() && !row.value.response && belongs(row.value.request)).slice(0, f.limit);
        if (jobs.length) console.log(JSON.stringify({ code: "add_code.queue.observed", channel: "read", count: jobs.length,
          measuredCount: jobs.filter(row => row.value.queued_at !== undefined).length,
          queueMs: Math.max(0, ...jobs.map(row => row.value.queued_at === undefined ? 0 : this.now() - row.value.queued_at)) }));
        return { type: "add_code_read_requests", requests: jobs.map(row => ({ kind: row.value.kind, endpoint: row.value.endpoint, request: row.value.request })) };
      }
      requireThat(f.type === "add_code_read_result", "unknown_operation"); exact(f, ["type", "request_id", "response"]); hexField(f.request_id, 16);
      const job = this.store.get<Job>(JOB + f.request_id);
      requireThat(job && this.now() < job.expires && belongs(job.request), "unavailable", 404);
      exact(f.response, ["type", "request_id", "enc", "ciphertext"]);
      const response = f.response;
      requireThat(response.type === (job.kind === "terminal" ? "add_terminal_result" : "add_code_status_result") && response.request_id === job.request_id);
      hexField(response.enc, 32); hexField(response.ciphertext, 65536 + 16);
      requireThat(C(response).length <= 150000, "limit_exceeded", 413);
      requireThat(!job.response || canonical(job.response) === canonical(response), "idempotency_conflict", 409);
      this.store.put(JOB + f.request_id, { ...job, response }, job.expires);
      return { type: "add_code_read_result_stored", request_id: f.request_id };
    });
  }
}
