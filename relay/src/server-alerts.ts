// SPDX-License-Identifier: MIT
import type { PushDeliveryResult } from "./push";

const MINUTE = 60_000;
const DAY = 24 * 60 * MINUTE;
export const ALERT_STATE_KEY = "server-alerts:v1";
export const ALERT_HEALTH_OWNER = "server-alert-health:v1";
export type ServerAlertCode = "server_offline" | "server_recovered" | "server_outage_summary";
export interface ServerAlertPayload { binding: string; event: ServerAlertCode; time: number }
export interface AlertDevice { id: string; alertEntitled: boolean; quietTimeZone?: string }
interface AlertBinding { id: string }
/** This is the target's opt-in flag. The host also checks its verified plan. */
export function isAlertEntitled(_binding: AlertBinding, device: AlertDevice): boolean {
  return device.alertEntitled === true;
}
export function validServerAlert(value: ServerAlertPayload): boolean {
  return Object.keys(value).sort().join(",") === "binding,event,time" &&
    /^gw-[A-Za-z0-9_-]{1,80}$/.test(value.binding) &&
    ["server_offline", "server_recovered", "server_outage_summary"].includes(value.event) &&
    Number.isSafeInteger(value.time) && value.time >= 0;
}
interface AlertStore {
  get<T>(key: string): T | undefined;
  put(key: string, value: unknown): void;
  delete(key: string): void;
}
interface Target extends AlertDevice {
  reported: boolean; quietIncident: boolean; done: boolean;
  job?: { payload: ServerAlertPayload; due: number; expires: number; attempted: boolean };
}
interface State {
  binding: string; targets: Target[]; next: number; checked: number;
  online: boolean; healthOffline?: boolean; misses: number; offline: number | null; stable: number | null;
  incident: number | null; counted: boolean; alerted: number[]; mutedUntil: number;
}
export interface AlertHost {
  connected(): boolean;
  available(device: string): boolean;
  /** True only when encrypted membership permanently excludes this identity. */
  retired(id: string): boolean;
  healthy(binding: string, newDisconnect: boolean): Promise<boolean>;
  send(device: string, payload: ServerAlertPayload, current: () => boolean): Promise<PushDeliveryResult>;
}
function log(outcome: string, fields: Record<string, number | string | boolean> = {}): void {
  console.log(JSON.stringify({ code: `server_alert.${outcome}`, ...fields }));
}
/** IANA zones preserve quiet hours across travel settings and DST transitions. */
export function isAlertQuiet(zone: string | undefined, now: number): boolean {
  if (!zone) return false;
  try {
    const hour = Number(new Intl.DateTimeFormat("en", { timeZone: zone, hour: "numeric", hourCycle: "h23" }).format(now));
    return hour >= 22 || hour < 8;
  } catch (error) {
    // Intl embeds the supplied zone in its exception message.
    log("blocked", { errorType: "RangeError", errorCode: "alert_timezone_invalid" });
    throw new Error("invalid_alert_configuration");
  }
}
/** One bounded record per binding. No chat queue or chat budget is consulted. */
export class ServerAlerts {
  constructor(private readonly store: AlertStore, private readonly host: AlertHost, private readonly now: () => number = Date.now) {}
  configure(binding: string, device: AlertDevice, mutedUntil = 0): void {
    if (!/^gw-[A-Za-z0-9_-]{1,80}$/.test(binding) || !/^[A-Za-z0-9_-]{1,200}$/.test(device.id) ||
        typeof device.alertEntitled !== "boolean" || !Number.isSafeInteger(mutedUntil) || mutedUntil < 0 || mutedUntil > this.now() + DAY) throw Error("alert_config_invalid");
    isAlertQuiet(device.quietTimeZone, this.now());
    const state = this.store.get<State>(ALERT_STATE_KEY) ?? {
      binding, targets: [], next: this.now() + MINUTE, checked: this.now(), online: this.host.connected(), misses: 0,
      offline: null, stable: null, incident: null, counted: false, alerted: [], mutedUntil: 0,
    };
    if (state.binding !== binding) throw Error("alert_binding_mismatch");
    const old = state.targets.find(t => t.id === device.id);
    if (!old && state.targets.length >= 32) {
      // A terminal done marker prevents replay for the same identity. Permanent
      // retirement makes that identity unreachable, while any job or open incident
      // evidence still protects its slot.
      state.targets = state.targets.filter(t =>
        t.job || t.reported || t.quietIncident || !this.host.retired(t.id));
      if (state.targets.length >= 32) throw Error("alert_target_limit");
    }
    const target: Target = { ...device, reported: old?.reported ?? false, quietIncident: old?.quietIncident ?? false, done: old?.done ?? false };
    // Configuration refreshes must retain retry floors and pre-I/O evidence.
    // Opt-out still invalidates dispatch admission immediately.
    if (device.alertEntitled && old?.job) target.job = old.job;
    if (old) state.targets[state.targets.indexOf(old)] = target; else state.targets.push(target);
    state.mutedUntil = mutedUntil;
    this.store.put(ALERT_STATE_KEY, state);
    log("configured", { enabled: device.alertEntitled, quiet: !!device.quietTimeZone, muted: mutedUntil > this.now() });
  }
  nextAlarm(): number | null { return this.store.get<State>(ALERT_STATE_KEY)?.next ?? null; }
  clear(): void { this.store.delete(ALERT_STATE_KEY); log("cancelled"); }
  /** Called only for an authenticated agent socket, never a phone socket. */
  connection(online: boolean): void {
    const state = this.store.get<State>(ALERT_STATE_KEY);
    if (!state) return;
    this.observe(state, online, this.now());
    this.store.put(ALERT_STATE_KEY, state);
  }
  private observe(state: State, online: boolean, now: number): void {
    if (online) {
      state.healthOffline = false; state.misses = 0;
      if (!state.online || state.stable === null) state.stable = now;
      state.online = true;
      if (state.offline !== null) {
        state.offline = null;
        for (const target of state.targets) if (target.job?.payload.event === "server_offline" && !target.job.attempted) delete target.job;
        log("reconnected");
      }
    } else {
      state.online = false; state.stable = null;
      if (state.offline === null) {
        state.offline = now;
        if (state.incident === null) {
          state.incident = now; state.counted = false;
          for (const t of state.targets) { t.reported = false; t.done = false; delete t.job; }
        }
        for (const target of state.targets) if (target.job?.payload.event === "server_recovered" && !target.job.attempted) delete target.job;
        log("disconnected");
      }
    }
  }
  async alarm(): Promise<void> {
    let state = this.store.get<State>(ALERT_STATE_KEY);
    if (!state || state.next > this.now()) return;
    const now = this.now();
    // An alarm cannot resume an earlier send. Its persisted pre-I/O marker
    // means delivery is uncertain, just like an unknown provider settlement.
    // Terminalize it without retrying so recovery can close this incident.
    for (const target of state.targets) if (target.job?.attempted) {
      log("timedOut", { errorType: "PushDelivery", errorCode: "alert_send_unknown", outcome: "abandoned", event: target.job.payload.event });
      target.done = true; target.quietIncident = false; delete target.job;
    }
    // A missing relay alarm is unknown transport history. Start fresh after a
    // relay sleep instead of turning its downtime into many server incidents.
    const gap = now - state.checked > 2 * MINUTE;
    state.checked = now; state.next = now + MINUTE;
    const connected = this.host.connected();
    if (connected) this.observe(state, true, now);
    else if (++state.misses >= 3) this.observe(state, false, now);
    const newDisconnect = state.offline !== null && state.healthOffline !== true;
    state.healthOffline = state.offline !== null;
    this.store.put(ALERT_STATE_KEY, state);
    let healthy: boolean;
    try { healthy = await this.host.healthy(state.binding, newDisconnect); }
    catch (error) {
      log("degraded", { errorType: "Error", errorCode: "alert_health_unavailable" });
      const latest = this.store.get<State>(ALERT_STATE_KEY);
      if (latest) {
        latest.healthOffline = false;
        if (latest.offline !== null) latest.offline = now;
        for (const target of latest.targets) delete target.job;
        this.store.put(ALERT_STATE_KEY, latest);
      }
      return;
    }
    state = this.store.get<State>(ALERT_STATE_KEY);
    if (!state) return;
    if (!healthy || gap || state.mutedUntil > now) {
      for (const target of state.targets) { delete target.job; target.quietIncident = false; }
      // Restart the delay after a broad relay fault; never replay stale alarms.
      if (state.offline !== null) state.offline = now;
      this.store.put(ALERT_STATE_KEY, state);
      log("blocked", { errorCode: gap ? "alert_relay_gap" : !healthy ? "alert_relay_outage" : "alert_maintenance" });
      return;
    }
    state.alerted = state.alerted.filter(at => at > now - DAY);
    const offlineDue = state.offline !== null && now - state.offline >= 5 * MINUTE;
    const recoveryDue = state.online && state.stable !== null && now - state.stable >= 2 * MINUTE;
    for (const target of state.targets) {
      if (!isAlertEntitled({ id: state.binding }, target) || !this.host.available(target.id)) {
        delete target.job; target.reported = false; target.quietIncident = false;
        log("blocked", { errorCode: "alert_target_ineligible" }); continue;
      }
      if (isAlertQuiet(target.quietTimeZone, now)) {
        log("blocked", { errorCode: "alert_quiet_hours" });
        if (!target.done && (offlineDue || recoveryDue && target.reported)) target.quietIncident = true;
        // A retry that lands in quiet hours must also wait until morning.
        continue;
      }
      let event: ServerAlertCode | undefined;
      if (offlineDue && !target.reported && !target.done) event = "server_offline";
      else if (recoveryDue && target.quietIncident) event = "server_outage_summary";
      else if (recoveryDue && target.reported && !target.done) event = "server_recovered";
      if (!event || target.job) continue;
      if (!state.counted) {
        if (state.alerted.length >= 4) { log("blocked", { errorCode: "alert_incident_cap" }); continue; }
        state.alerted.push(now); state.counted = true;
      }
      target.job = { payload: { binding: state.binding, event, time: now }, due: now, expires: now + DAY, attempted: false };
      log("scheduled", { event });
    }
    this.store.put(ALERT_STATE_KEY, state);
    // At most one send per target per minute. Chat provider floors are separate.
    for (const device of state.targets.map(t => t.id)) await this.deliver(device, now);
    state = this.store.get<State>(ALERT_STATE_KEY);
    if (state && recoveryDue && state.targets.every(t => !t.reported && !t.job && !t.quietIncident || t.done)) {
      state.incident = null; state.counted = false;
      this.store.put(ALERT_STATE_KEY, state);
    }
  }
  private async deliver(device: string, now: number): Promise<void> {
    const state = this.store.get<State>(ALERT_STATE_KEY), target = state?.targets.find(t => t.id === device), job = target?.job;
    if (!state || !target || !job || job.due > now || isAlertQuiet(target.quietTimeZone, now)) return;
    if (job.expires <= now) { delete target.job; this.store.put(ALERT_STATE_KEY, state); log("timedOut", { errorCode: "alert_expired" }); return; }
    if (job.attempted) return;
    // Persist before I/O. A crash/unknown send cannot produce duplicate alerts.
    job.attempted = true; this.store.put(ALERT_STATE_KEY, state);
    const current = () => {
      const s = this.store.get<State>(ALERT_STATE_KEY), t = s?.targets.find(t => t.id === device);
      return !!s && !!t && JSON.stringify(t.job) === JSON.stringify(job) &&
        isAlertEntitled({ id: s.binding }, t) && this.host.available(device) &&
        !isAlertQuiet(t.quietTimeZone, this.now()) &&
        (job.payload.event !== "server_offline" || s.offline !== null) &&
        (job.payload.event === "server_offline" || s.online);
    };
    let result: PushDeliveryResult;
    log("started", { event: job.payload.event });
    try { result = await this.host.send(device, job.payload, current); }
    catch (error) {
      log("failed", { errorType: "Error", errorCode: "alert_send_unknown" });
      result = { outcome: "transient", messageDispatched: true, ioSettlement: "unknown" };
    }
    const latest = this.store.get<State>(ALERT_STATE_KEY), t = latest?.targets.find(t => t.id === device);
    if (!latest || !t || JSON.stringify(t.job) !== JSON.stringify(job)) return;
    if (result.outcome === "success") {
      delete t.job; t.quietIncident = false;
      if (job.payload.event === "server_offline") t.reported = true;
      else { t.reported = false; t.done = true; }
      log("ok", { event: job.payload.event });
    } else if (result.messageDispatched === false && result.ioSettlement !== "unknown") {
      job.attempted = false;
      job.due = Math.max(now + (result.outcome === "configuration" ? 15 * MINUTE : MINUTE), result.outcome === "transient" ? result.providerNotBefore ?? 0 : 0);
      t.job = job;
      log("degraded", { errorType: "PushDelivery", errorCode: "alert_send_retry", outcome: result.outcome });
    } else {
      t.done = true; t.quietIncident = false; delete t.job;
      log("timedOut", { errorType: "PushDelivery", errorCode: "alert_send_unknown", outcome: result.outcome });
    }
    this.store.put(ALERT_STATE_KEY, latest);
  }
}
/** A bounded, content-free storm detector in an existing directory DO. */
export class ServerAlertHealth {
  constructor(private readonly store: AlertStore, private readonly now: () => number = Date.now) {}
  observe(binding: string, newDisconnect: boolean): boolean {
    if (!/^gw-[A-Za-z0-9_-]{1,80}$/.test(binding)) throw Error("alert_binding_invalid");
    const now = this.now();
    const state = this.store.get<{ drops: { binding: string; at: number }[]; until: number }>("alert-health:v1") ?? { drops: [], until: 0 };
    state.drops = state.drops.filter(d => d.at > now - MINUTE);
    if (newDisconnect && !state.drops.some(d => d.binding === binding)) {
      state.drops.push({ binding, at: now });
      if (state.drops.length >= 5) { state.until = now + 10 * MINUTE; log("blocked", { errorCode: "alert_relay_storm" }); }
    }
    state.drops = state.drops.slice(-5);
    this.store.put("alert-health:v1", state);
    return state.until <= now;
  }
}
