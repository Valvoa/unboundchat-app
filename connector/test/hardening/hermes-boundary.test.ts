// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { HermesFixtureEvents } from "../support/hermes-boundary";

function pipe() {
  let writer!: ReadableStreamDefaultController<Uint8Array>;
  const events = new HermesFixtureEvents(new ReadableStream<Uint8Array>({ start(controller) { writer = controller; } }));
  return { events, write(text: string) { writer.enqueue(new TextEncoder().encode(text)); }, end() { writer.close(); } };
}

test("kill fixture retains an early boundary coalesced with readiness", async () => {
  const p = pipe();
  try {
    p.write('{"ready":true}\n{"boundary":"user_saved"}\n'); p.end();
    expect(await p.events.next("ready_missing")).toEqual({ ready: true });
    expect(await p.events.next("boundary_missing")).toEqual({ boundary: "user_saved" });
  } finally { await p.events.close(); }
});

test("kill fixture waits for complete frames split across pipe reads", async () => {
  const p = pipe();
  try {
    p.write('{"rea');
    const ready = p.events.next("ready_missing");
    p.write('dy":true}\n{"boundary":"tool_');
    expect(await ready).toEqual({ ready: true });
    let observed = false;
    const boundary = p.events.next("boundary_missing").then(value => { observed = true; return value; });
    await Bun.sleep(20);
    expect(observed).toBe(false);
    p.write('saved"}\n');
    expect(await boundary).toEqual({ boundary: "tool_saved" });
  } finally { await p.events.close(); }
});

test("kill fixture reports closed pipes immediately and bounds a live stall", async () => {
  const ended = pipe(), stalled = pipe();
  try {
    ended.end();
    await expect(ended.events.next("boundary_missing")).rejects.toThrow("stock_fixture_closed:boundary_missing");
    await expect(stalled.events.next("hermes_boundary_missing:tool_saved", 20)).rejects.toThrow("hermes_boundary_missing:tool_saved");
  } finally { await ended.events.close(); await stalled.events.close(); }
});
