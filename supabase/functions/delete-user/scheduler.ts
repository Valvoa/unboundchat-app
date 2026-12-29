// SPDX-License-Identifier: MIT
import { timingSafeEqual } from "node:crypto";
import {
  advanceDeletionSaga,
  type DeletionOperation,
  type DeletionState,
  type SagaDependencies,
} from "./saga.ts";

export const DELETION_SCHEDULER_BATCH_SIZE = 5;
const START_BUDGET_MS = 45_000;
export type SchedulerEvent = {
  event: string;
  code?: string;
  stage?: DeletionState;
  selected?: number;
  completed?: number;
  pending?: number;
  failed?: number;
};
type Options = {
  secret: string;
  listDue(): Promise<readonly unknown[]>;
  parseOperation(raw: unknown): DeletionOperation;
  saga: SagaDependencies;
  log?: (event: SchedulerEvent) => void;
};

export function createDeletionSchedulerHandler(options: Options) {
  const encoder = new TextEncoder();
  const digest = (value: string) =>
    crypto.subtle.digest("SHA-256", encoder.encode(value));
  const expected = digest(`Bearer ${options.secret}`);
  const log = options.log ?? ((event) => console.log(JSON.stringify(event)));
  const reply = (code: string, status: number) => {
    log({ event: "account_deletion.scheduler.blocked", code });
    return Response.json({ code }, {
      status,
      headers: { "cache-control": "no-store" },
    });
  };
  return async (request: Request): Promise<Response> => {
    if (encoder.encode(options.secret).length < 32) {
      return reply("scheduler_unconfigured", 503);
    }
    const actual = await digest(request.headers.get("authorization") ?? "");
    if (
      !timingSafeEqual(new Uint8Array(actual), new Uint8Array(await expected))
    ) {
      return reply("scheduler_unauthorized", 401);
    }
    if (request.method !== "POST") {
      return reply("scheduler_method_invalid", 405);
    }
    log({ event: "account_deletion.scheduler.started" });
    let rows: readonly unknown[];
    try {
      rows = await options.listDue();
    } catch {
      // Database responses/exceptions may include credentials or row contents.
      log({
        event: "account_deletion.scheduler.failed",
        code: "scheduler_selection_failed",
      });
      return Response.json({ code: "scheduler_selection_failed" }, {
        status: 503,
      });
    }
    const counts = { selected: 0, completed: 0, pending: 0, failed: 0 };
    const startedAt = options.saga.now().getTime();
    const saga: SagaDependencies = {
      ...options.saga,
      async recordFailure(id, token, code) {
        try {
          await options.saga.recordFailure(id, token, code);
        } catch (error) {
          // The saga cannot overwrite a lost lease. Report failed persistence
          // while allowing the lease to expire and another run to reconcile.
          log({
            event: "account_deletion.scheduler.failed",
            code: "scheduler_failure_record_failed",
          });
          throw error;
        }
      },
    };
    for (const raw of rows.slice(0, DELETION_SCHEDULER_BATCH_SIZE)) {
      if (options.saga.now().getTime() - startedAt >= START_BUDGET_MS) break;
      let row: DeletionOperation;
      try {
        row = options.parseOperation(raw);
      } catch {
        // Validate each row independently so malformed historical work cannot
        // prevent valid receipts in the same batch from progressing.
        counts.selected++;
        counts.failed++;
        log({
          event: "account_deletion.scheduler.failed",
          code: "INVALID_OPERATION_ROW",
        });
        continue;
      }
      // Database time is authoritative at selection; recheck stale candidates
      // before letting the existing saga acquire its normal fenced lease.
      const deadline = Date.parse(row.quiesce_until);
      if (!Number.isFinite(deadline)) {
        counts.selected++;
        counts.failed++;
        log({
          event: "account_deletion.scheduler.failed",
          code: "INVALID_QUIESCE_DEADLINE",
          stage: row.status,
        });
        continue;
      }
      if (
        row.status === "completed" ||
        deadline > options.saga.now().getTime()
      ) continue;
      counts.selected++;
      try {
        const outcome = await advanceDeletionSaga(row, saga);
        counts[outcome.kind]++;
        log({
          event: `account_deletion.scheduler.${
            outcome.kind === "completed"
              ? "ok"
              : outcome.kind === "failed"
              ? "failed"
              : "progress"
          }`,
          stage: outcome.operation.status,
          ...(outcome.kind === "failed"
            ? { code: outcome.errorCode }
            : outcome.kind === "pending"
            ? { code: outcome.reason }
            : {}),
        });
      } catch {
        // Unexpected per-receipt failures must not strand the rest of the batch.
        // Mutations remain lease-fenced; never write a failure without its token.
        counts.failed++;
        log({
          event: "account_deletion.scheduler.failed",
          code: "scheduler_receipt_failed",
          stage: row.status,
        });
      }
    }
    log({ event: "account_deletion.scheduler.ok", ...counts });
    return Response.json(counts, { headers: { "cache-control": "no-store" } });
  };
}
