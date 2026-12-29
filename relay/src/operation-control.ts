// SPDX-License-Identifier: MIT
import {
  isGatewayId,
  isUuid,
  sameOperationIdentity,
  validOperationIdentity,
  type OperationDrainStatus,
  type OperationIdentity,
} from "./operation-protocol";

export {
  sameOperationIdentity,
  validOperationIdentity,
  type OperationIdentity,
} from "./operation-protocol";
interface OperationEnvironment {
  RELAY_OPERATIONS_MODE?: string;
}
interface DrillSubjectEnvironment {
  RELAY_DRILL_SUBJECT_ACCOUNT_IDS?: string;
}
/** Operator drills may only ever name synthetic subjects one exact account id
 * at a time. There is deliberately no pattern, prefix or wildcard form: an
 * expire-now drill destroys retained content, so the blast radius has to be
 * enumerable by reading the deployment variable. A malformed, duplicated or
 * oversized list resolves to no subjects at all rather than to the entries a
 * parser happened to salvage — failing closed keeps a typo from widening the
 * radius instead of narrowing it. */
const MAX_DRILL_SUBJECT_ACCOUNTS = 8;
function drillSubjectAccountIds(
  env: DrillSubjectEnvironment,
): readonly string[] {
  const raw = env.RELAY_DRILL_SUBJECT_ACCOUNT_IDS;
  if (typeof raw !== "string" || raw.trim() === "") return [];
  // `isUuid` accepts either case, but account ids are compared as exact
  // strings everywhere else, so an upper-case entry would parse and then
  // silently never match. Normalise instead, and reject duplicates only after
  // normalising so two spellings of one id cannot pass as two subjects.
  const entries = raw.split(",").map((entry) => entry.trim().toLowerCase());
  if (
    entries.length > MAX_DRILL_SUBJECT_ACCOUNTS ||
    entries.some((entry) => !isUuid(entry)) ||
    new Set(entries).size !== entries.length
  ) return [];
  return entries;
}
export function isDrillSubjectAccount(
  env: DrillSubjectEnvironment,
  accountId: string,
): boolean {
  return isUuid(accountId) &&
    drillSubjectAccountIds(env).includes(accountId.toLowerCase());
}
type OperationAction = "pause" | "resume" | "retire";
type OperationPurpose =
  | "enrollment"
  | "crypto"
  | "socket"
  | "fcm"
  | "apns"
  | "unifiedpush"
  | "media_put"
  | "media_get"
  | "delivery"
  | "mutation";
export interface OperationChangeInput {
  identity: OperationIdentity;
  operationId: string;
  targetBindingHash: string;
  planHash: string;
  expectedRevision: number;
  action: OperationAction;
}
export interface OperationPermit {
  readonly identity: OperationIdentity;
  readonly revision: number;
  readonly provisional: boolean;
}
export interface OperationHold extends OperationPermit {
  readonly holdId: string;
  readonly purpose: OperationPurpose;
  readonly ownerId: string;
  readonly maintenance?: true;
  /** Trusted request correlation; never grants serving or settlement authority. */
  readonly attemptKey?: string;
}
interface OperationRecord {
  version: 1;
  identity: OperationIdentity;
  operationId: string;
  targetBindingHash: string;
  planHash: string;
  revision: number;
  mode: "running" | "paused" | "retired";
  lastAction: OperationAction;
  lastExpectedRevision: number;
}
export type OperationChangeResult =
  | { ok: true; applied: boolean; control: OperationRecord }
  | {
    ok: false;
    code:
      | "invalid_input"
      | "identity_unknown"
      | "identity_mismatch"
      | "control_unknown"
      | "binding_conflict"
      | "revision_conflict"
      | "retired"
      | "drain_pending"
      | "quarantine";
  };
export interface OperationInspection {
  version: 1;
  identity: OperationIdentity | null;
  state: "ABSENT" | "KNOWN" | "UNKNOWN";
  deploymentMode: "serving" | "paused" | "quarantine";
  control: OperationRecord | null;
  drain: OperationDrainStatus;
  inventoryQualified: false;
}
const PURPOSES: readonly string[] = [
  "enrollment",
  "crypto",
  "socket",
  "fcm",
  "apns",
  "unifiedpush",
  "media_put",
  "media_get",
  "delivery",
  "mutation",
];
const LIMIT = 256;
export function operationDeploymentMode(
  env: OperationEnvironment,
): "serving" | "paused" | "quarantine" {
  const mode = env.RELAY_OPERATIONS_MODE;
  return mode === undefined || mode === "serving"
    ? "serving"
    : mode === "paused"
    ? "paused"
    : "quarantine";
}
export function isOperationQuarantine(env: OperationEnvironment): boolean {
  return operationDeploymentMode(env) === "quarantine";
}
export class OperationUnavailableError extends Error {
  constructor() {
    super("operation_paused");
    this.name = "OperationUnavailableError";
  }
}
function validControl(value: unknown): value is OperationRecord {
  if (!value || typeof value !== "object") return false;
  const v = value as OperationRecord;
  return Object.keys(v).length === 9 && v.version === 1 &&
    validOperationIdentity(v.identity) && isUuid(v.operationId) &&
    hash(v.targetBindingHash) && hash(v.planHash) &&
    Number.isSafeInteger(v.revision) && v.revision > 0 &&
    Number.isSafeInteger(v.lastExpectedRevision) &&
    v.lastExpectedRevision === v.revision - 1 &&
    ["running", "paused", "retired"].includes(v.mode) &&
    ["pause", "resume", "retire"].includes(v.lastAction) &&
    v.mode ===
      (v.lastAction === "resume"
        ? "running"
        : v.lastAction === "pause"
        ? "paused"
        : "retired");
}
function hash(value: unknown): value is string {
  return typeof value === "string" && /^[0-9a-f]{64}$/.test(value);
}
function validChange(value: OperationChangeInput): boolean {
  return !!value && validOperationIdentity(value.identity) &&
    isUuid(value.operationId) && hash(value.targetBindingHash) &&
    hash(value.planHash) &&
    Number.isSafeInteger(value.expectedRevision) &&
    value.expectedRevision >= 0 &&
    value.expectedRevision < Number.MAX_SAFE_INTEGER &&
    ["pause", "resume", "retire"].includes(value.action);
}
function validHold(value: unknown): value is OperationHold {
  if (!value || typeof value !== "object") return false;
  const v = value as OperationHold;
  return validOperationIdentity(v.identity) &&
    Number.isSafeInteger(v.revision) && v.revision >= 0 &&
    typeof v.provisional === "boolean" && isUuid(v.holdId) &&
    isUuid(v.ownerId) && PURPOSES.includes(v.purpose) &&
    (v.maintenance === undefined || v.maintenance === true) &&
    (v.attemptKey === undefined || validAttemptKey(v.attemptKey));
}

function validAttemptKey(value: unknown): value is string {
  return typeof value === "string" && /^[a-zA-Z0-9:_-]{1,192}$/.test(value);
}

/** Separate durable fence, never a gateway lifecycle/schema revision.
 * Construction/inspection only read storage. Synchronous KV writes use the
 * default output gate: outgoing messages cannot precede durable confirmation.
 * Unknown I/O survives eviction; there is deliberately no timeout/debt reset.
 */
export class OperationControl {
  private readonly ownerId = crypto.randomUUID();
  private readonly active = new Set<string>();
  private readonly uncertain = new Set<string>();
  private readonly prefix: string;
  constructor(
    private readonly storage: DurableObjectStorage,
    private readonly env: OperationEnvironment,
    private readonly savedIdentity: () => OperationIdentity | null,
    scope?: string,
    private readonly coverageComplete: () => boolean = () => false,
  ) {
    if (
      scope !== undefined &&
      (!scope.startsWith("gateway:") || !isGatewayId(scope.slice(8)))
    ) throw new Error("invalid_operation_scope");
    this.prefix = `operation-control:v1:${scope ?? "object"}:`;
  }
  private record(): OperationRecord | null {
    const value = this.storage.kv.get<unknown>(`${this.prefix}control`);
    if (value === undefined) return null;
    if (!validControl(value)) throw new OperationUnavailableError();
    return value;
  }
  private identity(): OperationIdentity | null {
    const value = this.savedIdentity();
    if (value !== null && !validOperationIdentity(value)) {
      throw new OperationUnavailableError();
    }
    return value;
  }
  admission(provisionalIdentity?: OperationIdentity): OperationPermit {
    if (operationDeploymentMode(this.env) !== "serving") {
      throw new OperationUnavailableError();
    }
    const control = this.record();
    if (control && control.mode !== "running") {
      throw new OperationUnavailableError();
    }
    const saved = this.identity();
    const identity = saved ?? provisionalIdentity;
    if (
      !identity || !validOperationIdentity(identity) ||
      (saved === null && control !== null) ||
      (control && !sameOperationIdentity(control.identity, identity)) ||
      (saved && provisionalIdentity &&
        !sameOperationIdentity(saved, provisionalIdentity))
    ) throw new OperationUnavailableError();
    return {
      identity: structuredClone(identity),
      revision: control?.revision ?? 0,
      provisional: saved === null,
    };
  }
  recheck(permit: OperationPermit): void {
    if ("maintenance" in permit && permit.maintenance === true) {
      throw new OperationUnavailableError();
    }
    const current = this.admission(
      permit.provisional ? permit.identity : undefined,
    );
    if (
      current.revision !== permit.revision ||
      !sameOperationIdentity(current.identity, permit.identity)
    ) throw new OperationUnavailableError();
  }
  beginIo(
    purpose: OperationPurpose,
    provisionalIdentity?: OperationIdentity,
  ): OperationHold {
    if (!PURPOSES.includes(purpose)) throw new OperationUnavailableError();
    const permit = this.admission(provisionalIdentity);
    return this.storeHold(permit, purpose);
  }
  beginCorrelatedIo(purpose: OperationPurpose, attemptKey: string): OperationHold {
    if (!validAttemptKey(attemptKey) || this.hasUnsettledIo(purpose, attemptKey)) {
      throw new OperationUnavailableError();
    }
    return this.storeHold(this.admission(), purpose, undefined, attemptKey);
  }
  hasUnsettledIo(purpose: OperationPurpose, attemptKey: string): boolean {
    if (!PURPOSES.includes(purpose) || !validAttemptKey(attemptKey)) {
      throw new OperationUnavailableError();
    }
    const snapshot = this.holds();
    // Malformed/unbounded inventory cannot authorize another remote attempt.
    if (!snapshot.bounded) return true;
    return snapshot.entries.some(([key, hold]) =>
      !validHold(hold) || key !== `${this.prefix}hold:${hold.holdId}` ||
      (hold.purpose === purpose && hold.attemptKey === attemptKey));
  }
  /** Identify one exact persisted registration attempt before consulting the directory. */
  orphanedEnrollmentRecovery(permit: OperationPermit, activationId: string): OperationHold | null {
    this.recheck(permit);
    if (permit.provisional || permit.identity.kind !== "token" || !isUuid(activationId)) {
      throw new OperationUnavailableError();
    }
    const snapshot = this.holds();
    if (!snapshot.bounded) throw new Error("enrollment_recovery_unsettled");
    let orphan: OperationHold | null = null;
    for (const [key, hold] of snapshot.entries) {
      if (!validHold(hold) || key !== `${this.prefix}hold:${hold.holdId}`) {
        throw new Error("enrollment_recovery_unsettled");
      }
      if (hold.attemptKey === undefined ||
          (hold.purpose !== "enrollment" && !hold.attemptKey.startsWith("recovery:"))) continue;
      if (orphan !== null || hold.purpose !== "enrollment" ||
          hold.attemptKey !== `recovery:${activationId}` || Object.keys(hold).length !== 7 ||
          hold.provisional || hold.maintenance !== undefined || hold.ownerId === this.ownerId ||
          this.active.has(hold.holdId) || hold.revision !== permit.revision ||
          !sameOperationIdentity(hold.identity, permit.identity)) {
        throw new Error("enrollment_recovery_unsettled");
      }
      orphan = hold;
    }
    return orphan;
  }
  /** The token must verify exact directory evidence and its current activation row first. */
  settleOrphanedEnrollmentRecovery(
    permit: OperationPermit,
    activationId: string,
    expected: OperationHold,
  ): void {
    const orphan = this.orphanedEnrollmentRecovery(permit, activationId);
    if (orphan === null || orphan.holdId !== expected.holdId || orphan.ownerId !== expected.ownerId) {
      throw new Error("enrollment_recovery_unsettled");
    }
    this.storage.kv.delete(`${this.prefix}hold:${orphan.holdId}`);
  }
  /** Internal cleanup accounting only; this never grants a serving permit. */
  beginMaintenanceIo(
    purpose: OperationPurpose,
    provisionalIdentity?: OperationIdentity,
  ): OperationHold {
    if (isOperationQuarantine(this.env) || !PURPOSES.includes(purpose)) {
      throw new OperationUnavailableError();
    }
    const control = this.record();
    const saved = this.identity();
    const identity = saved ?? control?.identity ?? provisionalIdentity;
    if (
      !identity || !validOperationIdentity(identity) ||
      (control && !sameOperationIdentity(control.identity, identity)) ||
      (provisionalIdentity &&
        !sameOperationIdentity(provisionalIdentity, identity))
    ) throw new OperationUnavailableError();
    return this.storeHold(
      {
        identity: structuredClone(identity),
        revision: control?.revision ?? 0,
        provisional: saved === null,
      },
      purpose,
      true,
    );
  }
  private storeHold(
    permit: OperationPermit,
    purpose: OperationPurpose,
    maintenance?: true,
    attemptKey?: string,
  ): OperationHold {
    const outstanding = this.holds();
    if (!outstanding.bounded || outstanding.entries.length >= LIMIT) {
      throw new OperationUnavailableError();
    }
    const hold: OperationHold = {
      ...permit,
      holdId: crypto.randomUUID(),
      purpose,
      ownerId: this.ownerId,
      ...(maintenance ? { maintenance: true as const } : {}),
      ...(attemptKey === undefined ? {} : { attemptKey }),
    };
    this.storage.kv.put(`${this.prefix}hold:${hold.holdId}`, hold);
    this.active.add(hold.holdId);
    return hold;
  }
  settleIo(hold: OperationHold): void {
    if (
      !validHold(hold) || hold.ownerId !== this.ownerId ||
      !this.active.has(hold.holdId)
    ) throw new OperationUnavailableError();
    const key = `${this.prefix}hold:${hold.holdId}`;
    const saved = this.storage.kv.get<OperationHold>(key);
    if (
      !saved || !validHold(saved) || saved.ownerId !== hold.ownerId ||
      saved.holdId !== hold.holdId || saved.provisional !== hold.provisional ||
      saved.revision !== hold.revision || saved.purpose !== hold.purpose ||
      saved.maintenance !== hold.maintenance || saved.attemptKey !== hold.attemptKey ||
      !sameOperationIdentity(saved.identity, hold.identity)
    ) throw new OperationUnavailableError();
    this.storage.kv.delete(key);
    this.active.delete(hold.holdId);
    this.uncertain.delete(hold.holdId);
  }
  /** Retain exact live-owner settlement authority while reporting unknown debt. */
  markIoUncertain(hold: OperationHold): void {
    if (!validHold(hold) || hold.ownerId !== this.ownerId || !this.active.has(hold.holdId)) {
      throw new OperationUnavailableError();
    }
    this.uncertain.add(hold.holdId);
  }
  /** Local settlement does not prove an uncertain remote effect did not occur. */
  abandonIo(hold: OperationHold): void {
    if (
      !validHold(hold) || hold.ownerId !== this.ownerId ||
      !this.active.has(hold.holdId)
    ) throw new OperationUnavailableError();
    this.active.delete(hold.holdId);
    this.uncertain.delete(hold.holdId);
  }
  private holds(): { entries: [string, unknown][]; bounded: boolean } {
    const entries = [
      ...this.storage.kv.list<unknown>({
        prefix: `${this.prefix}hold:`,
        limit: LIMIT + 1,
      }),
    ];
    return { entries, bounded: entries.length <= LIMIT };
  }
  private coverageKnown(): boolean {
    try {
      return this.coverageComplete() === true;
    } catch {
      return false;
    }
  }
  drainStatus(
    coverageComplete = this.coverageKnown(),
  ): OperationDrainStatus {
    const snapshot = this.holds();
    let active = 0;
    let unknown = 0;
    for (const [key, value] of snapshot.entries) {
      if (
        validHold(value) && key === `${this.prefix}hold:${value.holdId}` &&
        value.ownerId === this.ownerId && this.active.has(value.holdId) && !this.uncertain.has(value.holdId)
      ) active++;
      else unknown++;
    }
    return {
      state: !snapshot.bounded || unknown
        ? "UNKNOWN"
        : !coverageComplete
        ? "UNAVAILABLE"
        : active
        ? "DRAINING"
        : "DRAINED",
      active,
      unknown,
      bounded: snapshot.bounded,
    };
  }
  inspect(): OperationInspection {
    const drain = this.drainStatus();
    try {
      const control = this.record();
      const identity = this.identity();
      if (
        identity && control &&
        !sameOperationIdentity(identity, control.identity)
      ) throw new OperationUnavailableError();
      return {
        version: 1,
        identity: identity ?? control?.identity ?? null,
        state: identity || control ? "KNOWN" : "ABSENT",
        deploymentMode: operationDeploymentMode(this.env),
        control,
        drain,
        inventoryQualified: false,
      };
    } catch {
      return {
        version: 1,
        identity: null,
        state: "UNKNOWN",
        deploymentMode: operationDeploymentMode(this.env),
        control: null,
        drain: { ...drain, state: "UNKNOWN" },
        inventoryQualified: false,
      };
    }
  }
  change(input: OperationChangeInput): OperationChangeResult {
    if (!validChange(input)) return { ok: false, code: "invalid_input" };
    let saved: OperationIdentity | null;
    let record: OperationRecord | null;
    try {
      saved = this.identity();
      record = this.record();
    } catch {
      return { ok: false, code: "control_unknown" };
    }
    // A retained control record is saved identity evidence after payload cleanup.
    if (saved === null && record === null) {
      return { ok: false, code: "identity_unknown" };
    }
    if (
      (saved && !sameOperationIdentity(saved, input.identity)) ||
      (record && !sameOperationIdentity(record.identity, input.identity))
    ) return { ok: false, code: "identity_mismatch" };
    const sameBinding = record !== null &&
      record.operationId === input.operationId &&
      record.targetBindingHash === input.targetBindingHash &&
      record.planHash === input.planHash;
    if (
      record && sameBinding && record.lastAction === input.action &&
      record.lastExpectedRevision === input.expectedRevision
    ) return { ok: true, applied: false, control: record };
    if (record?.mode === "retired") return { ok: false, code: "retired" };
    if ((record?.revision ?? 0) !== input.expectedRevision) {
      return { ok: false, code: "revision_conflict" };
    }
    // New operations can claim only a running object by pausing it first.
    if (
      record && !sameBinding &&
      !(record.mode === "running" && input.action === "pause")
    ) return { ok: false, code: "binding_conflict" };
    if (input.action === "resume") {
      if (isOperationQuarantine(this.env)) {
        return { ok: false, code: "quarantine" };
      }
      if (!record || record.mode !== "paused" || !sameBinding) {
        return { ok: false, code: "binding_conflict" };
      }
      const drain = this.drainStatus(this.coverageKnown());
      if (drain.state !== "DRAINED") {
        return { ok: false, code: "drain_pending" };
      }
    }
    const next: OperationRecord = {
      version: 1,
      identity: structuredClone(input.identity),
      operationId: input.operationId,
      targetBindingHash: input.targetBindingHash,
      planHash: input.planHash,
      revision: input.expectedRevision + 1,
      mode: input.action === "resume"
        ? "running"
        : input.action === "pause"
        ? "paused"
        : "retired",
      lastAction: input.action,
      lastExpectedRevision: input.expectedRevision,
    };
    this.storage.kv.put(`${this.prefix}control`, next);
    return { ok: true, applied: true, control: next };
  }
}
