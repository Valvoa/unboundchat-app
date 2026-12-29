// SPDX-License-Identifier: MIT
import { expect, spyOn, test } from "bun:test";
import * as fs from "node:fs";
import { join } from "node:path";
import { OpenClawAdapter, OpenClawClient, OpenClawError } from "../../src/openclaw";
import { cleanup, harness, until, type Harness } from "./harness";

const main = "agent:main:main";
const runId = "mid-answer";
const count = (h: Harness, code: string) => h.logs.filter((entry: any) => entry.code === code).length;
async function drain(h: Harness, adapter = h.adapter) {
  const before = count(h, "openclaw_unknown_event");
  h.gateway.event("fixture.drain", {});
  await until(() => count(h, "openclaw_unknown_event") > before);
  await adapter.idle();
}
const saved = (path: string) => JSON.parse(fs.readFileSync(path, "utf8"));

test.each(["history", "full final", "suffix final", "textless final", "completed delta"] as const)(
  "Mid-answer crash recovery with %s", async input => {
    const h = await harness();
    await h.adapter.start();
    const path = join(h.dataDir, "openclaw-state.json");
    for (const [i, deltaText] of ["A", "B"].entries()) {
      h.gateway.chat(main, runId, "delta", i + 1, { deltaText });
      await drain(h);
      expect(saved(path).deliveries.at(-1).event.content).toBe("AB".slice(0, i + 1));
    }
    const reply = h.adapter.events().at(-1)!.messageId;
    const rename = fs.renameSync;
    let cut = false;
    const hook = spyOn(fs, "renameSync").mockImplementation((from, to) => {
      if (input !== "completed delta" && to === path && saved(String(from)).deliveries.at(-1)?.event.content === "ABC") {
        cut = true;
        throw Error("fixture_crash_before_rename");
      }
      rename(from, to);
    });
    try {
      h.gateway.chat(main, runId, "delta", 3, { deltaText: "C" });
      await drain(h);
    } finally { hook.mockRestore(); }
    expect(cut).toBe(input !== "completed delta");
    expect(count(h, "openclaw_recovery_failed")).toBe(cut ? 1 : 0);
    await h.adapter.close();
    const persisted = cut ? "AB" : "ABC";
    expect(Object.values(saved(path).runs)).toContainEqual(expect.objectContaining({ content: persisted, seq: cut ? 2 : 3, terminal: false }));
    expect(saved(path).deliveries.at(-1).event.content).toBe(persisted);
    const requestStart = h.gateway.requests.length;
    const client = new OpenClawClient(h.client.options);
    const adapter = new OpenClawAdapter({ client, dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: delivery => h.deliveries.push(delivery) });
    cleanup.push(() => adapter.close());
    await adapter.start();
    expect(h.gateway.requests.slice(requestStart).some(request => request.method === "chat.history")).toBe(true);
    expect(adapter.events().at(-1)).toMatchObject({ content: persisted, messageId: reply });
    expect(Object.values(saved(path).runs)).toContainEqual(expect.objectContaining({ content: persisted, terminal: false }));

    const full = { role: "assistant", content: "ABCD", __openclaw: { id: "fixture-final", runId } };
    if (input === "completed delta") return;
    if (input === "history") {
      h.gateway.history.set(main, [full]);
      await adapter.refresh();
    } else {
      const extra = input === "full final" ? { message: full } : input === "suffix final" ? { deltaText: "D" } : {};
      h.gateway.chat(main, runId, "final", 4, extra);
      await drain(h, adapter);
    }
    const final = input === "suffix final" ? "ABD" : input === "textless final" ? "AB" : "ABCD";
    expect(adapter.events().at(-1)).toMatchObject({ content: final, messageId: reply, type: "message_edited" });
    h.gateway.history.set(main, [full]);
    await adapter.refresh();
    expect(adapter.events().at(-1)).toMatchObject({ content: final, messageId: reply });
    expect(h.deliveries.filter(delivery => delivery.notify_class === "final").map(delivery => delivery.event.content)).toEqual([final]);
  },
);

// A handed-over row: two snapshots of one message, proven through the second.
const long = "x".repeat(5000);
async function handedOver() {
  const h = await harness();
  await h.adapter.start();
  const path = join(h.dataDir, "openclaw-state.json");
  h.gateway.chat(main, "r1", "delta", 1, { deltaText: long });
  h.gateway.chat(main, "r1", "delta", 2, { deltaText: "y" });
  await drain(h);
  const row = h.adapter.events().at(-1)!;
  h.adapter.compact(row.sequence);
  return { h, path, row };
}
function restart(h: Harness) {
  const client = new OpenClawClient(h.client.options);
  const adapter = new OpenClawAdapter({ client, dataDir: h.dataDir, gatewayId: "gw-openclaw-test", publish: delivery => h.deliveries.push(delivery) });
  cleanup.push(() => adapter.close());
  return { client, adapter };
}
/** Disk deliveries with their logical sequence restored from `journalOffsets`. */
const logical = (disk: any) => disk.deliveries.map((delivery: any, index: number) => ({
  ...delivery, sequence: index + 1 + ((disk.journalOffsets ?? []).filter(([position]: [number, number]) => position <= index + 1).at(-1)?.[1] ?? 0),
}));

test("A handed-over row is saved with one copy of its text", async () => {
  const { h, path, row } = await handedOver();
  const disk = saved(path), [kept] = disk.deliveries;
  expect(disk.importedThrough).toBe(row.sequence);
  expect(disk.journalOffsets).toBeDefined();
  expect(disk.deliveries).toHaveLength(1);
  expect(kept.event.content).toBe(`${long}y`);
  expect(kept.displayText).toBe("");
  expect(Object.keys(kept).sort()).toEqual(Object.keys(h.deliveries.at(-1)).sort());
  kept.displayText = kept.event.content;
  expect(Buffer.byteLength(JSON.stringify(disk)) - fs.statSync(path).size).toBe(5001);

  await h.adapter.close();
  const { adapter } = restart(h);
  await adapter.start();
  h.gateway.chat(main, "r1", "delta", 3, { deltaText: "z" });
  await drain(h, adapter);
  const published = h.deliveries.at(-1);
  expect(published.event).toMatchObject({ type: "message_edited", messageId: row.messageId, content: `${long}yz` });
  expect(published.displayText).toBe(`${long}yz`);
});

test("A journal at the wall takes the next message after the update", async () => {
  const { h, path, row } = await handedOver();
  await h.adapter.close();
  const disk = saved(path), max = 32 * 1024 * 1024, marker = "r2-new-run-text-1980";
  // The kept row as the current connector writes it: both copies.
  disk.deliveries[0].displayText = disk.deliveries[0].event.content;
  disk.padding = "";
  disk.padding = "x".repeat(max - 1 - Buffer.byteLength(JSON.stringify(disk)));
  fs.writeFileSync(path, JSON.stringify(disk));
  expect(fs.statSync(path).size).toBe(max - 1);

  const { client, adapter } = restart(h), refusals: string[] = [];
  let phase = "start-up";
  const failure = client.failure.bind(client);
  spyOn(client, "failure").mockImplementation((code, error) => {
    if (error instanceof OpenClawError && error.code === "openclaw_storage_full") refusals.push(`${phase}: ${error.code}`);
    failure(code, error);
  });
  const started = await adapter.start().then(() => true, () => false);
  phase = "new delta";
  h.gateway.chat(main, "r2", "delta", 1, { deltaText: marker });
  await drain(h, adapter);
  expect(refusals).toEqual([]);
  expect(started).toBe(true);

  const after = saved(path), rows = logical(after), last = rows.at(-1);
  expect(fs.statSync(path).size).toBeLessThanOrEqual(max);
  expect(after.padding === disk.padding).toBe(true);
  expect(rows.find((delivery: any) => delivery.event.messageId === row.messageId).event.content).toBe(`${long}y`);
  expect(last.event.content).toBe(marker);
  expect(last.event.type).toBe("message_created");
  expect(last.event.messageId).not.toBe(row.messageId);
  expect(last.sequence).toBeGreaterThan(after.importedThrough);
  expect(last.displayText).toBe(marker);
});

test("Rows not yet handed over keep both copies", async () => {
  const { h, path, row } = await handedOver();
  await h.adapter.close();
  const { adapter } = restart(h);
  await adapter.start();
  h.gateway.chat(main, "r1", "delta", 3, { deltaText: "z" });
  await drain(h, adapter);
  h.gateway.chat(main, "r3", "delta", 1, { deltaText: "r3 text" });
  await drain(h, adapter);

  const disk = saved(path), above = logical(disk).filter((delivery: any) => delivery.sequence > disk.importedThrough);
  expect(disk.importedThrough).toBe(row.sequence);
  // R1's "z" row: dense position 2, at the watermark; logical sequence 3, above it.
  expect(above.map((delivery: any) => delivery.event.content)).toEqual([`${long}yz`, "r3 text"]);
  for (const delivery of above) expect(delivery.displayText).toBe(delivery.event.content);
  const imported = adapter.deliveriesForImport(disk.importedThrough);
  expect(imported.map(delivery => [delivery.event.content, delivery.displayText])).toEqual(above.map((delivery: any) => [delivery.event.content, delivery.event.content]));
});
