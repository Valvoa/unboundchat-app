// SPDX-License-Identifier: MIT
// Private line-delimited IPC. All identities are from synthetic protocol vectors.
import { timingSafeEqual } from "node:crypto";
import { Database } from "bun:sqlite";
import { createInterface } from "node:readline";
import { LocalMailbox } from "../../connector/src/e2e/mailbox";
import { publicKey, sign, unhex } from "../../connector/src/e2e/crypto";
import { DeviceKeyAuthProvider, type Registry } from "../../relay/src/mailbox/auth";
import { MemoryMailboxStorage } from "../../relay/src/mailbox/storage";
import { MailboxTransport, type MailboxHost } from "../../relay/src/mailbox/transport";
import { C, canonical, digest, hex, randomHex, signingBytes } from "../../relay/src/mailbox/wire";
import vector from "../fixtures/protocol/e2e-v1.json";

Object.defineProperty(crypto.subtle, "timingSafeEqual", { value: timingSafeEqual });
console.log = console.info = console.warn = console.error = () => {};

const origin = "https://mailbox.example";
const store = new MemoryMailboxStorage();
const { list, keys } = vector;
const { binding, connector, devices } = list.body;
type Peer = {
  socket: WebSocket;
  frames: string[];
  closes: number[];
  session?: string;
};
const peers = new Map<string, Peer>();
let rotation: Promise<void> | undefined;
let savedRegistry: Registry | undefined;
let committed: (() => void) | undefined;
let resumeSweep: (() => void) | undefined;
const host: MailboxHost = {
  accept() {},
  sockets: () => [...peers.values()].map(peer => peer.socket),
  async alarm() {},
  async sendWake() { return true; },
  budget: () => ({
    async devices() {},
    async reserve() {},
    assertGrowth() {},
    async deviceMutation<T>(work: () => Promise<T>) { return work(); },
    async run<T>(_bytes: number, work: () => Promise<T>): Promise<T> {
      const result = await work();
      if (committed) {
        const resume = new Promise<void>(resolve => { resumeSweep = resolve; });
        committed();
        committed = undefined;
        await resume;
      }
      return result;
    },
  }) as ReturnType<NonNullable<MailboxHost["budget"]>>,
};
const relay = new MailboxTransport(store, host, {} as ConstructorParameters<typeof MailboxTransport>[2]);

async function challenge(name: string, endpoint: string) {
  const body = await new DeviceKeyAuthProvider(store).challenge(origin, binding, endpoint);
  let attachment: unknown = { role: "mailbox", connection: randomHex(16), origin, challenge: body, session: null };
  const frames: string[] = [], closes: number[] = [];
  const socket = {
    readyState: 1,
    deserializeAttachment: () => structuredClone(attachment),
    serializeAttachment: (next: unknown) => { attachment = structuredClone(next); },
    send(wire: string) {
      if (this.readyState !== 1) throw Error("server_socket_closed");
      frames.push(wire);
    },
    close(code: number) {
      if (this.readyState === 1) closes.push(code);
      this.readyState = 3;
    },
  } as unknown as WebSocket;
  peers.set(name, { socket, frames, closes });
  return body;
}

async function prove(name: string, endpoint: string, seed: string) {
  const body = await challenge(name, endpoint);
  const proof = {
    type: "auth", provider: "device-key", challenge: body, token: null,
    signature: hex(sign(unhex(seed), signingBytes("transport-auth", body))),
  };
  const exchange = await frame(name, canonical(proof));
  const auth = JSON.parse(exchange.frames[0] ?? "{}");
  if (auth.type === "authenticated") peers.get(name)!.session = auth.session;
  return {
    ...exchange,
    proof: {
      ...proof, signature: `generated:${proof.signature.length}`,
      challenge: {
        ...body, issued: "generated", expires: "generated",
        nonce: `generated:${body.nonce.length}`,
      },
    },
  };
}

async function frame(name: string, wire: string) {
  const peer = peers.get(name);
  if (!peer || peer.socket.readyState !== 1) throw Error("server_socket_closed");
  await relay.message(peer.socket, wire);
  return { frames: peer.frames.splice(0), closes: peer.closes.splice(0) };
}

async function blobRoundTrip(peer: string, endpoint: string) {
  const file = "42".repeat(16);
  const reserve = canonical({
    type: "blob_reserve", file_id: file, chunks: 1,
    recipients: devices.map(device => device.id),
  });
  const reserved = await frame("connector", reserve);
  if (reserved.frames[0] !== '{"type":"blob_reserved"}')
    throw Error(`blob_reserve_failed: ${JSON.stringify(reserved)}`);
  const trace = [`connector send ${reserve}`];
  const path = `/e2e/v1/blobs/${binding}/${file}/0`;
  const bytes = new Uint8Array(65552).fill(21);
  for (const method of ["PUT", "GET"]) {
    const writer = method === "PUT";
    const name = writer ? "connector" : peer;
    const seed = writer ? keys.connector_sign_seed
      : keys.devices[devices.findIndex(device => device.id === endpoint)]!.sign_seed;
    const body = {
      v: 1, session: peers.get(name)!.session!, origin, binding,
      endpoint: writer ? connector.id : endpoint,
      epoch: 1, method, file_id: file, index: 0,
      digest: writer ? await digest(bytes) : "00".repeat(32),
      nonce: randomHex(32), expires: Date.now() + 50000,
    };
    const signature = hex(sign(unhex(seed), signingBytes("blob-auth", body)));
    const authorization = `UnboundBlob ${Buffer.from(canonical({ body, signature })).toString("base64url")}`;
    const response = await relay.fetch(new Request(origin + path, {
      method, headers: { authorization }, ...(writer ? { body: bytes } : {}),
    }));
    if (response.status !== (writer ? 201 : 200))
      throw Error(`blob_${method}_failed: ${response.status} ${await response.text()}`);
    if (!writer && !timingSafeEqual(bytes, new Uint8Array(await response.arrayBuffer())))
      throw Error("blob_round_trip_mismatch");
    trace.push(`${name} ${method} ${path} ${canonical({
      body: { ...body, session: "generated", nonce: "generated", expires: "generated" },
      signature: `generated:${signature.length}`,
    })} -> ${response.status}`);
  }
  return trace;
}

function embeddedChallengeCeiling() {
  const db = new Database(":memory:");
  let now = 1;
  try {
    const mailbox = new LocalMailbox(db, "https://127.0.0.1", () => now);
    mailbox.provision({ binding, connector, expires: now + 300000 });
    for (let i = 0; i < 1024; i++) mailbox.challenge(binding, connector.id);
    let refusal: string | undefined;
    try {
      mailbox.challenge(binding, connector.id);
    } catch (error) {
      refusal = error instanceof Error ? error.message : String(error);
    }
    now += 60000;
    const recovered = mailbox.challenge(binding, connector.id);
    return { refusal, recovered: recovered.endpoint === connector.id };
  } finally {
    db.close();
  }
}

async function setup() {
  relay.box.provision({ binding, connector, expires: Date.now() + 300000 });
  const admission = await prove("connector", connector.id, keys.connector_sign_seed);
  if (JSON.parse(admission.frames[0] ?? "{}").type !== "authenticated")
    throw Error(`connector_admission_failed: ${JSON.stringify(admission)}`);
  const session = JSON.parse(admission.frames[0]!).session as string;
  await relay.box.register(session, list);
  await prove("connector", connector.id, keys.connector_sign_seed);
}

async function rotate(retainedKey?: { key_id: string; enc_key: string }) {
  const rotateKey = <T extends { key_id: string; enc_key: string }>(device: T): T => ({
    ...device, key_id: randomHex(16), enc_key: randomHex(32),
  });
  const unsigned = {
    signer: "owner",
    body: {
      ...list.body, epoch: 2, previous: await digest(C(list)),
      connector: {
        ...rotateKey(connector),
        enc_key: hex(publicKey("X25519", new Uint8Array(32).fill(42))),
      },
      devices: devices.slice(1).map((device, index) =>
        retainedKey && index === 0 ? { ...device, ...retainedKey } : rotateKey(device)),
    },
  };
  const successor = {
    ...unsigned,
    signature: hex(sign(unhex(keys.owner_seed), signingBytes("device-list", unsigned))),
  };
  const paused = new Promise<void>(resolve => { committed = resolve; });
  const registration = frame("connector", canonical({ type: "register", list: successor }));
  rotation = registration.then(() => {});
  const premature = await Promise.race([paused, registration]);
  if (!resumeSweep || relay.box.currentList()?.body.epoch !== 2)
    throw Error(`rotation_not_committed: ${JSON.stringify(premature)}`);
  return successor;
}

try {
  await setup();
  for await (const line of createInterface({ input: process.stdin })) {
    try {
      const request = JSON.parse(line);
      let result: unknown;
      switch (request.operation) {
        case "connect": {
          const index = devices.findIndex(device => device.id === request.endpoint);
          if (index < 0) throw Error("unknown_endpoint");
          result = await prove(request.peer, request.endpoint, keys.devices[index]!.sign_seed);
          break;
        }
        case "frame": result = await frame(request.peer, request.wire); break;
        case "blob_round_trip": result = await blobRoundTrip(request.peer, request.endpoint); break;
        case "rotate": result = await rotate(request.retainedKey); break;
        case "registry_down":
          savedRegistry = store.get<Registry>("registry");
          store.delete("registry");
          result = null;
          break;
        case "registry_up":
          if (!savedRegistry) throw Error("no_saved_registry");
          store.put("registry", savedRegistry);
          result = null;
          break;
        case "embedded_ceiling": result = embeddedChallengeCeiling(); break;
        case "release":
          resumeSweep?.();
          await rotation;
          result = Object.fromEntries([...peers].map(([id, peer]) => [id, peer.closes.splice(0)]));
          break;
        case "admission": {
          const url = new URL("/e2e/v1", origin);
          url.search = new URLSearchParams({ binding, endpoint: request.endpoint }).toString();
          const response = await relay.fetch(new Request(url, { headers: { upgrade: "websocket" } }));
          result = { status: response.status, body: await response.json() };
          break;
        }
        default: throw Error("unknown_operation");
      }
      process.stdout.write(JSON.stringify({ result }) + "\n");
    } catch (error) {
      process.stdout.write(JSON.stringify({ error: String(error) }) + "\n");
    }
  }
} finally {
  resumeSweep?.();
  await rotation;
}
