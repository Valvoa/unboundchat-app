// SPDX-License-Identifier: MIT
import { isGatewayId, isUuid } from "./operation-protocol";

/** Schema 16's only alarm KV entry. JSON, not structured-clone size, is the contract. */
export const ALARM_EVIDENCE_KEY = "gateway-alarm-evidence:v1";
const ALARM_CREATION_MARKER = "first-gateway-meta-insert:v16";
const ALARM_MAX_BYTES = 4096;
export const ALARM_LATE_MS = 30_000;
export const ALARM_RUNNING_MS = 60_000;
export const ALARM_RECONCILE_LIMIT = 8;
const ALARM_MAX_ROWS = 1_000_000;
export const ALARM_FAMILIES = [
  "messages", "inbound_queue", "app_events", "user_submissions", "app_prompts",
  "app_prompt_answers", "app_control_actions", "outbound_requests",
  "push_dispatches", "push_deliveries", "devices", "pushAttempt",
  "promptSnapshot", "mediaAck", "mediaExpiry", "mediaCeiling",
  "mediaFence", "mediaDelete", "serverAlerts",
] as const;
export type AlarmFamily = typeof ALARM_FAMILIES[number];
export interface AlarmIdentity {
  accountId: string; accountGeneration: string; gatewayId: string; gatewayGeneration: string;
}
interface AlarmComponent { due: number | null; count: number; generation: number }
export type AlarmPlan = Record<AlarmFamily, AlarmComponent>;
export interface AlarmClaim {
  revision: number; source: AlarmFamily; generation: number; due: number;
  count: number; startedAt: number;
}
export interface AlarmFailure {
  kind: "LATE" | "CALLBACK" | "SET" | "DELETE" | "READBACK";
  source: AlarmFamily | null; generation: number; due: number | null;
  count: number; at: number; absentAt: number | null; clearedAt: number | null;
}
export interface AlarmEvidence {
  version: 1; identity: AlarmIdentity; coverage: "COMPLETE" | "INCOMPLETE";
  qualification: typeof ALARM_CREATION_MARKER | null; startedAt: number;
  revision: number; updatedAt: number; terminal: boolean; plan: AlarmPlan;
  logicalDueAt: number | null; pendingRows: number;
  application: "PENDING" | "APPLIED" | "UNKNOWN";
  physicalDueAt: number | null; appliedRevision: number | null; appliedAt: number | null;
  running: AlarmClaim | null; uncertainty: "NONE" | "UNATTRIBUTED" | "ORPHAN" | "EXHAUSTED" | "PHYSICAL";
  failure: AlarmFailure | null;
}
export type AlarmProjection = Omit<AlarmEvidence, "identity">;
const keys = (value: unknown, expected: readonly string[]): value is Record<string, unknown> =>
  value !== null && typeof value === "object" && !Array.isArray(value) &&
  Reflect.ownKeys(value).length === expected.length &&
  expected.every((key) => Object.prototype.hasOwnProperty.call(value, key));
const integer = (v: unknown): v is number => Number.isSafeInteger(v) && (v as number) >= 0;
const nullableTime = (v: unknown): v is number | null => v === null || integer(v);
function sameAlarmIdentity(a: AlarmIdentity, b: AlarmIdentity): boolean {
  return a.accountId === b.accountId && a.accountGeneration === b.accountGeneration &&
    a.gatewayId === b.gatewayId && a.gatewayGeneration === b.gatewayGeneration;
}
export function nextAlarmRevision(value: number): number {
  if (!integer(value) || value === Number.MAX_SAFE_INTEGER) throw new Error("alarm_evidence_invalid");
  return value + 1;
}
export function emptyAlarmPlan(): AlarmPlan {
  return Object.fromEntries(ALARM_FAMILIES.map((key) => [key,
    { due: null, count: 0, generation: 0 }])) as AlarmPlan;
}
export function alarmMinimum(plan: AlarmPlan): AlarmFamily | null {
  let source: AlarmFamily | null = null;
  for (const key of ALARM_FAMILIES) {
    const due = plan[key].due;
    if (due !== null && (source === null || due < plan[source].due!)) source = key;
  }
  return source;
}
/** Explicit construction defines canonical order at every depth. */
function canonical(value: AlarmEvidence): AlarmEvidence {
  const i = value.identity;
  const r = value.running, f = value.failure;
  return {
    version: value.version,
    identity: { accountId: i.accountId, accountGeneration: i.accountGeneration,
      gatewayId: i.gatewayId, gatewayGeneration: i.gatewayGeneration },
    coverage: value.coverage, qualification: value.qualification, startedAt: value.startedAt,
    revision: value.revision, updatedAt: value.updatedAt, terminal: value.terminal,
    plan: Object.fromEntries(ALARM_FAMILIES.map((key) => [key, {
      due: value.plan[key].due, count: value.plan[key].count, generation: value.plan[key].generation,
    }])) as AlarmPlan,
    logicalDueAt: value.logicalDueAt, pendingRows: value.pendingRows,
    application: value.application, physicalDueAt: value.physicalDueAt,
    appliedRevision: value.appliedRevision, appliedAt: value.appliedAt,
    running: r === null ? null : { revision: r.revision, source: r.source,
      generation: r.generation, due: r.due, count: r.count, startedAt: r.startedAt },
    uncertainty: value.uncertainty,
    failure: f === null ? null : { kind: f.kind, source: f.source, generation: f.generation,
      due: f.due, count: f.count, at: f.at, absentAt: f.absentAt, clearedAt: f.clearedAt },
  };
}
function validShape(v: unknown): v is AlarmEvidence {
  if (!keys(v, ["version", "identity", "coverage", "qualification", "startedAt", "revision",
    "updatedAt", "terminal", "plan", "logicalDueAt", "pendingRows", "application", "physicalDueAt",
    "appliedRevision", "appliedAt", "running", "uncertainty", "failure"]) ||
    v.version !== 1 || !keys(v.identity, ["accountId", "accountGeneration", "gatewayId", "gatewayGeneration"]) ||
    !isUuid(v.identity.accountId) || !isUuid(v.identity.accountGeneration) ||
    !isUuid(v.identity.gatewayGeneration) || typeof v.identity.gatewayId !== "string" ||
    !isGatewayId(v.identity.gatewayId) ||
    !["COMPLETE", "INCOMPLETE"].includes(v.coverage as string) ||
    v.qualification !== (v.coverage === "COMPLETE" ? ALARM_CREATION_MARKER : null) ||
    !integer(v.startedAt) || !integer(v.updatedAt) || v.updatedAt < v.startedAt ||
    !integer(v.revision) || v.revision < 1 || typeof v.terminal !== "boolean" ||
    !keys(v.plan, ALARM_FAMILIES) || !nullableTime(v.logicalDueAt) ||
    !integer(v.pendingRows) || v.pendingRows > ALARM_MAX_ROWS ||
    !["PENDING", "APPLIED", "UNKNOWN"].includes(v.application as string) ||
    !nullableTime(v.physicalDueAt) || !nullableTime(v.appliedRevision) || !nullableTime(v.appliedAt) ||
    !["NONE", "UNATTRIBUTED", "ORPHAN", "EXHAUSTED", "PHYSICAL"].includes(v.uncertainty as string)) return false;
  let count = 0;
  for (const key of ALARM_FAMILIES) {
    const c = v.plan[key];
    if (!keys(c, ["due", "count", "generation"]) || !nullableTime(c.due) ||
      !integer(c.count) || c.count > ALARM_MAX_ROWS || !integer(c.generation) ||
      c.generation > v.revision || (c.due === null ? c.count !== 0 : c.count < 1 || c.generation < 1)) return false;
    count += c.count;
  }
  const plan = v.plan as AlarmPlan, source = alarmMinimum(plan);
  if (count !== v.pendingRows || v.logicalDueAt !== (source === null ? null : plan[source].due) ||
    (v.terminal && count !== 0) ||
    (v.physicalDueAt !== null && (v.logicalDueAt === null || v.physicalDueAt < v.logicalDueAt)) ||
    ((v.appliedRevision === null) !== (v.appliedAt === null)) ||
    (v.appliedRevision !== null && (v.appliedRevision < 1 || v.appliedRevision > v.revision ||
      v.appliedAt! < v.startedAt || v.appliedAt! > v.updatedAt)) ||
    (v.application === "APPLIED" && (v.appliedRevision !== v.revision ||
      (v.logicalDueAt === null) !== (v.physicalDueAt === null)))) return false;
  if (v.running !== null) {
    const r = v.running;
    if (!keys(r, ["revision", "source", "generation", "due", "count", "startedAt"]) ||
      !integer(r.revision) || r.revision < 1 || r.revision > v.revision ||
      !ALARM_FAMILIES.includes(r.source as AlarmFamily) || !integer(r.generation) ||
      r.generation < 1 || r.generation > r.revision || !integer(r.due) ||
      !integer(r.count) || r.count < 1 || r.count > ALARM_MAX_ROWS || !integer(r.startedAt) ||
      r.startedAt < r.due || r.startedAt < v.startedAt || r.startedAt > v.updatedAt || v.terminal) return false;
  }
  if (v.failure !== null) {
    const f = v.failure;
    if (!keys(f, ["kind", "source", "generation", "due", "count", "at", "absentAt", "clearedAt"]) ||
      !["LATE", "CALLBACK", "SET", "DELETE", "READBACK"].includes(f.kind as string) ||
      !integer(f.generation) || f.generation > v.revision || !nullableTime(f.due) ||
      !integer(f.count) || f.count > ALARM_MAX_ROWS || !integer(f.at) ||
      f.at < v.startedAt || f.at > v.updatedAt || !nullableTime(f.absentAt) || !nullableTime(f.clearedAt) ||
      (f.source === null ? f.due !== null || f.generation !== 0 || f.count !== 0 :
        !ALARM_FAMILIES.includes(f.source as AlarmFamily) || f.due === null || f.generation < 1 || f.count < 1) ||
      ((f.kind === "LATE" || f.kind === "CALLBACK") && f.source === null) ||
      (f.kind === "LATE" && f.at - f.due! <= ALARM_LATE_MS) ||
      (f.absentAt !== null && (f.absentAt < f.at || f.absentAt > v.updatedAt)) ||
      (f.clearedAt !== null && (f.absentAt === null || f.clearedAt < f.absentAt || f.clearedAt > v.updatedAt))) return false;
  }
  return true;
}
/** Shared byte gate is tested at 4096/4097 independently of the stricter shape. */
export function assertAlarmEvidenceBytes(json: string): void {
  if (new TextEncoder().encode(json).byteLength > ALARM_MAX_BYTES) throw new Error("alarm_evidence_invalid");
}
export function encodeAlarmEvidence(value: AlarmEvidence): string {
  if (!validShape(value)) throw new Error("alarm_evidence_invalid");
  const json = JSON.stringify(canonical(value));
  assertAlarmEvidenceBytes(json);
  return json;
}
export function readAlarmEvidence(raw: unknown, identity?: AlarmIdentity): AlarmEvidence | null {
  if (typeof raw !== "string" || new TextEncoder().encode(raw).byteLength > ALARM_MAX_BYTES) return null;
  try {
    const value = JSON.parse(raw);
    // Accept old canonical plans with an empty alert obligation on upgrade.
    const legacy = value?.plan && !Object.hasOwn(value.plan, "serverAlerts");
    if (legacy) value.plan.serverAlerts = { due: null, count: 0, generation: 0 };
    if (legacy && validShape(value)) {
      const old = JSON.parse(encodeAlarmEvidence(value)); delete old.plan.serverAlerts;
      if (JSON.stringify(old) !== raw || (identity !== undefined && !sameAlarmIdentity(value.identity, identity))) return null;
      return value;
    }
    if (!validShape(value) || encodeAlarmEvidence(value) !== raw ||
      (identity !== undefined && !sameAlarmIdentity(value.identity, identity))) return null;
    return value;
  } catch { return null; }
}
export function createAlarmEvidence(identity: AlarmIdentity, now: number, fresh: boolean): AlarmEvidence {
  const value: AlarmEvidence = {
    version: 1, identity, coverage: fresh ? "COMPLETE" : "INCOMPLETE",
    qualification: fresh ? ALARM_CREATION_MARKER : null, startedAt: now,
    revision: 1, updatedAt: now, terminal: false, plan: emptyAlarmPlan(),
    logicalDueAt: null, pendingRows: 0, application: "PENDING", physicalDueAt: null,
    appliedRevision: null, appliedAt: null, running: null, uncertainty: "NONE", failure: null,
  };
  encodeAlarmEvidence(value);
  return value;
}
export function retainAlarmFailure(value: AlarmEvidence, kind: AlarmFailure["kind"], now: number,
  claim?: AlarmClaim): void {
  // One unresolved failure is sufficient. Never replace an older obligation with a newer one.
  if (value.failure !== null && value.failure.clearedAt === null) return;
  const source = claim?.source ?? alarmMinimum(value.plan);
  value.failure = { kind, source, generation: claim?.generation ?? (source === null ? 0 : value.plan[source].generation),
    due: claim?.due ?? value.logicalDueAt, count: claim?.count ?? value.pendingRows,
    at: now, absentAt: null, clearedAt: null };
}
export function projectAlarmEvidence(value: AlarmEvidence, plan: AlarmPlan, now: number, terminal = false): AlarmEvidence {
  // A transaction's captured clock may predate a concurrent reconciler's write.
  // The record's chronology stays monotonic; the plan keeps its captured dues.
  now = Math.max(now, value.updatedAt);
  const next = structuredClone(value);
  next.revision = nextAlarmRevision(value.revision);
  next.updatedAt = now;
  // Preserve evidence before cleanup can erase an overdue source.
  if (value.logicalDueAt !== null && now - value.logicalDueAt > ALARM_LATE_MS && value.running === null) {
    retainAlarmFailure(next, "LATE", now);
  }
  for (const key of ALARM_FAMILIES) {
    const previous = value.plan[key], component = plan[key];
    const immediate = key === "mediaFence" || key === "mediaDelete";
    if (immediate && previous.due !== null && component.due !== null) component.due = previous.due;
    component.generation = component.due === previous.due ? previous.generation : nextAlarmRevision(previous.generation);
  }
  next.plan = plan;
  const source = alarmMinimum(plan);
  next.logicalDueAt = source === null ? null : plan[source].due;
  next.pendingRows = ALARM_FAMILIES.reduce((sum, key) => sum + plan[key].count, 0);
  next.terminal = terminal;
  if (terminal) next.running = null;
  next.application = "PENDING";
  next.physicalDueAt = null;
  next.appliedRevision = null;
  next.appliedAt = null;
  const failure = next.failure;
  if (failure !== null && failure.absentAt === null && failure.source !== null) {
    const component = plan[failure.source];
    // A lower minimum cannot prove absence of a hidden failed deadline.
    if (component.due === null || component.due > failure.due!) failure.absentAt = now;
  }
  encodeAlarmEvidence(next);
  return next;
}
export function alarmProjection(value: AlarmEvidence): AlarmProjection {
  const { identity: _identity, ...projection } = canonical(value);
  return projection;
}
export function validAlarmProjection(value: unknown, identity: AlarmIdentity, now: number): value is AlarmProjection {
  if (!keys(value, ["version", "coverage", "qualification", "startedAt", "revision", "updatedAt", "terminal", "plan",
    "logicalDueAt", "pendingRows", "application", "physicalDueAt", "appliedRevision", "appliedAt", "running", "uncertainty", "failure"])) return false;
  const record = { ...value, identity };
  return validShape(record) && record.updatedAt <= now &&
    new TextEncoder().encode(JSON.stringify(canonical(record))).byteLength <= ALARM_MAX_BYTES;
}
export function alarmCoverageComplete(value: AlarmProjection | null, storedAt: number | null, now: number): boolean {
  if (value === null || value.coverage !== "COMPLETE" || value.uncertainty !== "NONE" ||
    value.application !== "APPLIED" || value.appliedRevision !== value.revision) return false;
  const r = value.running;
  if (r !== null) return r.revision === value.revision && r.due === value.logicalDueAt &&
    r.generation === value.plan[r.source].generation && r.startedAt >= value.physicalDueAt! &&
    now >= r.startedAt && now - r.startedAt <= ALARM_RUNNING_MS;
  return storedAt === value.physicalDueAt;
}
export function alarmHealth(value: AlarmProjection | null, storedAt: number | null, now: number): "HEALTHY" | "FAILED" | "UNKNOWN" {
  if (value === null) return "UNKNOWN";
  if (value.failure !== null && value.failure.clearedAt === null) return "FAILED";
  if (value.logicalDueAt !== null && now - value.logicalDueAt > ALARM_LATE_MS && value.running === null) return "FAILED";
  if (value.running !== null && value.running.startedAt - value.running.due > ALARM_LATE_MS) return "FAILED";
  return alarmCoverageComplete(value, storedAt, now) ? "HEALTHY" : "UNKNOWN";
}
