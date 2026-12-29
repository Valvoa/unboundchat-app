// SPDX-License-Identifier: MIT
import { afterEach, expect, setSystemTime } from "bun:test";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { OpenClawClient, OpenClawAdapter, type AdapterOptions } from "../../src/openclaw/index";
import { FakeGateway } from "./fake-gateway";

/** Shared adapter fixture. Every importer gets per-test teardown, in reverse order. */
export const cleanup: (() => Promise<void>)[] = [];
afterEach(async () => { setSystemTime(); for (const close of cleanup.splice(0).reverse()) await close(); });

export async function until(check: () => boolean) {
  const end = performance.now() + 3000;
  while (!check()) { if (performance.now() > end) throw new Error("test_wait_timeout"); await Bun.sleep(5); }
}

export async function harness(paired = true, readUpload?: AdapterOptions["readUpload"], clock?: AdapterOptions["clock"], extra: Partial<Pick<AdapterOptions, "saveMedia">> = {}) {
  const gateway = new FakeGateway(); gateway.paired = paired;
  const base = join(import.meta.dir, ".tmp"); mkdirSync(base, { recursive: true });
  const dataDir = mkdtempSync(join(base, "adapter-"));
  const logs: unknown[] = [], deliveries: any[] = [], notices: string[] = [], transients: any[] = [];
  const client = new OpenClawClient({ url: gateway.url, dataDir, bootstrapToken: gateway.bootstrap, requestTimeoutMs: 150, reconnectMinMs: 10, reconnectMaxMs: 30, log: event => logs.push(event), operatorNotice: text => notices.push(text) });
  const adapter = new OpenClawAdapter({ client, dataDir, gatewayId: "gw-openclaw-test", publish: delivery => deliveries.push(delivery), transient: (_, event) => transients.push(event), ...(readUpload ? { readUpload } : {}), ...(clock ? { clock } : {}), ...extra });
  cleanup.push(async () => { await Promise.all([adapter.close(), gateway.close()]); rmSync(dataDir, { recursive: true, force: true }); });
  return { gateway, dataDir, logs, notices, deliveries, transients, client, adapter };
}
export type Harness = Awaited<ReturnType<typeof harness>>;

/** The message id of an approval's denial row, spelled out independently of the adapter. */
export const denialRowId = (approvalId: string) => `oc-${createHash("sha256").update(JSON.stringify(["approval-denial", approvalId])).digest("hex")}`;
export const denialRows = <T extends { messageId: string }>(events: readonly T[], approvalId: string) => events.filter(e => e.messageId === denialRowId(approvalId));
/** A card's body never changes once shown: the app refuses an edit that changes
 * it. Every prompt event of one message carries the same content and body. */
export function sameCardBodies(events: readonly { messageId: string; content: string; metadata: any }[]) {
  const bodies = new Map<string, Set<string>>();
  for (const e of events) if (e.metadata.contentKind === "prompt") {
    const seen = bodies.get(e.messageId) ?? new Set<string>();
    seen.add(e.content); seen.add(e.metadata.prompt.body); bodies.set(e.messageId, seen);
  }
  for (const [id, seen] of bodies) expect({ id, bodies: [...seen] }).toEqual({ id, bodies: [[...seen][0]!] });
}

export function fakeClock() {
  let now = 1700000000000, next = 0;
  const timers = new Map<number, { at: number; fn: () => void }>();
  return {
    now: () => now,
    schedule(fn: () => void, ms: number) { const handle = ++next; timers.set(handle, { at: now + ms, fn }); return handle; },
    cancel(handle: unknown) { timers.delete(handle as number); },
    async advance(ms: number, adapter: OpenClawAdapter) {
      const end = now + ms;
      while (true) {
        const due = [...timers].filter(([, timer]) => timer.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
        if (!due) break;
        now = due[1].at; timers.delete(due[0]); due[1].fn(); await adapter.idle();
      }
      now = end;
    },
  };
}
