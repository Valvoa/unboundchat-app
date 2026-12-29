// SPDX-License-Identifier: MIT
import type { CloudBindingPlan } from "../grants/cloud-plan";
import { CloudBudget } from "../grants/cloud-budget";
import type { ServiceGrant } from "../grants/service-grant";
import type { AlertDevice, ServerAlerts } from "../server-alerts";
import type { DevicePrincipal, BootAllocationOwner } from "../mailbox/boot-grants";
import { tableExists } from "./schema";
import { operationDeploymentMode } from "../operation-control";
import { AddAutoBinding } from "../mailbox/add-auto-binding";
import { AddAutoRendezvous } from "../mailbox/add-auto";
import { autoEnabled, autoPacket } from "../mailbox/add-auto-wire";
import { AutoTicketTransport } from "../mailbox/add-auto-tickets";
import { AddCodeRendezvous, addCodeEnabled, addCodeObjectName, addressFreeCleanup, type AddCodePrincipal } from "../mailbox/add-code";
import { AddCodeQuotaError, type AddressHandoff, type AddressIds } from "../mailbox/add-code-quota";
import { deviceAddressKeys, preparedDeviceAddress, requestDeviceAddress, savedDeviceAddress, type DeviceAddress, type DeviceAddressKeys } from "../mailbox/add-code-address";
import { boundedBody as addCodeBody, decode as addCodeDecode, requireThat as addCodeRequire } from "../mailbox/wire";
import { HostedLedgerWitness } from "../mailbox/witness";
import { MailboxTransport } from "../mailbox/transport";
import { SqlMailboxStorage } from "../mailbox/storage";
import { checkProvisioning, type Provisioning } from "../mailbox/auth";
import { MailboxError, canonical, exact, uint } from "../mailbox/wire";
import type { MailboxPushTarget, WakeJob } from "../mailbox/mailbox";

interface MailboxPersonalityHost {
  ctx: DurableObjectState;
  env: Env;
  readonly erased: boolean;
  readonly tombstone: unknown;
  cloudPlan(): CloudBindingPlan;
  cloudBudget(): CloudBudget;
  cloudBudgetValue: CloudBudget | null;
  cloudStoredBytes(): number;
  configureServerAlerts(binding: string, device: AlertDevice, mutedUntil: number): Promise<void>;
  admitBootMailbox(binding: string, account: string | undefined, grant: ServiceGrant | null, principal?: DevicePrincipal): Promise<void>;
  serverAlerts(): ServerAlerts;
  scheduleMailboxAlarm(at: number | null): Promise<void>;
  deleteMailbox(): Promise<void>;
  sendMailboxWake(job: WakeJob): Promise<boolean | import("../push").PushDeliveryResult>;
}

/** Mailbox and add-code state; GatewayRelay retains the Durable Object RPC surface. */
export class MailboxPersonality {
  constructor(private readonly host: MailboxPersonalityHost) {}
  private get ctx(): DurableObjectState { return this.host.ctx; }
  private get env(): Env { return this.host.env; }

  addCodeStore(): AddAutoRendezvous {
    return new AddAutoRendezvous(new SqlMailboxStorage(this.ctx.storage.sql, work => this.ctx.storage.transactionSync(work)), Date.now,
      async binding => { await this.env.GATEWAY_RELAY.getByName(binding).addCodeWorkAvailable(); }, () => autoEnabled(this.env) && addCodeEnabled(this.env), async (group,binding,origin) => {
        const result = await this.env.GATEWAY_RELAY.getByName(binding).addAutoTerminalStatus(group,origin);
        if (!result.ok) throw new MailboxError(result.code,result.status);
      });
  }
  async addCodeWorkAvailable(): Promise<void> {
    if (operationDeploymentMode(this.env) !== "serving") return;
    this.mailbox().wakeAddCodeWork();
    this.mailbox().wakeAddAutoWork();
  }
  async addCodeSchedule(box: AddCodeRendezvous): Promise<void> {
    const times = [box.nextAlarm(), this.autoTicketsCache?.nextAlarm() ?? null].filter((n): n is number => n !== null);
    const at = times.length ? Math.min(...times) : null;
    if (at === null) await this.ctx.storage.deleteAlarm();
    else await this.ctx.storage.setAlarm(at);
  }
  addCodeScope(origin: string): void {
    addCodeRequire(this.env.GATEWAY_RELAY.idFromName(addCodeObjectName(origin)).equals(this.ctx.id), "forbidden", 403);
    if (this.ctx.storage.kv.get("add-code-origin") !== origin) this.ctx.storage.kv.put("add-code-origin", origin);
  }
  /** Keyed device-code address at this origin store, readied before any
   * charge. A fresh request knows its legacy label; an RPC or a saved socket
   * carries only what its caller saved. */
  private async addCodeAddress(box: AddCodeRendezvous, address: (keys: DeviceAddressKeys) => Promise<DeviceAddress | null>): Promise<{ ip: AddressIds; handoff?: AddressHandoff }> {
    const keys = deviceAddressKeys(this.env), resolved = await address(keys);
    return { ip: await preparedDeviceAddress(box, keys, resolved), handoff: resolved?.handoff };
  }
  private async addCodeSaved(box: AddCodeRendezvous, ip: AddressIds): Promise<AddressIds> {
    return (await this.addCodeAddress(box, keys => savedDeviceAddress(keys, ip))).ip;
  }
  /** A member principal with its address readied at this store. For an
   * `addressFreeCleanup` frame an unresolvable address refuses only the charge
   * the frame might make, so its first owned completion still succeeds. */
  private async addCodeMemberPrincipal(box: AddCodeRendezvous, frame: unknown, principal: AddCodePrincipal): Promise<AddCodePrincipal> {
    if (principal.ipRefused) return principal;
    try { return { ...principal, ip: await this.addCodeSaved(box, principal.ip) }; }
    catch (error) { if (!addressFreeCleanup(frame)) throw error; return { ...principal, ipRefused: true }; }
  }
  private addCodeRequest(box: AddCodeRendezvous, request: Request) {
    return this.addCodeAddress(box, keys => requestDeviceAddress(keys, request.headers.get("cf-connecting-ip")));
  }
  async addCodeReadAdmission(origin: string, ip: AddressIds) {
    if (!addCodeEnabled(this.env)) return { ok: false as const, code: "not_found", status: 404 };
    addCodeRequire(operationDeploymentMode(this.env) === "serving", "temporarily_unavailable", 503);
    this.addCodeScope(origin);
    try {
      const box = this.addCodeStore();
      await box.verification(await this.addCodeSaved(box, ip));
      return { ok: true as const };
    } catch (error) {
      return { ok: false as const, code: error instanceof MailboxError ? error.code : "temporarily_unavailable", status: error instanceof MailboxError ? error.status : 503 };
    } finally {
      // Verification has no route work. Retain any earlier alarm without a scan.
      const at = Date.now() + 60_000, old = await this.ctx.storage.getAlarm();
      if (old === null || old > at) await this.ctx.storage.setAlarm(at);
    }
  }
  async addCodeMember(frame: unknown, principal: AddCodePrincipal, origin: string) {
    if (!addCodeEnabled(this.env)) {
      const f = frame as { type?: string; ticket_id?: string; packet?: { header?: { ticket_id?: string } } };
      if (!["add_code_ticket_close", "add_code_ticket_poll", "add_code_ticket_result"].includes(f?.type ?? "") || !tableExists(this.ctx.storage.sql, "e2e_mailbox")) return { ok: false as const, code: "not_found", status: 404 };
      const store = new SqlMailboxStorage(this.ctx.storage.sql, work => this.ctx.storage.transactionSync(work));
      if (!store.get<{ group?: unknown }>(`adc:route:${f.ticket_id ?? f.packet?.header?.ticket_id}`)?.group) return { ok: false as const, code: "not_found", status: 404 };
    }
    addCodeRequire(operationDeploymentMode(this.env) === "serving", "temporarily_unavailable", 503);
    this.addCodeScope(origin);
    const box = this.addCodeStore();
    try { return { ok: true as const, value: await box.member(frame, await this.addCodeMemberPrincipal(box, frame, principal), origin) }; }
    catch (error) {
      return { ok: false as const, code: error instanceof MailboxError ? error.code : "temporarily_unavailable", status: error instanceof MailboxError ? error.status : 503,
        ...(error instanceof AddCodeQuotaError ? { quotaScope: error.quotaScope } : {}) };
    } finally {
      // Reservation/publication already scheduled expiry; cleanup only removes
      // work and must not turn every completed retry into an origin-wide scan.
      const type = frame && typeof frame === "object" ? Reflect.get(frame, "type") : undefined;
      if (type !== "add_code_delete" && type !== "add_code_ticket_close") await this.addCodeSchedule(box);
    }
  }
  async addCodePublic(request: Request, account?: string): Promise<Response> {
    const headers = { "cache-control": "no-store" };
    const url = new URL(request.url);
    if (!addCodeEnabled(this.env) && (url.pathname !== "/e2e/v6/add-code/ticket" || !tableExists(this.ctx.storage.sql, "e2e_mailbox"))) return Response.json({ error: "not_found" }, { status: 404, headers });
    this.addCodeScope(url.origin);
    const box = this.addCodeStore();
    try {
      addCodeRequire(operationDeploymentMode(this.env) === "serving", "temporarily_unavailable", 503);
      const parsed = await box.observed("ingress", async () => {
        addCodeRequire(url.protocol === "https:" && !url.search && request.method === "POST", "invalid_shape");
        const fetch = url.pathname === "/e2e/v6/add-code/fetch";
        addCodeRequire(fetch || url.pathname === "/e2e/v6/add-code/ticket", "not_found", 404);
        const { ip } = await this.addCodeRequest(box, request);
        const body = addCodeDecode(await addCodeBody(request, fetch ? 128 : 10 * 1024));
        return { fetch, body, ip };
      });
      const result = parsed.fetch ? await box.fetch(parsed.body, parsed.ip, account) : await box.ticket(parsed.body, url.origin, parsed.ip, addCodeEnabled(this.env));
      return Response.json(result, { headers });
    } catch (error) {
      return Response.json({ error: error instanceof MailboxError ? error.code : "temporarily_unavailable" }, { status: error instanceof MailboxError ? error.status : 503, headers });
    } finally { await this.addCodeSchedule(box); }
  }
  private autoTicketsCache?: AutoTicketTransport;
  autoTickets(): AutoTicketTransport {
    return this.autoTicketsCache ??= new AutoTicketTransport(() => this.addCodeStore(), {
      sockets: () => this.ctx.getWebSockets(), accept: socket => this.ctx.acceptWebSocket(socket),
      address: saved => this.addCodeSaved(this.addCodeStore(), saved),
      alarm: async at => { const old = await this.ctx.storage.getAlarm(); if (old === null || old > at) await this.ctx.storage.setAlarm(at); },
    });
  }
  async addAutoTerminalStatus(group: string, origin: string) {
    try {
      new AddAutoBinding(new SqlMailboxStorage(this.ctx.storage.sql,work=>this.ctx.storage.transactionSync(work))).terminalStatus(group,origin);
      return {ok:true as const};
    } catch(error) { return {ok:false as const,code:error instanceof MailboxError ? error.code : 'temporarily_unavailable',status:error instanceof MailboxError ? error.status : 503}; }
  }
  async addAutoReadAdmission(origin: string, ip: AddressIds) {
    this.addCodeScope(origin);
    try { const box = this.addCodeStore(); await box.verification(await this.addCodeSaved(box, ip)); return { ok: true as const }; }
    catch (error) { return { ok: false as const, code: error instanceof MailboxError ? error.code : "temporarily_unavailable", status: error instanceof MailboxError ? error.status : 503 }; }
    finally { await this.addCodeSchedule(this.addCodeStore()); }
  }
  async addAutoControl(origin: string, binding: string, lease: import("../mailbox/add-auto-control").AutoLease) {
    this.addCodeScope(origin);
    try { this.addCodeStore().control(binding, lease); return { ok: true as const }; }
    catch (error) { return { ok: false as const, code: error instanceof MailboxError ? error.code : "temporarily_unavailable", status: error instanceof MailboxError ? error.status : 503 }; }
    finally { await this.addCodeSchedule(this.addCodeStore()); }
  }
  async addAutoMember(frame: unknown, principal: AddCodePrincipal, origin: string) {
    const type = frame && typeof frame === "object" ? Reflect.get(frame, "type") : undefined;
    if ((type === "add_auto_group_register" || type === "add_auto_group_put") && !principal.auto && (!autoEnabled(this.env) || !addCodeEnabled(this.env))) {
      console.log(JSON.stringify({ code: "add_auto.publish.blocked", errorType: "MailboxError", errorCode: "not_found" }));
      return { ok: false as const, code: "not_found", status: 404 };
    }
    this.addCodeScope(origin);
    const box = this.addCodeStore();
    try {
      addCodeRequire(operationDeploymentMode(this.env) === "serving", "temporarily_unavailable", 503);
      const value = await box.member(frame, await this.addCodeMemberPrincipal(box, frame, principal), origin, autoEnabled(this.env) && addCodeEnabled(this.env)); this.autoTickets().deliver(); return { ok: true as const, value };
    } catch (error) { return { ok: false as const, code: error instanceof MailboxError ? error.code : "temporarily_unavailable", status: error instanceof MailboxError ? error.status : 503 }; }
    finally { await this.addCodeSchedule(box); }
  }
  async addAutoPublic(request: Request, account?: string): Promise<Response> {
    const headers = { "cache-control": "no-store" }, url = new URL(request.url);
    const fetch = url.pathname === "/e2e/v7/add-auto/fetch";
    if (!autoEnabled(this.env) && (fetch || !tableExists(this.ctx.storage.sql, "e2e_mailbox"))) {
      console.log(JSON.stringify({ code: "add_auto.ticket.blocked", errorType: "MailboxError", errorCode: "not_found" }));
      return Response.json({ error: "not_found" }, { status: 404, headers });
    }
    this.addCodeScope(url.origin); const box = this.addCodeStore();
    try {
      addCodeRequire(operationDeploymentMode(this.env) === "serving", "temporarily_unavailable", 503);
      addCodeRequire(url.protocol === "https:" && !url.search, "invalid_shape");
      const { ip, handoff } = await this.addCodeRequest(box, request);
      if (url.pathname === "/e2e/v7/add-auto/ticket/read") {
        addCodeRequire(request.method === "GET" && request.body === null && request.headers.get("upgrade")?.toLowerCase() === "websocket", "invalid_shape");
        return await this.autoTickets().upgrade(ip, handoff);
      }
      addCodeRequire(request.method === "POST", "invalid_shape");
      const terminal = url.pathname === "/e2e/v7/add-auto/ticket/terminal";
      const wait = url.pathname === "/e2e/v7/add-auto/ticket/wait" || terminal;
      addCodeRequire(fetch || wait || url.pathname === "/e2e/v7/add-auto/ticket", "not_found", 404);
      const body = addCodeDecode(await addCodeBody(request, fetch ? 128 : wait ? 11264 : 10240));
      let value: unknown;
      if (fetch) value = await box.fetchAuto(body, ip, account);
      else if (wait) {
        exact(body, ["packet", "wait_ms"]); autoPacket(body.packet, url.origin); uint(body.wait_ms); addCodeRequire(body.wait_ms <= 25000);
        value = await this.autoTickets().wait(body.packet, body.wait_ms, url.origin, ip, autoEnabled(this.env), request.signal, terminal);
      } else value = await box.ticketAuto(body, url.origin, ip, autoEnabled(this.env));
      return new Response(canonical(value), { headers: { ...headers, "content-type": "application/json" } });
    } catch (error) { return Response.json({ error: error instanceof MailboxError ? error.code : "temporarily_unavailable" }, { status: error instanceof MailboxError ? error.status : 503, headers }); }
    finally { await this.addCodeSchedule(box); }
  }
  async drainAddCodeCleanup(): Promise<void> {
    const pending = this.ctx.storage.kv.get<{ origin: string; binding: string }[]>("add-code-cleanup") ?? [];
    if (!pending.length) return;
    console.log(JSON.stringify({ code: "add_code.cleanup.started", count: pending.length }));
    try {
      for (const item of pending) await this.env.GATEWAY_RELAY.getByName(addCodeObjectName(item.origin)).addCodeDeleteBinding(item.origin, item.binding);
      this.ctx.storage.kv.delete("add-code-cleanup");
      console.log(JSON.stringify({ code: "add_code.cleanup.ok", count: pending.length }));
    } catch (error) {
      console.log(JSON.stringify({ code: "add_code.cleanup.failed", errorType: "Error", errorCode: "add_code_cleanup_pending" }));
      throw new MailboxError("temporarily_unavailable", 503);
    }
  }
  async addCodeDeleteBinding(origin: string, binding: string): Promise<void> {
    // Internal cleanup RPC deliberately remains available when dormant.
    this.addCodeScope(origin);
    const box = this.addCodeStore();
    await box.observed("cleanup", () => box.deleteBinding(binding));
    await this.addCodeSchedule(box);
  }
  private mailboxTransport: MailboxTransport | null = null;
  private ledgerWitness: HostedLedgerWitness | null = null;

  witness(): HostedLedgerWitness {
    return this.ledgerWitness ??= new HostedLedgerWitness(this.mailbox().box.storage,
      () => this.getBindingMode() === "e2e_v1" ? this.mailbox().box.currentList() : undefined,
      () => this.env.LEDGER_WITNESS_SIGNING_KEY);
  }

  getBindingMode(): "legacy" | "e2e_v1" {
    return this.ctx.storage.kv.get("gateway-binding-mode:v1") === "e2e_v1" ? "e2e_v1" : "legacy";
  }

  /** Trusted console/entitled provisioner only; there is no public mint route. */
  async initializeMailbox(input: Provisioning): Promise<void> {
    checkProvisioning(input, Date.now());
    if (this.getBindingMode() === "e2e_v1" || tableExists(this.ctx.storage.sql, "gateway_meta") || this.host.erased || this.host.tombstone) {
      throw new MailboxError("downgrade_refused", 409);
    }
    if (!await this.env.GATEWAY_DIRECTORY.getByName(input.binding).pinMailboxMode(input.binding)) {
      throw new MailboxError("downgrade_refused", 409);
    }
    if (this.getBindingMode() === "e2e_v1" || tableExists(this.ctx.storage.sql, "gateway_meta")) {
      throw new MailboxError("revision_conflict", 409);
    }
    this.ctx.storage.transactionSync(() => {
      this.mailbox().box.provision(input);
      this.ctx.storage.kv.put("gateway-binding-mode:v1", "e2e_v1");
    });
    await this.ctx.storage.setAlarm(Date.now() + 60000);
  }

  mailbox(): MailboxTransport {
    return this.mailboxTransport ??= new MailboxTransport(
      new SqlMailboxStorage(this.ctx.storage.sql, work => this.ctx.storage.transactionSync(work)),
      { plan: this.host.cloudPlan(), budget: () => this.host.cloudBudget(), accept: socket => this.ctx.acceptWebSocket(socket), sockets: () => this.ctx.getWebSockets(),
        configureAlerts: (binding, device, mutedUntil) => this.host.configureServerAlerts(binding, device, mutedUntil),
        admitBootBinding: (binding, account, grant, principal) => this.host.admitBootMailbox(binding, account, grant, principal),
        retireBootBinding: () => this.retireBootMailboxAllocation(),
        deletionReceipt: () => this.ctx.storage.kv.get<import("../mailbox/transport").MailboxDeletionReceipt>("mailbox-delete:v1"),
        deleteMailbox: receipt => this.deleteMailbox(receipt),
        alarm: at => this.host.scheduleMailboxAlarm(at), sendWake: job => this.host.sendMailboxWake(job) }, this.env);
  }

  setMailboxPushTarget(sessionId: string, target: MailboxPushTarget | null): void {
    if (this.getBindingMode() !== "e2e_v1") throw new MailboxError("downgrade_refused", 409);
    this.mailbox().box.setPushTarget(sessionId, target);
  }

  async deleteMailbox(accepted?: import("../mailbox/transport").MailboxDeletionReceipt): Promise<void> {
    if (this.getBindingMode() !== "e2e_v1") throw new MailboxError("downgrade_refused", 409);
    this.host.serverAlerts().clear();
    const allocation = this.ctx.storage.kv.get<BootAllocationOwner>("boot-allocation:v1");
    // The boot route may already have expired on an unselected mailbox.
    if (allocation) this.host.cloudBudgetValue ??= new CloudBudget(this.ctx.storage.kv, this.env, allocation.binding, allocation.principal ? `device:${allocation.principal.key}` : allocation.account!, () => this.host.cloudStoredBytes());
    // A restricted receipt retry must work after registry erasure even for a
    // trusted (non-boot) mailbox that never allocated a cloud budget.
    const receipt = accepted ?? this.ctx.storage.kv.get<import("../mailbox/transport").MailboxDeletionReceipt>("mailbox-delete:v1");
    if (receipt) this.host.cloudBudgetValue ??= new CloudBudget(this.ctx.storage.kv, this.env, receipt.binding, `device:${receipt.signKey}`, () => this.host.cloudStoredBytes());
    const budget = this.host.cloudBudget();
    const codeOrigins = this.mailbox().box.storage.scan<{ origin: string; binding: string }>("add-code-origin:", 8).map(row => row.value);
    if (codeOrigins.length) this.ctx.storage.kv.put("add-code-cleanup", codeOrigins);
    // Revoke authority synchronously before cross-object budget/slot awaits;
    // an intervening registration cannot change ownership after acceptance.
    this.ctx.storage.transactionSync(() => {
      if (accepted) this.ctx.storage.kv.put("mailbox-delete:v1", accepted);
      this.mailbox().box.deleteBinding();
    });
    if (codeOrigins.length) await this.ctx.storage.setAlarm(Date.now() + 1000);
    await this.drainAddCodeCleanup();
    this.witness().clear();
    await budget.release();
    this.ctx.storage.kv.delete("cloud:plan:v1");
    this.ctx.storage.kv.delete("cloud:alert-subject:v1");
    await this.retireBootMailboxAllocation();
    await this.mailbox().alarm();
  }

  /** Internal RPC and alarm share the same clock and owner-deletion path. */
  async reapIdleMailbox(): Promise<boolean> {
    if (this.getBindingMode() !== "e2e_v1" || operationDeploymentMode(this.env) !== "serving") return false;
    const box = this.mailbox().box;
    if (!box.idleDue()) { await this.host.scheduleMailboxAlarm(box.nextAlarm()); return false; }
    console.log(JSON.stringify({ code: "mailbox_idle_reap_started", count: 1 }));
    try { await this.host.deleteMailbox(); }
    catch (error) {
      console.log(JSON.stringify({ code: "mailbox_idle_reap_failed", errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: error instanceof MailboxError ? error.code : "temporarily_unavailable" }));
      throw error;
    }
    console.log(JSON.stringify({ code: "mailbox_idle_reaped", count: 1 }));
    return true;
  }

  recordBootAllocation(owner: BootAllocationOwner): void {
    const store = this.mailbox().box.storage;
    const route = store.get<BootAllocationOwner & { setup: { binding: string } }>("boot:route");
    const old = this.ctx.storage.kv.get<BootAllocationOwner>("boot-allocation:v1") ?? (route && { account: route.account, principal: route.principal, binding: route.setup.binding });
    if (old && (old.binding !== owner.binding || old.account !== owner.account || old.principal?.key !== owner.principal?.key)) throw new MailboxError("pair_used");
    // KV survives the mailbox's bounded deletion sweep and boot-route expiry.
    if (!this.ctx.storage.kv.get("boot-allocation:v1")) this.ctx.storage.kv.put("boot-allocation:v1", owner);
  }

  async retireBootMailboxAllocation(): Promise<void> {
    this.mailbox().box.retireExpiredBoot();
    const store = this.mailbox().box.storage;
    const route = store.get<BootAllocationOwner & { setup: { binding: string }; cancelled?: boolean }>("boot:route");
    const saved = this.ctx.storage.kv.get<BootAllocationOwner & { retired?: boolean; retiring?: boolean }>("boot-allocation:v1");
    if (saved?.retired || !saved?.retiring && !store.get("deleted") && !route?.cancelled) return;
    const owner = saved ?? (route && { account: route.account, principal: route.principal, binding: route.setup.binding });
    if (!owner) return; // Trusted provisioned mailboxes have no boot allocation.
    this.ctx.storage.kv.put("boot-allocation:v1", { ...owner, retiring: true });
    // A crash or ambiguous cross-DO response must leave a durable retry before
    // the boot route is swept. Repeating retire cannot return a second slot.
    try {
      await this.host.scheduleMailboxAlarm(Date.now() + 1000);
      const allocation = { binding: owner.binding, ...owner.principal ? { principal: owner.principal } : { account: owner.account } };
      const issuer = this.env.ABUSE_GUARD.getByName(owner.principal ? `boot-device:${owner.principal.key}` : `boot-account:${owner.account}`);
      const result = await issuer.retireBootAllocation(allocation);
      if (!result.ok) throw new MailboxError(result.code, result.status);
      this.ctx.storage.kv.put("boot-allocation:v1", { ...owner, retired: true });
    } catch (error) {
      console.log(JSON.stringify({ code: "boot_allocation_retire_failed", errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: error instanceof MailboxError ? error.code : "temporarily_unavailable" }));
      throw new MailboxError("temporarily_unavailable", 503);
    }
  }

}
