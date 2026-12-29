// SPDX-License-Identifier: MIT
import { sign, type KeyObject } from "node:crypto";
import { open, rm } from "node:fs/promises";
import { constants } from "node:fs";
import { join } from "node:path";
import { atomicJson, OpsError, privateDirectory, requireOps, safePath, token, type OpsLog } from "./common";

export interface AgentObservation {
  /** Must come from process/platform evidence. A lost socket alone proves no failure. */
  process: "running" | "suspended" | "failed";
  maintenance: "none" | "planned" | "active";
}
export interface HeartbeatPayload {
  bindingId: string;
  sequence: number;
  connectorVersion: string;
  agentState: "up" | "asleep" | "maintenance" | "agent_failed";
  maintenance: AgentObservation["maintenance"];
}
export interface SignedHeartbeat { payload: HeartbeatPayload; signature: string }
export interface HeartbeatSink { send(value: SignedHeartbeat): Promise<void> }
/** Must reserve and persist a sequence before returning; never reuse after failed sends. */
export interface HeartbeatSequence { next(): Promise<number> }
export function agentState(value: AgentObservation): HeartbeatPayload["agentState"] {
  requireOps(["running", "suspended", "failed"].includes(value.process) && ["none", "planned", "active"].includes(value.maintenance), "health_unknown");
  if (value.process === "failed") return "agent_failed";
  if (value.maintenance !== "none") return "maintenance";
  return value.process === "suspended" ? "asleep" : "up";
}
/** Rebuild the wire object. Never spread observations or a status response into telemetry. */
function allowed(p: HeartbeatPayload): HeartbeatPayload {
  requireOps(token(p.bindingId) && token(p.connectorVersion) && Number.isSafeInteger(p.sequence) && p.sequence > 0 &&
    ["up", "asleep", "maintenance", "agent_failed"].includes(p.agentState) && ["none", "planned", "active"].includes(p.maintenance), "heartbeat_invalid");
  return { bindingId: p.bindingId, sequence: p.sequence, connectorVersion: p.connectorVersion, agentState: p.agentState, maintenance: p.maintenance };
}
export function heartbeatBytes(p: HeartbeatPayload): Buffer {
  return Buffer.from("unbound-heartbeat-v1\n" + JSON.stringify(allowed(p)));
}
export class FileHeartbeatSequence implements HeartbeatSequence {
  private pending: Promise<unknown> = Promise.resolve();
  constructor(private readonly directory: string) {}
  next(): Promise<number> {
    const work = this.pending.then(async () => {
      const root = await privateDirectory(this.directory), path = join(root, "sequence.json");
      const lockPath = join(root, "sequence.lock");
      const lock = await open(lockPath, constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | constants.O_NOFOLLOW, 0o600);
      try {
        let previous = 0;
        try {
          await safePath(path);
          const file = await open(path, constants.O_RDONLY | constants.O_NOFOLLOW);
          try { previous = JSON.parse(await file.readFile("utf8")) as number; } finally { await file.close(); }
        } catch (error) { if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw new OpsError("heartbeat_sequence_invalid"); }
        requireOps(Number.isSafeInteger(previous) && previous >= 0 && previous < Number.MAX_SAFE_INTEGER, "heartbeat_sequence_invalid");
        await atomicJson(path, previous + 1); return previous + 1;
      } finally { await lock.close(); await rm(lockPath); }
    });
    this.pending = work.catch(() => undefined); // The returned work still rejects to the caller.
    return work;
  }
}
export class FileHeartbeatSink implements HeartbeatSink {
  constructor(private readonly directory: string) {}
  async send(value: SignedHeartbeat): Promise<void> {
    const root = await privateDirectory(this.directory);
    requireOps(/^[A-Za-z0-9_-]{86}$/.test(value.signature), "heartbeat_invalid");
    await atomicJson(join(root, "heartbeat.json"), { payload: allowed(value.payload), signature: value.signature });
  }
}
export class Heartbeat {
  static readonly intervalMs = 60000;
  private pending: Promise<void> = Promise.resolve();
  private cancelTimer: (() => void) | undefined;
  constructor(private readonly options: {
    bindingId: string; connectorVersion: string; privateKey: KeyObject;
    sequence: HeartbeatSequence; sink: HeartbeatSink; observe: () => AgentObservation | Promise<AgentObservation>;
    log?: OpsLog;
    /** Injectable local clock for tests. The interval itself is fixed. */
    schedule?: (tick: () => void, intervalMs: number) => () => void;
  }) { requireOps(options.privateKey.asymmetricKeyType === "ed25519", "heartbeat_key_invalid"); }
  tick(): Promise<void> {
    const work = this.pending.then(async () => {
      try {
        const observation = await this.options.observe();
        const payload = allowed({ bindingId: this.options.bindingId, connectorVersion: this.options.connectorVersion,
          sequence: await this.options.sequence.next(), agentState: agentState(observation), maintenance: observation.maintenance });
        await this.options.sink.send({ payload, signature: sign(null, heartbeatBytes(payload), this.options.privateKey).toString("base64url") });
        this.options.log?.("heartbeat.ok");
      } catch { this.options.log?.("heartbeat.failed"); throw new OpsError("heartbeat_failed"); }
    });
    this.pending = work.catch(() => undefined); // tick() retains the visible rejection.
    return work;
  }
  start(): void {
    requireOps(!this.cancelTimer, "heartbeat_already_started");
    const schedule = this.options.schedule ?? ((tick: () => void, interval: number) => {
      const timer = setInterval(tick, interval); timer.unref(); return () => clearInterval(timer);
    });
    this.cancelTimer = schedule(() => {
      // Do not queue more work when the sink is slow. A missing beat means unknown.
      if (this.inFlight) return;
      this.inFlight = true;
      // tick reports the error. Both branches release the clock's in-flight fence.
      void this.tick().then(() => { this.inFlight = false; }, () => { this.inFlight = false; });
    }, Heartbeat.intervalMs);
  }
  private inFlight = false;
  async stop(): Promise<void> { this.cancelTimer?.(); this.cancelTimer = undefined; await this.pending; }
}
