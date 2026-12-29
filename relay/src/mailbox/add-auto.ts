// SPDX-License-Identifier: MIT
import { terminalNotice, terminalResult, packetTerminal, type PacketTerminal, type GroupTerminal, type TerminalFenced } from './add-auto-terminal';
import { createHash } from "node:crypto";
import type { AutoLease } from "./add-auto-control";
import { autoObserved } from "./add-auto-binding";
import { AddCodeRendezvous, checkRendezvousRecord, type AddCodePrincipal, type Route, type TicketPacket, type RecordHeader } from "./add-code";
import { addressRecord, chargeAddCodeQuota, requireAddCodeQuota, sameAddress, type AddressIds } from "./add-code-quota";
import { requireCurrentAddress, routeDeviceAddress } from "./add-code-address";
import { autoPacket, autoRecord, contextShape, groupRoute, same, MODE, packetByRevision, type AutoPacket, type GroupRoute, type AutoContext } from "./add-auto-wire";
import { C, canonical, digest, exact, hexField, requireThat, uint } from "./wire";

export interface OriginGroup {
  route: GroupRoute; hash: string; state: "registered" | "published" | "closed"; completed: boolean;
  hashes: [string, string] | null; context?: AutoContext;
  generation?: number;
  fence?: { type: "add_auto_ticket_fenced"; group_id: string; route_hash: string; through: number; inbox_hash: string };
  terminalFence?: TerminalFenced; terminalNotice?: GroupTerminal;
  packetTerminals?: PacketTerminal[]; withdrawals?: Record<string,string>;
  high: number; entries: { admission: number; revision: 6 | 7; packet_hash: string; request: string; wake_pending?: boolean }[];
}
/** The v6 origin object owns both revisions. The group journal lives on its
 * reserved v6 row; v7 has a separate route index, never a second coordinator. */
export class AddAutoRendezvous extends AddCodeRendezvous {
  constructor(store: import("./storage").MailboxStorage, now = Date.now, wake?: (binding: string) => Promise<void>, private readonly creationAllowed = () => true, private readonly terminalStatus?: (group: string, binding: string, origin: string) => Promise<void>) { super(store, now, wake); }
  control(binding: string, lease: AutoLease): void {
    lease = { generation: lease.generation, connection: lease.connection, mode: lease.mode, ...(lease.terminal ? { terminal: true } : {}) };
    this.store.transaction(() => {
      this.clockCheck(); requireThat(!this.store.get(`adc:revoked:${binding}`), "unavailable", 404);
      const key = `adc7:control:${binding}`, old = this.store.get<AutoLease>(key);
      requireThat(!old || lease.generation >= old.generation && (lease.generation !== old.generation || (canonical(lease) === canonical(old) || lease.terminal === true && canonical({ ...lease, terminal: false }) === canonical({ ...old, terminal: false }))), "not_found", 404);
      requireAddCodeQuota(!!old || this.routes().length + this.store.scan("adc7:control:", 8192).length < 8192, "route_capacity");
      const until = Math.max(this.now() + 660000, ...this.routes().filter(r => r.binding === binding).map(r => r.header.expires + 600000));
      this.store.put(key, lease, until);
    });
  }
  private permission(p: AddCodePrincipal, creation = false): void {
    if (!p.auto) return; // Direct in-process fixtures bypass the internal RPC envelope.
    const saved = this.store.get<AutoLease>(`adc7:control:${p.binding}`);
    requireThat(saved && saved.generation === p.auto.generation && saved.connection === p.auto.connection && saved.mode === p.auto.mode && (!creation || saved.mode === "creation" && saved.terminal === true), "not_found", 404);
  }
  protected discoveryAllowed(row: Route): boolean {
    if (!row.group && !row.sibling7) return true;
    const saved = this.store.get<AutoLease>(`adc7:control:${row.binding}`);
    const group = row.group ?? (row.sibling7 ? this.routes().find(r => r.group?.route.r7.ticket_id === row.ticket)?.group : undefined);
    return !group?.fence && !group?.terminalFence && this.creationAllowed() && saved?.mode === "creation" && saved.terminal === true;
  }
  private clockCheck(): void { const last = this.store.get<{ time: number }>("adc7:clock"); requireThat(!last || this.now() >= last.time, "unavailable", 404); }
  protected save(row: Route): void {
    if (row.group || row.sibling7) {
      this.clockCheck(); const old = this.store.get<{ time: number; until: number }>("adc7:clock");
      const until = Math.max(old?.until ?? 0, row.header.expires + 600000);
      this.store.put("adc7:clock", { time: this.now(), until }, until);
    }
    super.save(row);
  }
  nextAlarm(): number | null {
    const old = super.nextAlarm(); return this.store.scan("adc7:", 1).length ? Math.max(this.now() + 1, Math.min(old ?? Infinity, this.now() + 60000)) : old;
  }
  private group(id: unknown): { row: Route; g: OriginGroup } {
    this.clockCheck(); hexField(id, 16);
    const ticket = this.store.get<string>(`adc7:group:${id}`);
    const row = ticket && this.store.get<Route>(`adc:route:${ticket}`);
    requireThat(row && row.group && this.now() < row.group.route.expires + 600000, "unavailable", 404); return { row, g: row.group };
  }
  private persist(row: Route): void { this.save(row); }
  private work(p: AddCodePrincipal, observation = false): void {
    requireCurrentAddress(p.ip);
    this.charge(`member-binding:${p.binding}`, [[120, 60000], [600, 3600000]], undefined, "adc:quota:", observation);
    this.charge({ kind: "member-ip", ip: p.ip }, [[240, 60000], [1200, 3600000]], undefined, "adc:quota:", observation);
  }
  private assertLive(g: OriginGroup): void { this.live(g.route.r6.header); requireThat(g.state !== "closed", "pair_used", 409); }
  async member(input: unknown, p: AddCodePrincipal, origin: string, creation = this.creationAllowed()): Promise<unknown> {
    requireThat(input && typeof input === "object"); exact(input, Object.keys(input));
    const type = input.type;
    this.permission(p);
    if (typeof type !== "string" || !type.startsWith("add_auto_")) {
      const ticket = type === "add_code_ticket_result" ? (input.packet as TicketPacket)?.header?.ticket_id : input.ticket_id;
      const row = typeof ticket === "string" ? this.store.get<Route>(`adc:route:${ticket}`) : undefined;
      if (row?.group) {
        if (type === "add_code_ticket_poll") {
          this.work(p, p.push === true);
          this.own(row, p); requireThat(p.connector, "forbidden", 403); this.assertLive(row.group);
          this.charge(`poll:${p.binding}`, [[60, 60000]]);
          return { type: "add_code_ticket_packets", ticket_id: ticket, packets: row.group.entries.filter(e => e.revision === 6).map(e => ({ packet_hash: e.packet_hash, packet: this.store.get(`adc7:packet:${row.group!.route.group_id}:${e.packet_hash}`) })) };
        }
        if (type === "add_code_ticket_result") {
          exact(input, ["type", "packet_hash", "packet"]); this.work(p);
          return this.result(row, input.packet_hash, input.packet, p, origin, 6);
        }
        // A legacy close fences the whole group; legacy register cannot detach it.
        if (type === "add_code_ticket_close") {
          exact(input, ["type", "ticket_id", ...("completed" in input ? ["completed"] : [])]);
          requireThat(input.completed === undefined || typeof input.completed === "boolean");
          await this.member({ type: "add_auto_group_close", group_id: row.group.route.group_id, route_hash: row.group.hash, completed: input.completed === true }, p, origin);
          return { type: "add_code_ticket_closed", ticket_id: ticket };
        }
        requireThat(false, "idempotency_conflict", 409);
      }
      if (type === "add_code_put") {
        const record = input.record as { header?: { record_id?: string } };
        requireThat(!this.routes().some(r => r.group && r.header.record_id === record?.header?.record_id), "idempotency_conflict", 409);
      }
      return super.member(input, p, origin);
    }
    requireThat(["add_auto_packet_poll", "add_auto_packet_terminal_store", "add_auto_terminal_fence", "add_auto_group_terminal", "add_auto_group_register", "add_auto_group_put", "add_auto_group_inspect", "add_auto_group_close", "add_auto_origin_context", "add_auto_ticket_poll", "add_auto_ticket_fence", "add_auto_ticket_refusal", "add_auto_ticket_result"].includes(String(type)), "unknown_operation");
    return autoObserved(type === 'add_auto_packet_terminal_store' ? 'ticket' : type === 'add_auto_packet_poll' ? 'read' : type === "add_auto_group_terminal" ? "notice" : type === "add_auto_group_close" ? "cleanup" : type === "add_auto_ticket_poll" ? "read" : type === "add_auto_ticket_result" ? "ticket" : "publish", this.now, async () => {
      if (type !== "add_auto_group_close") this.work(p, type === "add_auto_packet_poll" || type === "add_auto_group_inspect" || type === "add_auto_ticket_poll");
      requireThat(!this.store.get(`adc:revoked:${p.binding}`), "pair_used", 409);
      if (type === 'add_auto_packet_poll') {
        exact(input,['type','group_id','after','limit']); uint(input.after); uint(input.limit,1); requireThat(input.after<=30); requireThat(input.limit<=8);
        const {row,g}=this.group(input.group_id); this.own(row,p); requireThat(p.connector,'forbidden',403);
        requireThat(input.after<=g.high); this.charge(`poll:${p.binding}`,[[60,60000]]);
        const entries=g.entries.filter(e=>e.admission>(input.after as number)).slice(0,input.limit);
        const next=entries.at(-1)?.admission??input.after;
        return {type:'add_auto_packet_jobs',group_id:g.route.group_id,after:input.after,next,more:g.entries.some(e=>e.admission>(next as number)),jobs:entries.map(e=>({
          admission:e.admission,revision:e.revision,packet_hash:e.packet_hash,
          header:e.revision===7 ? {...MODE,group_id:g.route.group_id,origin:g.route.r7.header.origin,ticket_id:g.route.r7.ticket_id,request_id:e.request}
            : {extension:'trusted_add_code_v1',revision:6,origin:g.route.r6.header.origin,ticket_id:g.route.r6.ticket_id,request_id:e.request},
          packet:this.store.get(`adc7:packet:${g.route.group_id}:${e.packet_hash}`)??null,withdrawal:g.withdrawals?.[e.packet_hash]??null
        }))};
      }
      if (type === 'add_auto_packet_terminal_store') {
        exact(input,['type','group_id','route_hash','result']); requireThat(p.connector,'forbidden',403);
        const initial=this.group(input.group_id); this.own(initial.row,p); same(initial.g.hash,input.route_hash);
        const result=await packetTerminal(input.result,initial.g.route);
        return this.store.transaction(()=>{
          this.permission(p); const {row,g}=this.group(input.group_id); this.own(row,p); same(g.hash,input.route_hash);
          requireThat(g.entries.some(e=>e.revision===7 && e.packet_hash===result.body.packet_hash && e.request===result.body.header.request_id),'unavailable',404);
          requireThat(this.now()>=g.route.issued && (result.body.state!=='expired'||this.now()>=g.route.expires),'pair_expired');
          const old=g.packetTerminals?.find(r=>r.body.packet_hash===result.body.packet_hash);
          if(old)same(old,result);else {requireThat((g.packetTerminals?.length??0)<30,'quota_exceeded',429);g.packetTerminals=[...g.packetTerminals??[],result];}
          this.persist(row);return {type:'add_auto_packet_terminal_stored',group_id:g.route.group_id,packet_hash:result.body.packet_hash};
        });
      }
      if (type === "add_auto_terminal_fence") {
        exact(input, ["type", "group_id", "route_hash"]); requireThat(C(input).length <= 512, "limit_exceeded", 413);
        requireThat(p.connector, "forbidden", 403);
        return this.store.transaction(() => {
          this.permission(p); const { row, g } = this.group(input.group_id); this.own(row, p); same(g.hash, input.route_hash);
          if (g.terminalFence) return g.terminalFence;
          const inbox = g.entries.map(({ admission, revision, packet_hash }) => ({ admission, revision, packet_hash }));
          g.terminalFence = { type: "add_auto_terminal_fenced", group_id: g.route.group_id, route_hash: g.hash,
            through: g.fence?.through ?? g.high, inbox_hash: g.fence?.inbox_hash ?? createHash("sha256").update(C(inbox)).digest("hex") };
          this.store.delete(`adc:record:${row.ticket}`); this.store.delete(`adc7:record:${g.route.r7.ticket_id}`); this.persist(row); return g.terminalFence;
        });
      }
      if (type === "add_auto_group_terminal") {
        exact(input, ["type", "group_id", "route_hash", "notice"]); requireThat(C(input).length <= 4096, "limit_exceeded", 413); requireThat(p.connector, "forbidden", 403);
        const initial = this.group(input.group_id); this.own(initial.row, p); same(initial.g.hash, input.route_hash);
        const notice = await terminalNotice(input.notice, initial.g.route), notice_hash = await digest(C(input.notice));
        return this.store.transaction(() => {
          this.permission(p); const { row, g } = this.group(input.group_id); this.own(row,p); same(g.hash,input.route_hash);
          requireThat(g.terminalFence?.through === 0 && g.terminalFence.inbox_hash === createHash("sha256").update(C([])).digest("hex") && g.high === 0 && !g.context && !g.entries.length, "idempotency_conflict",409);
          requireThat(this.now() >= g.route.issued && (notice.body.state !== "expired" || this.now() >= g.route.expires),"pair_expired");
          if (g.terminalNotice) same(g.terminalNotice,notice); else g.terminalNotice = notice;
          this.persist(row); return { type: "add_auto_group_terminal_stored", group_id: g.route.group_id, route_hash: g.hash, notice_hash };
        });
      }
      if (type === "add_auto_group_register") {
        exact(input, ["type", "route"]); requireThat(p.connector, "forbidden", 403); groupRoute(input.route, origin);
        const route = input.route; same(route.binding, p.binding); const hash = await digest(C(route));
        return this.store.transaction(() => {
          requireThat(!this.store.get(`adc:revoked:${p.binding}`), "pair_used", 409);
          this.permission(p);
          const old = this.store.get<string>(`adc7:group:${route.group_id}`);
          if (old) { const { row, g } = this.group(route.group_id); this.own(row, p); same(g.hash, hash); return { type: "add_auto_group_registered", group_id: route.group_id, route_hash: hash }; }
          requireThat(creation && this.creationAllowed(), "not_found", 404); this.permission(p, true);
          this.live(route.r6.header);
          requireAddCodeQuota((this.store.get<number>("adc:admission-fence") ?? 0) <= this.now(), "admission_fence");
          const rows = this.routes(), live = rows.filter(r => !r.terminal && r.header.expires > this.now());
          requireAddCodeQuota(rows.length + this.store.scan("adc7:control:", 8192).length + 2 <= 8192, "route_capacity"); requireAddCodeQuota(live.length + 2 <= 3840, "live_capacity");
          requireAddCodeQuota(live.filter(r => r.binding === p.binding).length + 2 <= 2, "live_binding");
          requireAddCodeQuota(!p.account || live.filter(r => r.account === p.account).length + 2 <= 8, "live_account");
          const locator = route.r7.header.locator;
          requireThat(live.filter(r => r.header.locator === locator && (r.group || r.sibling7 || r.recordHash && !r.recordDeleted)).length + 2 <= 4, "locator_capacity", 409);
          for (const s of [route.r6, route.r7]) {
            requireThat(!this.store.get(`adc:route:${s.ticket_id}`) && !this.store.get(`adc7:route:${s.ticket_id}`), "idempotency_conflict", 409);
            requireThat(!rows.some(r => r.binding === p.binding && r.header.record_id === s.header.record_id), "idempotency_conflict", 409);
            this.charge(`create:${p.account ? `account:${p.account}` : `endpoint:${p.principal ?? p.endpoint}`}`, [[20, 86400000]]); this.charge({ kind: "create-ip", ip: p.ip }, [[60, 3600000]]);
          }
          const g: OriginGroup = { route, hash, state: "registered", completed: false, hashes: null, high: 0, entries: [], ...(p.auto ? { generation: p.auto.generation } : {}) };
          for (const s of [route.r6, route.r7]) this.save({ header: s.header as RecordHeader, ticket: s.ticket_id, binding: p.binding, account: p.account, connector: p.endpoint, creationIp: addressRecord(p.ip), attempts: 0, pending: [], ...(s.revision === 6 ? { group: g } : { sibling7: true }) });
          this.store.put(`adc7:group:${route.group_id}`, route.r6.ticket_id, route.expires + 600000);
          return { type: "add_auto_group_registered", group_id: route.group_id, route_hash: hash };
        });
      }
      if (type === "add_auto_group_put") {
        exact(input, ["type", "group_id", "route_hash", "r6_record", "r7_record"]); requireThat(p.admin && !p.connector, "forbidden", 403);
        checkRendezvousRecord(input.r6_record, origin); autoRecord(input.r7_record, origin); requireThat(C(input).length <= 85000, "limit_exceeded", 413);
        const record6 = input.r6_record, record7 = input.r7_record;
        const hashes: [string, string] = [await digest(C(record6)), await digest(C(record7))];
        hexField(input.group_id, 16); const ticket = this.store.get<string>(`adc7:group:${input.group_id}`);
        const saved = ticket ? this.store.get<Route>(`adc:route:${ticket}`)?.creationIp : undefined, creator = await routeDeviceAddress(saved, p.ip);
        const stored = this.store.transaction(() => {
          this.permission(p); requireCurrentAddress(p.ip);
          const { row, g } = this.group(input.group_id);
          if (canonical(row.creationIp ?? null) === canonical(saved ?? null)) row.creationIp = creator; same(g.hash, input.route_hash); requireThat(row.binding === p.binding && g.route.requester.id === p.endpoint, "forbidden", 403);
          requireThat(!this.store.get(`adc:revoked:${p.binding}`), "pair_used", 409);
          same(record6.header, g.route.r6.header); same(record7.header, g.route.r7.header);
          if (g.hashes) same(g.hashes, hashes);
          else {
            requireThat(creation && this.creationAllowed(), "not_found", 404); this.permission(p, true); this.assertLive(g); requireThat(!g.fence && !g.terminalFence,"pair_used",409);
            if (!sameAddress(row.creationIp, p.ip)) for (let i = 0; i < 2; i++) this.charge({ kind: "create-ip", ip: p.ip }, [[60, 3600000]]);
            const other = this.store.get<Route>(`adc7:route:${g.route.r7.ticket_id}`)!;
            if (canonical(other.creationIp ?? null) === canonical(saved ?? null)) other.creationIp = creator;
            g.state = "published"; g.hashes = hashes; row.publisher = p.endpoint; row.recordHash = hashes[0]; other.publisher = p.endpoint; other.recordHash = hashes[1];
            this.store.put(`adc:record:${row.ticket}`, input.r6_record, g.route.expires); this.store.put(`adc7:record:${other.ticket}`, input.r7_record, g.route.expires);
            this.store.put(this.recordRouteKey(p.binding, row.header.locator, hashes[0]), row.ticket, g.route.expires + 600000);
            this.save(other); this.persist(row);
          }
          return { type: "add_auto_group_stored", group_id: input.group_id, route_hash: g.hash, r6_record_hash: hashes[0], r7_record_hash: hashes[1] };
        });
        if (this.wake) try { await this.wake(p.binding); } catch (error) { console.log(JSON.stringify({ code: "add_auto.publish.degraded", errorType: "Error", errorCode: "delivery_unknown" })); }
        this.permission(p); return stored;
      }
      if (type === "add_auto_origin_context") {
        exact(input, ["type", "context"]); contextShape(input.context); const c = input.context;
        const { row, g } = this.group(c.group_id); requireThat(g.terminalFence?.through !== 0, "idempotency_conflict", 409); this.own(row, p); requireThat(p.connector, "forbidden", 403);
        same(c.binding, g.route.binding); same(c.pair_id, (c.selected_revision === 6 ? g.route.r6 : g.route.r7).pair_id);
        if (g.context) { same({ ...g.context, transcript_hash: null }, { ...c, transcript_hash: null }); requireThat(g.context.transcript_hash === null || g.context.transcript_hash === c.transcript_hash, "idempotency_conflict", 409); }
        else requireThat(g.fence && g.entries.some(e => e.packet_hash === c.packet_hash && e.revision === c.selected_revision), "unavailable", 404);
        const hash = await digest(C(c)); this.permission(p);
        requireThat(p.auto?.mode === "recovery" || creation && this.creationAllowed(), "not_found", 404);
        const fresh = this.group(c.group_id); requireThat(fresh.g.terminalFence?.through !== 0, "idempotency_conflict", 409);
        if (fresh.g.context) { same({ ...fresh.g.context, transcript_hash: null }, { ...c, transcript_hash: null }); requireThat(fresh.g.context.transcript_hash === null || fresh.g.context.transcript_hash === c.transcript_hash, "idempotency_conflict", 409); }
        fresh.g.context = c; this.persist(fresh.row); return { type: "add_auto_context_registered", group_id: c.group_id, context_hash: hash };
      }
      if (type === "add_auto_ticket_result" || type === "add_auto_ticket_refusal") {
        exact(input, ["type", "group_id", "packet_hash", "packet"]); const { row } = this.group(input.group_id); return this.result(row, input.packet_hash, input.packet, p, origin, 7, type === "add_auto_ticket_refusal");
      }
      exact(input, type === "add_auto_ticket_poll" ? ["type", "group_id", "after", "limit"] : ["type", "group_id", "route_hash", ...(type === "add_auto_group_close" ? ["completed"] : [])]);
      const { row, g } = this.group(input.group_id); requireThat(row.binding === p.binding, "forbidden", 403);
      if (type === "add_auto_ticket_poll") {
        requireThat(p.connector, "forbidden", 403); this.own(row, p); this.assertLive(g); uint(input.after); uint(input.limit, 1); requireThat(input.after <= g.high && input.limit <= 8);
        this.charge(`poll:${p.binding}`, [[60, 60000]]);
        const entries = g.entries.filter(e => e.admission > (input.after as number)).slice(0, input.limit);
        const next = entries.at(-1)?.admission ?? input.after;
        return { type: "add_auto_ticket_packets", group_id: input.group_id, after: input.after, next, more: g.entries.some(e => e.admission > (next as number)), packets: entries.map(({ admission, revision, packet_hash }) => ({ admission, revision, packet_hash, packet: this.store.get(`adc7:packet:${g.route.group_id}:${packet_hash}`) })) };
      }
      same(g.hash, input.route_hash);
      if (type === "add_auto_ticket_fence") {
        requireThat(C(input).length <= 512, "limit_exceeded", 413); requireThat(p.connector, "forbidden", 403); this.own(row, p);
        if (g.fence) return g.fence;
        requireThat(!g.terminalFence,"idempotency_conflict",409);
        requireThat(creation && this.creationAllowed(), "not_found", 404); this.permission(p, true); this.assertLive(g); requireThat(g.state === "published", "unavailable", 404);
        return this.store.transaction(() => {
          this.permission(p, true); requireThat(creation && this.creationAllowed() && !this.store.get(`adc:revoked:${p.binding}`), "not_found", 404);
          const fresh = this.group(input.group_id); this.own(fresh.row, p); same(fresh.g.hash, input.route_hash);
          if (fresh.g.fence) return fresh.g.fence;
          this.assertLive(fresh.g); requireThat(fresh.g.state === "published", "unavailable", 404);
          // Hash synchronously inside the admission transaction: the latch and
          // complete snapshot ACK commit together, even with racing HTTP waits.
          const inbox = fresh.g.entries.map(({ admission, revision, packet_hash }) => ({ admission, revision, packet_hash }));
          const inbox_hash = createHash("sha256").update(C(inbox)).digest("hex");
          fresh.g.fence = { type: "add_auto_ticket_fenced", group_id: fresh.g.route.group_id, route_hash: fresh.g.hash, through: fresh.g.high, inbox_hash };
          this.store.delete(`adc:record:${fresh.row.ticket}`); this.store.delete(`adc7:record:${fresh.g.route.r7.ticket_id}`);
          this.persist(fresh.row); return fresh.g.fence;
        });
      }
      if (type === "add_auto_group_inspect") {
        requireThat(p.connector && row.connector === p.endpoint || p.admin && g.route.requester.id === p.endpoint, "forbidden", 403);
        return { type: "add_auto_group_state", group_id: input.group_id, route_hash: g.hash, state: g.state, r6_record_hash: g.hashes?.[0] ?? null, r7_record_hash: g.hashes?.[1] ?? null };
      }
      requireThat(type === "add_auto_group_close", "unknown_operation"); requireThat(p.connector, "forbidden", 403); this.own(row, p); requireThat(typeof input.completed === "boolean");
      requireThat(!g.completed || input.completed, "idempotency_conflict", 409);
      if (g.state === "closed" && (input.completed !== true || g.completed)) this.cleanupCharge(p);
      this.store.transaction(() => {
        g.state = "closed"; g.completed ||= input.completed as boolean;
        this.store.delete(`adc:record:${row.ticket}`); this.store.delete(`adc7:record:${g.route.r7.ticket_id}`);
        // Frozen per-slot associations and seals survive either Close until expiry.
        row.terminal = true; const other = this.store.get<Route>(`adc7:route:${g.route.r7.ticket_id}`)!; other.terminal = true; this.save(other); this.persist(row);
      });
      return { type: "add_auto_group_closed", group_id: input.group_id, route_hash: g.hash };
    });
  }
  private result(row: Route, hash: unknown, packet: unknown, p: AddCodePrincipal, origin: string, revision: 6 | 7, refusal = false): unknown {
    requireThat(p.connector, "forbidden", 403); this.own(row, p); const g = row.group!; this.live(g.route.r6.header); hexField(hash, 32); packetByRevision(packet, origin, revision, true);
    const h = (packet as AutoPacket).header, entry = g.entries.find(e => e.packet_hash === hash);
    requireThat(g.fence && g.context && entry?.revision === revision && entry.admission <= g.fence.through, "unavailable", 404);
    requireThat(refusal ? revision === 7 && g.context.packet_hash !== hash : g.context.selected_revision === revision && g.context.packet_hash === hash, "unavailable", 404);
    const admitted = this.store.get<AutoPacket>(`adc7:packet:${g.route.group_id}:${hash}`);
    requireThat(admitted, "unavailable", 404); same(h, admitted.header);
    const key = refusal ? `adc7:refusal:${g.route.group_id}:${hash}` : `adc7:result:${g.route.group_id}`;
    const old = this.store.get(key); if (old) same(old, packet); else this.store.put(key, packet, g.route.expires);
    return revision === 6 ? { type: "add_code_ticket_result_stored", ticket_id: h.ticket_id } : { type: refusal ? "add_auto_ticket_refusal_stored" : "add_auto_ticket_result_stored", group_id: g.route.group_id, packet_hash: hash, request_id: h.request_id };
  }

  async fetchAuto(value: unknown, ip: AddressIds, account?: string): Promise<unknown> {
    return autoObserved("publish", this.now, () => {
      this.clockCheck(); this.sweep(); this.charge({ kind: "fetch-ip", ip }, [[30, 60000], [300, 3600000]]); if (account) this.charge(`fetch-account:${account}`, [[30, 60000], [300, 3600000]]);
      exact(value, ["locator"]); requireThat(typeof value.locator === "string" && /^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{2}$/.test(value.locator)); this.charge(`fetch-locator:${value.locator}`, [[120, 60000], [600, 600000]]);
      const records = this.routes().filter(r => r.sibling7 && !r.terminal && r.header.expires > this.now() && r.header.locator === value.locator && r.recordHash && this.discoveryAllowed(r)).map(r => this.store.get(`adc7:record:${r.ticket}`));
      requireThat(records.length && records.every(Boolean), "unavailable", 404); requireThat(records.length <= 4 && records.reduce<number>((n, r) => n + C(r).length, 0) <= 163840, "limit_exceeded"); return { records };
    });
  }
  async ticket(value: unknown, origin: string, ip: AddressIds, enabled = true): Promise<unknown> {
    const ticket = (value as TicketPacket)?.header?.ticket_id;
    const row = typeof ticket === "string" ? this.store.get<Route>(`adc:route:${ticket}`) : undefined;
    requireThat(enabled || row?.group, "not_found", 404);
    return row?.group ? this.admit(value, origin, ip, row.group.route.group_id, 6, enabled) : super.ticket(value, origin, ip);
  }
  async ticketAuto(value: unknown, origin: string, ip: AddressIds, enabled = true, admissionCheck: () => void = () => {}): Promise<unknown> {
    autoPacket(value, origin); return this.admit(value, origin, ip, value.header.group_id, 7, enabled, admissionCheck);
  }
  observation(group: string, hash: string): { binding: string; expires: number; response: { pending: true } | { packet: unknown } | PacketTerminal } {
    const { row, g } = this.group(group);
    requireThat(!this.store.get(`adc:revoked:${row.binding}`) && this.now() < g.route.expires && g.entries.some(e => e.packet_hash === hash), "unavailable", 404);
    const packet = g.context?.packet_hash === hash ? this.store.get(`adc7:result:${group}`) : this.store.get(`adc7:refusal:${group}:${hash}`);
    return { binding: row.binding, expires: g.route.expires, response: g.packetTerminals?.find(result=>result.body.packet_hash===hash) ?? (packet ? { packet } : { pending: true }) };
  }
  private async admit(value: unknown, origin: string, ip: AddressIds, group: string, revision: 6 | 7, enabled = true, admissionCheck: () => void = () => {}, withdrawal?: string): Promise<unknown> {
    return autoObserved("ticket", this.now, async () => {
      admissionCheck(); packetByRevision(value, origin, revision); const hash = await digest(C(value)); admissionCheck();
      let admitted: { row: Route; g: OriginGroup };
      try { admitted = this.group(group); }
      catch (error) { if (enabled) this.charge({ kind: "ticket-ip", ip }, [[30, 60000], [300, 3600000]]); throw error; }
      const slot = revision === 6 ? admitted.g.route.r6 : admitted.g.route.r7;
      requireThat(!this.store.get(`adc:revoked:${admitted.row.binding}`), "unavailable", 404);
      same((value as AutoPacket).header.ticket_id, slot.ticket_id);
      requireThat(this.now() < admitted.g.route.expires && admitted.g.state !== "registered", "unavailable", 404);
      const control = this.store.get<AutoLease>(`adc7:control:${admitted.row.binding}`);
      enabled = enabled && this.creationAllowed() && (!control || control.mode === "creation" && control.terminal === true);
      requireThat(enabled || admitted.g.entries.some(e => e.packet_hash === hash), "not_found", 404);
      this.charge({ kind: "ticket-ip", ip }, [[30, 60000], [300, 3600000]]);
      // Refusal after selection is still an attempt. Keep this transaction
      // independent of the inbox mutation so a failed packet never refunds it.
      this.store.transaction(() => {
        const { row, g } = this.group(group);
        this.charge(`ticket:${row.ticket}`, [[6, 60000]], g.route.expires); requireAddCodeQuota(row.attempts < 30, "ticket_attempts"); row.attempts++; this.persist(row);
      });
      let notify = false;
      const result = this.store.transaction(() => {
        const { row, g } = this.group(group), existing = g.entries.find(e => e.packet_hash === hash);
        const identity = g.entries.find(e => e.revision === revision && e.request === (value as AutoPacket).header.request_id);
        requireThat(!identity || identity.packet_hash === hash, "idempotency_conflict", 409);
        if (existing) {
          if(withdrawal){g.withdrawals={...g.withdrawals,[hash]:withdrawal};this.persist(row);}
          requireThat(revision !== 6 || !g.context || g.context.packet_hash === hash, "pair_used", 409);
          const packet = g.context?.packet_hash === hash ? this.store.get(`adc7:result:${group}`) : this.store.get(`adc7:refusal:${group}:${hash}`);
          notify = !packet && existing.wake_pending !== false;
          console.log(JSON.stringify({ code: "add_auto.ticket.progress", phase: packet ? "cached_retrieval" : "pending_retrieval" }));
          return packet ? { packet } : { pending: true };
        }
        requireThat(!g.fence && !g.terminalFence && !g.context && g.state === "published", "pair_used", 409);
        requireAddCodeQuota(g.high < 30, "ticket_queue");
        g.entries.push({ admission: ++g.high, revision, packet_hash: hash, request: (value as AutoPacket).header.request_id, wake_pending: true });
        if(withdrawal)g.withdrawals={...g.withdrawals,[hash]:withdrawal};
        this.store.put(`adc7:packet:${group}:${hash}`, value, g.route.expires); this.persist(row);
        notify = true;
        return { pending: true };
      });
      const { row } = this.group(group);
      // Retries create no work, but a failed cross-object notification remains
      // owned by this bounded admission until acknowledged. Reconstruction must
      // retain that recovery path without repeatedly waking an acknowledged job.
      if (this.wake && notify) try {
        await this.wake(row.binding);
        this.store.transaction(() => {
          const current = this.group(group), entry = current.g.entries.find(e => e.packet_hash === hash);
          if (entry) { entry.wake_pending = false; this.persist(current.row); }
        });
      } catch (error) { console.log(JSON.stringify({ code: "add_auto.ticket.degraded", errorType: "Error", errorCode: "delivery_unknown" })); }
      return result;
    });
  }
  async withdrawAuto(packet: AutoPacket, signature: string, origin: string, ip: AddressIds, enabled: boolean, admit=()=>{}): Promise<unknown> {
    return autoObserved('cancel',this.now,async()=>{
      autoPacket(packet,origin); hexField(signature,64); const hash=await digest(C(packet)); admit();
      const {row,g}=this.group(packet.header.group_id);
      if(g.entries.some(e=>e.revision===7 && e.packet_hash===hash)) {
        await this.terminalObservation(packet,origin,ip,admit);
        this.store.transaction(()=>{admit();const current=this.group(packet.header.group_id);requireThat(!this.store.get(`adc:revoked:${current.row.binding}`),'unavailable',404);current.g.withdrawals={...current.g.withdrawals,[hash]:signature};this.persist(current.row);});
        if(this.wake)await this.wake(row.binding);
      } else await this.admit(packet,origin,ip,packet.header.group_id,7,enabled,admit,signature);
      return this.terminalCurrent(packet,hash).response;
    });
  }
  async terminalObservation(packet: AutoPacket, origin: string, ip: AddressIds, admit = () => {}): Promise<{ response: object; binding: string; expires: number }> {
    return autoObserved("read", this.now, async () => {
      autoPacket(packet, origin); const hash = await digest(C(packet)); admit();
      const { row, g } = this.group(packet.header.group_id);
      requireThat(!this.store.get(`adc:revoked:${row.binding}`), "unavailable", 404); same(packet.header.ticket_id, g.route.r7.ticket_id, "scope_mismatch");
      this.charge({ kind: "ticket-ip", ip }, [[30,60000],[300,3600000]]);
      await this.verification(ip);
      if (this.terminalStatus) await this.terminalStatus(g.route.group_id,row.binding,origin);
      else chargeAddCodeQuota(this.store,this.now(),`adc-read:quota:status-pair:${g.route.group_id}`, 'adc-read:quota:', [[64,600000]], 'status_pair');
      admit();
      return this.terminalCurrent(packet, hash);
    });
  }
  terminalCurrent(packet: Pick<AutoPacket,'header'>, hash: string): { response: object; binding: string; expires: number } {
    const { row,g } = this.group(packet.header.group_id); requireThat(!this.store.get(`adc:revoked:${row.binding}`), "unavailable",404);
    same(packet.header.ticket_id,g.route.r7.ticket_id,"scope_mismatch");
    const exact=g.packetTerminals?.find(result=>result.body.packet_hash===hash && result.body.header.request_id===packet.header.request_id);
    return { response: exact ?? (g.terminalNotice ? terminalResult(g.terminalNotice,packet,hash) : { pending: true }), binding: row.binding, expires: g.route.expires + 600000 };
  }
  protected expireRoute(r: Route, remaining: number): number {
    if (r.sibling7) return 0;
    if (!r.group) return super.expireRoute(r, remaining);
    if (r.terminal && this.now() < r.group.route.expires) return 0;
    const cost = 6 + 2 * r.group.entries.length;
    if (cost > remaining) return 0;
    const g = r.group;
    this.store.transaction(() => {
      this.store.delete(`adc:record:${r.ticket}`);
      this.store.delete(`adc7:record:${g.route.r7.ticket_id}`);
      this.store.delete(`adc7:result:${g.route.group_id}`);
      for (const e of g.entries) { this.store.delete(`adc7:packet:${g.route.group_id}:${e.packet_hash}`); this.store.delete(`adc7:refusal:${g.route.group_id}:${e.packet_hash}`); }
      r.terminal = true; this.save(r);
      const other = this.store.get<Route>(`adc7:route:${g.route.r7.ticket_id}`);
      if (other) { other.terminal = true; this.save(other); }
    });
    return cost;
  }
  sweep(): void {
    const clock = this.store.get<{ time: number; until: number }>("adc7:clock");
    if (clock && this.now() < clock.time) {
      // Logical access fails closed; cleanup may still erase rows whose expiry
      // was already witnessed before the clock moved backwards.
      for (const key of this.store.expired(clock.time, 256)) this.store.delete(key);
      return;
    }
    if (clock) this.store.put("adc7:clock", { ...clock, time: this.now() }, clock.until);
    super.sweep();
  }
  deleteBinding(binding: string): void {
    for (const r of this.routes()) if (r.group && r.binding === binding) {
      this.store.delete(`adc7:record:${r.group.route.r7.ticket_id}`); this.store.delete(`adc7:result:${r.group.route.group_id}`);
      for (const e of r.group.entries) { this.store.delete(`adc7:packet:${r.group.route.group_id}:${e.packet_hash}`); this.store.delete(`adc7:refusal:${r.group.route.group_id}:${e.packet_hash}`); }
    }
    super.deleteBinding(binding);
  }
}
