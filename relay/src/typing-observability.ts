// SPDX-License-Identifier: MIT
/** Minimum spacing between two summaries logged from one gateway object. */
export const TYPING_SUMMARY_WINDOW_MS = 60_000;

/** Fixed refusal tokens. Never derive one from wire text or error messages. */
const TYPING_REFUSALS = [
  "budget",
  "not_ready",
  "malformed",
  "account_inactive",
  "stale_connection",
  "unknown_channel",
  "invalid_content",
  "error",
] as const;
type TypingRefusal = typeof TYPING_REFUSALS[number];

type TypingSummaryTrigger = "frame" | "alarm" | "close";

export interface TypingDelivery {
  /** App sockets the indicator was written to. */
  recipients: number;
  /** Current app sockets that could not render it (missing capability). */
  filtered: number;
}

/**
 * In-memory typing outcome counters for one gateway object.
 *
 * Typing is the hottest Hermes frame, so outcomes are never logged per frame
 * and never touch storage (SQL on hot paths once cost 5M rows_read/day). The
 * first outcome after a quiet window is logged at once, so a fresh or
 * just-woken object always reports how its first indicator went; later
 * outcomes accumulate until the window elapses or an existing alarm/close
 * flushes them. Counts pending when the object hibernates are lost; that is
 * the accepted price of not persisting them.
 */
export class TypingObservability {
  private recordedCount = 0;
  private pendingSince: number | null = null;
  private lastEmitAt: number | null = null;
  private sent = 0;
  private recipients = 0;
  private noRecipients = 0;
  private filtered = 0;
  private readonly refused = new Map<TypingRefusal, number>();

  constructor(
    private readonly now: () => number = () => Date.now(),
    private readonly sink: (line: string) => void = (line) =>
      console.log(line),
  ) {}

  /** Monotonic outcome count; lets a caller tell whether a frame was counted. */
  get recorded(): number {
    return this.recordedCount;
  }

  delivered(delivery: TypingDelivery): void {
    this.sent++;
    this.recipients += delivery.recipients;
    this.filtered += delivery.filtered;
    if (delivery.recipients === 0) this.noRecipients++;
    this.afterRecord();
  }

  refuse(reason: TypingRefusal): void {
    this.refused.set(reason, (this.refused.get(reason) ?? 0) + 1);
    this.afterRecord();
  }

  flush(trigger: TypingSummaryTrigger): void {
    const since = this.pendingSince;
    if (since === null) return;
    const now = this.now();
    const refused: Partial<Record<TypingRefusal, number>> = {};
    let refusedTotal = 0;
    for (const reason of TYPING_REFUSALS) {
      const count = this.refused.get(reason);
      if (count === undefined) continue;
      refused[reason] = count;
      refusedTotal += count;
    }
    const line = {
      kind: "typing_summary",
      trigger,
      windowMs: Math.max(0, now - since),
      frames: this.sent + refusedTotal,
      sent: this.sent,
      recipients: this.recipients,
      noRecipients: this.noRecipients,
      filtered: this.filtered,
      refused,
    };
    this.pendingSince = null;
    this.lastEmitAt = now;
    this.sent = 0;
    this.recipients = 0;
    this.noRecipients = 0;
    this.filtered = 0;
    this.refused.clear();
    try {
      this.sink(JSON.stringify(line));
    } catch (error) {
      // A broken log sink must never change what the typing frame did.
      void error;
    }
  }

  private afterRecord(): void {
    this.recordedCount++;
    const now = this.now();
    this.pendingSince ??= now;
    if (
      this.lastEmitAt === null ||
      now - this.lastEmitAt >= TYPING_SUMMARY_WINDOW_MS
    ) this.flush("frame");
  }
}

/** Map the fixed error tokens the outbound path throws to refusal reasons. */
export function typingRefusalForError(error: unknown): TypingRefusal {
  const message = error instanceof Error ? error.message : null;
  if (message === "account_access_denied") return "account_inactive";
  if (message === "stale_connection") return "stale_connection";
  if (message === "channel_not_found") return "unknown_channel";
  return "error";
}
