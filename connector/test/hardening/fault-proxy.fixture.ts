// SPDX-License-Identifier: MIT
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { LocalMailbox, WssMailboxClient, type MailboxClient } from "../../src/e2e/mailbox";
import { startLocalMailbox } from "../../src/e2e/local-server";
import type { Envelope, Identity } from "../../src/e2e/wire";
import type { Fixture } from "./fixtures";

export type Fault = "normal" | "close_wss" | "drop_committed_reply" | "503" | "hang_reads" | "block_blobs" | "hold_send";

/** An actual loopback TLS proxy with explicit frame and HTTP fault modes.
 * Auth, commits, replay protection and blob validation run in LocalMailbox.
 */
export async function faultProxy(f: Fixture) {
  const key = join(f.dir, "proxy.key"), cert = join(f.dir, "proxy.crt");
  const generated = Bun.spawnSync(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-config", "/dev/null", "-keyout", key, "-out", cert, "-days", "1", "-subj", "/CN=127.0.0.1", "-addext", "subjectAltName=IP:127.0.0.1"], { stdout: "ignore", stderr: "ignore" });
  if (generated.exitCode !== 0) throw Error("fixture_tls_failed");
  const tls = { key: readFileSync(key, "utf8"), cert: readFileSync(cert, "utf8") };
  let mode: Fault = "normal", targetId: string | undefined, backend: ReturnType<typeof startLocalMailbox>;
  const messages: any[] = [], waiters = new Map<string, (message: any) => void>();
  const process = Bun.spawn(["node", join(import.meta.dir, "fault-proxy.node.mjs")], {
    serialization: "json",
    cwd: f.dir, env: { PATH: Bun.env.PATH!, NO_PROXY: "*" }, stdout: "ignore", stderr: "ignore",
    ipc(message) { const next = waiters.get(message.kind); if (next) { waiters.delete(message.kind); next(message); } else messages.push(message); },
  });
  // This bound is not the property under test because IPC acknowledges proxy readiness/configuration or the injected fault itself.
  const next = (kind: string): Promise<any> => {
    const index = messages.findIndex(message => message.kind === kind);
    if (index >= 0) return Promise.resolve(messages.splice(index, 1)[0]);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { waiters.delete(kind); reject(Error("fault_proxy_timeout")); }, 90_000);
      waiters.set(kind, message => { clearTimeout(timer); resolve(message); });
    });
  };
  process.send({ kind: "init", key, cert });
  let ready: any;
  try { ready = await next("ready"); }
  catch (error) { process.kill("SIGKILL"); await process.exited; throw error; }
  const origin = `https://127.0.0.1:${ready.port}`;
  let mailbox = new LocalMailbox(f.mailboxDb, origin);
  const start = () => startLocalMailbox({ mailbox, port: 0, tls, route: request => JSON.parse(Buffer.from(request.headers.get("unbound-route")!, "base64url").toString()) });
  backend = start();
  const configure = async () => { process.send({ kind: "configure", mode, targetId, port: backend.port }); await next("configured"); };
  try { await configure(); }
  catch (error) { process.kill("SIGKILL"); await process.exited; await backend.stop(true); throw error; }
  return {
    url: `${origin.replace("https:", "wss:")}/e2e/v1`, cert: tls.cert,
    async mode(value: Fault, id?: string) { mode = value; targetId = id; await configure(); },
    connect(identity: Identity = f.self) { return WssMailboxClient.connect(`${origin.replace("https:", "wss:")}/e2e/v1`, f.binding, identity, undefined, tls.cert); },
    receiptBarrier(client: WssMailboxClient): MailboxClient {
      let receipt: Promise<{ frame: any } | { error: unknown }> | undefined;
      return {
        publishReceipts: true,
        async send(frame) {
          if (frame.type !== "publish" || !["close_wss", "drop_committed_reply"].includes(mode)) throw Error("fixture_expected_receipt_fault");
          await client.send(frame);
          // The transport's short receipt timer starts after send(). Observe
          // real TLS admission/close first; preserve its result for receive().
          // Capturing rejection here also keeps a pending close observed.
          receipt = client.receive().then(frame => ({ frame }), error => ({ error }));
          if (mode === "drop_committed_reply" && (frame.envelope as Envelope).header.id === targetId) {
            const dropped = await next("reply_dropped");
            if (dropped.id !== targetId) throw Error("fixture_wrong_dropped_reply");
          } else await receipt;
        },
        async receive() {
          if (!receipt) throw Error("fixture_missing_receipt");
          const result = await receipt; receipt = undefined;
          if ("error" in result) throw result.error;
          return result.frame;
        },
        close: () => client.close(),
      };
    },
    async restartBackend() { process.send({ kind: "disconnect" }); await next("disconnected"); await backend.stop(true); mailbox = new LocalMailbox(f.mailboxDb, origin); backend = start(); await configure(); },
    async close() {
      process.send({ kind: "stop" });
      const timer = setTimeout(() => process.kill("SIGKILL"), 5000);
      try { if (await process.exited !== 0) throw Error("fault_proxy_cleanup_failed"); }
      finally { clearTimeout(timer); await backend.stop(true); }
    },
  };
}
