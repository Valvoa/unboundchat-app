// SPDX-License-Identifier: MIT
import { afterEach, expect, test } from "bun:test";
import { generateKeyPairSync, verify } from "node:crypto";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { Heartbeat, heartbeatBytes, agentState, FileHeartbeatSequence, FileHeartbeatSink } from "../../src/ops/heartbeat";
import { cleanup, temp } from "./fixtures";
afterEach(cleanup);

test("heartbeat signs only allowed fields, even with content canaries", async () => {
  const keys = generateKeyPairSync("ed25519");
  const sent: any[] = [];
  const heartbeat = new Heartbeat({ bindingId: "b1", connectorVersion: "1.0.0", privateKey: keys.privateKey,
    sequence: { async next() { return 1; } }, sink: { async send(value) { sent.push(value); } },
    observe: () => ({ process: "suspended", maintenance: "none", prompt: "PRIVATE_CANARY", profile: "PRIVATE_CANARY" }),
  });
  await heartbeat.tick();
  expect(Object.keys(sent[0].payload).sort()).toEqual(["bindingId", "sequence", "connectorVersion", "agentState", "maintenance"].sort());
  expect(JSON.stringify(sent)).not.toContain("PRIVATE_CANARY");
  expect(sent[0].payload.agentState).toBe("asleep");
  expect(verify(null, heartbeatBytes(sent[0].payload), keys.publicKey, Buffer.from(sent[0].signature, "base64url"))).toBe(true);
  expect(agentState({ process: "running", maintenance: "none" })).toBe("up");
  expect(agentState({ process: "failed", maintenance: "none" })).toBe("agent_failed");
  expect(agentState({ process: "running", maintenance: "active" })).toBe("maintenance");
  expect(agentState({ process: "failed", maintenance: "planned" })).toBe("agent_failed");
});

test("file sequence survives restart and a failed sink never reuses a number", async () => {
  const root = await temp(), directory = join(root, "sequence");
  const first = new FileHeartbeatSequence(directory);
  expect(await Promise.all([first.next(), first.next(), first.next()])).toEqual([1, 2, 3]);
  expect(await new FileHeartbeatSequence(directory).next()).toBe(4);
  const keys = generateKeyPairSync("ed25519"), events: string[] = [];
  const heartbeat = new Heartbeat({ bindingId: "b1", connectorVersion: "1.0.0", privateKey: keys.privateKey, sequence: first,
    sink: { async send() { throw new Error("PRIVATE_CANARY"); } }, observe: () => ({ process: "running", maintenance: "none" }), log: event => events.push(event) });
  await expect(heartbeat.tick()).rejects.toThrow("heartbeat_failed");
  expect(events).toEqual(["heartbeat.failed"]); expect(await first.next()).toBe(6);
});
test("file sink strips extra payload fields; a local clock uses 60 seconds and does not pile up slow sends", async () => {
  const root = await temp(), directory = join(root, "heartbeats");
  const keys = generateKeyPairSync("ed25519"); const sink = new FileHeartbeatSink(directory);
  let fire!: () => void, release!: () => void, sent = 0, cancelled = false, interval = 0;
  const waiting = new Promise<void>(r => { release = r; });
  const heartbeat = new Heartbeat({ bindingId: "b1", connectorVersion: "1.0.0", privateKey: keys.privateKey,
    sequence: new FileHeartbeatSequence(join(root, "sequence")),
    sink: { async send(value) { sent++; await waiting; await sink.send({ ...value, payload: { ...value.payload, prompt: "PRIVATE_CANARY" } } as any); } },
    observe: () => ({ process: "suspended", maintenance: "none" }),
    schedule: (tick, ms) => { fire = tick; interval = ms; return () => { cancelled = true; }; } });
  heartbeat.start(); expect(interval).toBe(60000); fire(); fire(); fire();
  release(); await heartbeat.stop();
  expect(cancelled).toBe(true); expect(sent).toBe(1);
  const file = await readFile(join(directory, "heartbeat.json"), "utf8");
  expect(file).not.toContain("PRIVATE_CANARY"); expect(JSON.parse(file).payload.agentState).toBe("asleep");
  expect(agentState({ process: "running", maintenance: "planned" })).toBe("maintenance");
  expect(() => agentState({ process: "unknown", maintenance: "none" } as any)).toThrow("health_unknown");
});
