// SPDX-License-Identifier: MIT
import type { MailboxStorage } from "./storage";
import { requireThat } from "./wire";

export interface AutoLease { generation: number; connection: string; mode: "creation" | "recovery"; terminal?: boolean }
interface Control extends AutoLease { request: string; pending: string[]; operation?: { request: string; type: string; generation: number; phase: "admitted" | "completed" } }
const KEY = "adc7-bind:control";
/** One bounded control journal per binding. Origin associations reuse the eight
 * existing rows; a failed propagation never restores the preceding lease. */
export class AddAutoControl {
  constructor(private readonly store: MailboxStorage) {}
  current(): Control | undefined { return this.store.get<Control>(KEY); }
  begin(connection: string, request: string, creation: boolean): Control {
    return this.store.transaction(() => {
      requireThat(!this.store.get("deleted"), "unavailable", 404);
      const old = this.current();
      if (old?.connection === connection) { requireThat(old.request === request, "forbidden", 403); return old; }
      requireThat(!old || Number.isSafeInteger(old.generation) && old.generation < Number.MAX_SAFE_INTEGER, "unavailable", 404);
      const next: Control = { generation: (old?.generation ?? 0) + 1, connection, request, mode: creation ? "creation" : "recovery", pending: this.store.scan<{ origin: string }>("add-code-origin:", 8).map(r => r.value.origin) };
      this.store.put(KEY, next); return next;
    });
  }
  check(lease: AutoLease, creation = false): Control {
    const current = this.current();
    requireThat(!this.store.get("deleted") && current && current.generation === lease.generation && current.connection === lease.connection && current.mode === lease.mode, "not_found", 404);
    if (creation) requireThat(current.mode === "creation" && current.terminal === true && current.pending.length === 0, "not_found", 404);
    return current;
  }
  restrict(lease: AutoLease): Control {
    return this.store.transaction(() => {
      const current = this.check(lease);
      const next: Control = { ...current, generation: current.generation + 1, terminal: false, mode: "recovery", pending: this.store.scan<{ origin: string }>("add-code-origin:", 8).map(r => r.value.origin) };
      requireThat(Number.isSafeInteger(next.generation), "unavailable", 404);
      this.store.put(KEY, next); return next;
    });
  }
  probe(lease: AutoLease): Control {
    return this.store.transaction(() => { const current = this.check(lease); const next = { ...current, terminal: true }; this.store.put(KEY, next); return next; });
  }
  operation(lease: AutoLease, request: string, type: string, phase: "admitted" | "completed"): void {
    this.store.transaction(() => { const current = this.check(lease); this.store.put(KEY, { ...current, operation: { request, type, generation: lease.generation, phase } }); });
  }
  associate(key: string, origin: string, binding: string, lease: AutoLease): void {
    this.store.transaction(() => {
      const current = this.check(lease);
      requireThat(this.store.get(key) || this.store.scan("add-code-origin:", 8).length < 8, "quota_exceeded", 429);
      if (!this.store.get(key)) {
        this.store.put(key, { origin, binding });
        this.store.put(KEY, { ...current, pending: [...current.pending, origin] });
      }
    });
  }
  async propagate(lease: AutoLease, send: (origin: string, lease: AutoLease) => Promise<void>): Promise<void> {
    for (const origin of this.check(lease).pending) {
      await send(origin, lease);
      this.store.transaction(() => { const current = this.check(lease); this.store.put(KEY, { ...current, pending: current.pending.filter(x => x !== origin) }); });
    }
    this.check(lease);
  }
}
