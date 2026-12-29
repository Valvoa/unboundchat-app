// SPDX-License-Identifier: MIT
import { expect } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { canonical, hex, random } from "../../src/e2e/crypto";

// Dynamic imports keep Worker ambient declarations outside the connector's TS program.
const { MailboxTransport } = await import(new URL("../../../relay/src/mailbox/transport.ts", import.meta.url).href);
const { Mailbox } = await import(new URL("../../../relay/src/mailbox/mailbox.ts", import.meta.url).href);
const { MemoryMailboxStorage } = await import(new URL("../../../relay/src/mailbox/storage.ts", import.meta.url).href);
const { DeviceKeyAuthProvider } = await import(new URL("../../../relay/src/mailbox/auth.ts", import.meta.url).href);
const { PairingMailbox } = await import(new URL("../../../relay/src/mailbox/pairing.ts", import.meta.url).href);
const { AddAutoRendezvous } = await import(new URL("../../../relay/src/mailbox/add-auto.ts", import.meta.url).href);
const { AddCodeRendezvous } = await import(new URL("../../../relay/src/mailbox/add-code.ts", import.meta.url).href);
const { MailboxError } = await import(new URL("../../../relay/src/mailbox/wire.ts", import.meta.url).href);
const { deviceAddressKeys, preparedDeviceAddress, requestDeviceAddress } = await import(new URL("../../../relay/src/mailbox/add-code-address.ts", import.meta.url).href);
/** The relay's synthetic test abuse key (relay/vitest.config.ts). */
const RELAY_ABUSE_KEY = "fake-test-abuse-key-that-is-at-least-32-bytes";

function hostedTls(dir: string) {
  const keyPath = join(dir, "key.pem"), certPath = join(dir, "cert.pem"), requestPath = join(dir, "request.pem");
  // req -x509 starts validity at signing time. Bun's TLS verifier can still
  // have a pre-spawnSync loop timestamp when key generation crosses a second.
  // Cover that bounded skew without disabling verification or retrying errors.
  const issued = new Date().getTime();
  const date = (ms: number) => new Date(ms).toISOString().replace(/[-:]/g, "").replace(/T/, "").replace(/\.\d{3}Z$/, "Z");
  writeFileSync(join(dir, "index.txt"), "");
  writeFileSync(join(dir, "serial"), "01\n");
  writeFileSync(join(dir, "openssl.cnf"), `[ca]
default_ca = local
[local]
database = index.txt
new_certs_dir = .
serial = serial
default_md = sha256
policy = subject
x509_extensions = server
[subject]
commonName = supplied
[server]
subjectAltName = IP:127.0.0.1
basicConstraints = critical,CA:TRUE
keyUsage = critical,digitalSignature,keyEncipherment,keyCertSign
extendedKeyUsage = serverAuth
`);
  try {
    const generated = Bun.spawnSync(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", keyPath, "-out", requestPath, "-subj", "/CN=127.0.0.1"], { stdout: "ignore", stderr: "ignore", timeout: 10000 });
    expect(generated.exitCode).toBe(0);
    const signed = Bun.spawnSync(["openssl", "ca", "-selfsign", "-batch", "-notext", "-config", "openssl.cnf", "-keyfile", keyPath, "-in", requestPath, "-out", certPath, "-startdate", date(issued - 60000), "-enddate", date(issued + 86400000)], { cwd: dir, stdout: "ignore", stderr: "ignore", timeout: 10000 });
    expect(signed.exitCode).toBe(0);
    return { cert: readFileSync(certPath, "utf8"), key: readFileSync(keyPath, "utf8") };
  } catch (error) { rmSync(dir, { recursive: true, force: true }); throw error; }
}

/** Only the socket/HTTP host is doubled; admission, storage and blob authority are real relay code. */
export function hostedMailbox(wakes = false, addCode = false, extension?: (socket: any, frame: any) => Promise<boolean>, addAuto = false) {
  const scratch = join(import.meta.dir, ".scratch"); mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "hosted-"));
  const tls = hostedTls(dir), { cert } = tls, storage = new MemoryMailboxStorage(), box = new Mailbox(storage), auth = new DeviceKeyAuthProvider(storage);
  const rendezvous = addAuto ? new AddAutoRendezvous(new MemoryMailboxStorage(), () => Date.now(), async () => lifecycle.wakeAddAutoWork()) : new AddCodeRendezvous(new MemoryMailboxStorage(), () => Date.now());
  const bootstrap = new PairingMailbox(storage), peers = new Set<any>();
  const frames: { endpoint: string; input: any; output: any }[] = [];
  const blobs: { endpoint: string; method: string; file: string; index: number }[] = [];
  let origin = "", pair: ((socket: any, frame: any) => void) | undefined;
  let pairFault: ((endpoint: string, input: any) => boolean) | undefined;
  let fault: ((endpoint: string, input: any) => any) | undefined;
  let blobFault: ((endpoint: string, method: string, file: string, index: number) => number | Response | undefined) | undefined;
  const server = Bun.serve<{ binding: string; pair_id?: string; endpoint: string; challenge: any; session?: string; connection?: string; wake?: boolean; codeNoticeReady?: boolean; chain: Promise<void> }>({
    hostname: "127.0.0.1", port: 0, tls,
    async fetch(request, server) {
      const url = new URL(request.url);
      if (url.pathname === "/e2e/v1") {
        const route = request.headers.get("unbound-route");
        const { binding, endpoint, pair_id } = route ? JSON.parse(Buffer.from(route, "base64url").toString()) : Object.fromEntries(url.searchParams);
        const challenge = pair_id ? null : await auth.challenge(origin, binding, endpoint);
        if (server.upgrade(request, { data: { binding, ...(pair_id ? { pair_id } : {}), endpoint, challenge, chain: Promise.resolve() } })) return;
      }
      if (addCode && url.pathname.startsWith("/e2e/v6/add-code/")) {
        if (url.pathname.endsWith("/fetch") || url.pathname.endsWith("/ticket")) {
          try {
            const input = JSON.parse(await request.text());
            // As the gateway does for a request without cf-connecting-ip: the
            // keyed missing-address name, shared with the member sockets.
            const keys = deviceAddressKeys({ RELAY_ABUSE_KEY }), ip = await preparedDeviceAddress(rendezvous, keys, await requestDeviceAddress(keys, null));
            const output = url.pathname.endsWith("/fetch") ? await rendezvous.fetch(input, ip) : await rendezvous.ticket(input, origin, ip);
            return Response.json(output, { headers: { "cache-control": "no-store" } });
          } catch (error) {
            if (!(error instanceof MailboxError)) throw error;
            return Response.json({ error: (error as any).code }, { status: (error as any).status });
          }
        }
        return lifecycle.fetch(request);
      }
      const match = /^\/e2e\/v1\/blobs\/([^/]+)\/([^/]+)\/(\d+)$/.exec(url.pathname);
      if (match) {
        const proof = JSON.parse(Buffer.from(request.headers.get("authorization")!.slice("UnboundBlob ".length), "base64url").toString());
        const bytes = request.method === "PUT" ? new Uint8Array(await request.arrayBuffer()) : undefined;
        blobs.push({ endpoint: proof.body.endpoint, method: request.method, file: match[2]!, index: Number(match[3]) });
        const status = blobFault?.(proof.body.endpoint, request.method, match[2]!, Number(match[3]));
        if (status) return typeof status === "number" ? new Response(null, { status }) : status;
        const result = await box.blob(proof, request.method, origin, match[1], match[2], Number(match[3]), bytes);
        return new Response(result, { status: 200 });
      }
      return new Response(null, { status: 404 });
    },
    websocket: {
      open(socket) { peers.add(socket); if (socket.data.challenge) socket.send(canonical({ type: "challenge", body: socket.data.challenge })); },
      message(socket, message) {
        socket.data.chain = socket.data.chain.then(async () => {
          const input = JSON.parse(String(message));
          const captured = { endpoint: socket.data.endpoint, input, output: undefined as any };
          frames.push(captured);
          let output: any;
          try {
            // Component tests may supply the normative peer for a new extension
            // while the real ordinary admission/receipt host stays unchanged.
            if (socket.data.session && await extension?.(wrap(socket), input)) return;
            if (addCode && (addAuto && input.type === "pair" || input.type.startsWith("add_auto_") || input.type.startsWith("add_code_") || input.type === "add_terminal_fetch")) {
              await lifecycle.message(wrap(socket), String(message)); return;
            }
            if (input.type === "pair" && !pair) {
              if (pairFault?.(socket.data.endpoint, input)) return;
              const data = socket.data, list = box.currentList();
              const connector = !!data.session && box.session(data.session).endpoint === list.body.connector.id;
              if (!connector) expect(input.pair_id).toBe(data.pair_id);
              const frame = await bootstrap.publish(input, data.binding, data.endpoint, list, connector);
              captured.output = frame;
              for (const peer of peers) if (peer.data.endpoint === frame.envelope.header.recipients[0].id &&
                  (peer.data.pair_id === frame.pair_id || peer.data.session && (list.body.devices.some((d: any) => d.id === peer.data.endpoint) || peer.data.endpoint === list.body.connector.id))) peer.send(canonical(frame));
              return;
            }
            if (!socket.data.challenge) { pair!(socket, input); return; }
            if (!socket.data.session) {
              const session = await box.authenticate(input, hex(random(16)), origin, auth); socket.data.session = session.id; socket.data.connection = session.connection;
              output = { type: "authenticated", session: session.id, expires: session.expires };
            } else {
              const session = socket.data.session;
              output = await fault?.(socket.data.endpoint, input);
              if (!output) switch (input.type) {
                case "add_code_subscribe": output = { type: "error", code: "unknown_operation" }; break;
                // This receipt-focused host deliberately models an old relay.
                // Production fan-out runs in the hosted cross-stack wake case.
                case "wake_subscribe": socket.data.wake = wakes; output = wakes ? { type: "wake_ready", extension: "mailbox_wake_v1" } : { type: "error", code: "unknown_operation" }; break;
                case "register": output = await box.register(session, input.list); break;
                case "lists": output = box.lists(session, input.after_epoch, input.limit); break;
                case "publish":
                  output = await box.publish(session, input.envelope);
                  for (const peer of peers) if (peer.data.wake && peer.data.endpoint === box.currentList().body.connector.id && peer.data.endpoint !== socket.data.endpoint)
                    peer.send(canonical({ extension: "mailbox_wake_v1", type: "wake", sender: socket.data.endpoint }));
                  break;
                case "fetch":
                  output = box.fetch(session, input.epoch, input.sender, input.after, input.limit);
                  // The doubled host bypasses lifecycle.frame for ordinary
                  // reads; record the same reader handoff as production.
                  socket.data.codeNoticeReady = true;
                  break;
                case "erase": output = box.erase(session, input.epoch, input.sender, input.through); break;
                case "blob_reserve": output = box.reserve(session, input.file_id, input.chunks, input.recipients); break;
                default: throw Error("fixture_unknown_operation");
              }
            }
          } catch (error) {
            if (!(error instanceof MailboxError)) throw error;
            output = { type: "error", code: (error as { code: string }).code };
          }
          captured.output = output;
          socket.send(canonical(output));
          if (output.type === "authenticated" && socket.data.endpoint === box.currentList()?.body.connector.id)
            for (const pending of bootstrap.pendingConnector(socket.data.binding, socket.data.endpoint)) socket.send(canonical(pending));
        });
      },
      close(socket) { if (addCode) lifecycle.close(wrap(socket)); peers.delete(socket); if (socket.data.session) box.close(socket.data.session); },
    },
  });
  origin = `https://127.0.0.1:${server.port}`;
  // Exercise the production lifecycle against the same storage and socket data.
  function wrap(socket: any) {
    return {
      readyState: socket.readyState,
      serializeAttachment: (attachment: unknown) => { socket.data.attachment = structuredClone(attachment); },
      deserializeAttachment: () => {
        // No saved address: device-code work uses the relay's missing-address bucket.
        return { ...socket.data.attachment, role: "mailbox", session: socket.data.session ?? null, connection: socket.data.connection, origin, challenge: socket.data.challenge,
          codeNoticeReady: socket.data.codeNoticeReady ?? socket.data.attachment?.codeNoticeReady,
          ...(socket.data.pair_id ? { pair: { binding: socket.data.binding, endpoint: socket.data.endpoint, id: socket.data.pair_id } } : {}) };
      },
      send: (data: string) => socket.send(data),
      close: (code: number, reason: string) => socket.close(code, reason),
    };
  }
  const lifecycle = new MailboxTransport(storage, {
    accept() {}, sockets: () => [...peers].map(wrap),
    alarm: async () => {}, sendWake: async () => true,
  }, addCode ? { TRUSTED_ADD_CODE_ENABLED: "true", RELAY_ABUSE_KEY, ...(addAuto ? { TRUSTED_ADD_AUTO_ENABLED: "true" } : {}), GATEWAY_RELAY: { getByName: () => ({
    async addAutoControl(expectedOrigin: string, binding: string, lease: any) {
      expect(expectedOrigin).toBe(origin); rendezvous.control(binding, lease); return { ok: true };
    },
    async addAutoReadAdmission() { return { ok: true }; },
    async addAutoMember(frame: any, principal: any, expectedOrigin: string) {
      try { return { ok: true, value: await rendezvous.member(frame, principal, expectedOrigin) }; }
      catch (error) { if (!(error instanceof MailboxError)) throw error; return { ok: false, code: (error as any).code, status: (error as any).status }; }
    },
    async addCodeReadAdmission(expectedOrigin: string, ip: string) {
      expect(expectedOrigin).toBe(origin);
      try { await rendezvous.verification(ip); return { ok: true }; }
      catch (error) { if (!(error instanceof MailboxError)) throw error; return { ok: false, code: (error as any).code, status: (error as any).status }; }
    },
    async addCodeMember(frame: any, principal: any, expectedOrigin: string) {
      try { return { ok: true, value: await rendezvous.member(frame, principal, expectedOrigin) }; }
      catch (error) { if (!(error instanceof MailboxError)) throw error; return { ok: false, code: (error as any).code, status: (error as any).status }; }
    },
  }) } } : {});

  return { box, storage, rendezvous, frames, blobs, cert, url: `${origin.replace("https:", "wss:")}/e2e/v1`,
    alarm: () => lifecycle.alarm(),
    pairFault(handler?: typeof pairFault) { pairFault = handler; },
    pairing(handler: NonNullable<typeof pair>) { pair = handler; },
    fault(handler?: typeof fault) { fault = handler; },
    blobFault(handler?: typeof blobFault) { blobFault = handler; },
    async close() { await server.stop(true); rmSync(dir, { recursive: true, force: true }); },
  };
}
