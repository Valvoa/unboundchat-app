// SPDX-License-Identifier: MIT
// Private line-delimited IPC for the production Dart controller. No external
// sockets: the actual relay, installer configuration and boot state run here.
import { createInterface } from "node:readline";
import { timingSafeEqual } from "node:crypto";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { Database } from "bun:sqlite";
import { BootPairingMailbox } from "../../relay/src/mailbox/boot-pairing";
import { BootAllocationGrants } from "../../relay/src/mailbox/boot-grants";
import { MemoryMailboxStorage } from "../../relay/src/mailbox/storage";
import { DeviceKeyAuthProvider } from "../../relay/src/mailbox/auth";
import { Mailbox } from "../../relay/src/mailbox/mailbox";
import { runCli } from "../../connector/src/cli/main";
import { DeliveryStore } from "../../connector/src/core/store";
import { HostedE2ERuntime } from "../../connector/src/e2e/hosted-runtime";
import { decodeManualPairingCode } from "../../connector/src/e2e/manual-code";
import { BootPairingSession } from "../../connector/src/e2e/boot-pairing";
import { E2EStore } from "../../connector/src/e2e/store";
import { loadIdentity } from "../../connector/src/e2e/pairing";
import { C, cat, hex, random, sign } from "../../connector/src/e2e/crypto";
import { domain } from "../../connector/src/e2e/wire";

// Relay diagnostics must not share the framed RPC stdout channel.
console.log = console.info = console.warn = console.error = (value: unknown) => {
  logs.push(typeof value === "string" ? value : "bridge_diagnostic");
};
Object.defineProperty(crypto.subtle, "timingSafeEqual", { value: timingSafeEqual });
const state = new MemoryMailboxStorage();
const relay = new BootPairingMailbox(state);
const grants = new BootAllocationGrants(new MemoryMailboxStorage());
const origin = "https://mailbox.example";
const logs: string[] = [];
let core: DeliveryStore | undefined, db: Database | undefined, store: E2EStore | undefined;
let session: BootPairingSession | undefined;
let self: ReturnType<typeof loadIdentity> | undefined;
let binding = "";
let token = "";
let bootSecret = "", pairingCode = "";
async function request(operation: string, body: unknown): Promise<any> {
  return relay.request({ extension: "boot_pairing_v1", operation, body }, origin, async (scope, grant) => {
    const account = "synthetic-dart-manual-account";
    return grant === undefined ? { account, candidateHash: "", ...grants.mint({ ...scope, account }) }
      : { account, candidateHash: await grants.consume({ ...scope, account }, grant) };
  });
}
try {
  process.stdout.write(JSON.stringify({ ready: true }) + "\n");
  for await (const line of createInterface({ input: process.stdin })) {
    const message = JSON.parse(line);
    let stage = "relay_request";
    try {
      const result = await request(message.operation, message.body);
      if (message.operation === "grant") token = result.candidate_token;
      if (message.operation === "server") {
        stage = "connector_install";
        binding = message.binding;
        pairingCode = message.code;
        bootSecret = (await decodeManualPairingCode(pairingCode)).secret;
        const http = (async (url, init) => {
          if (String(url) !== `${origin}/e2e/v1?binding=${binding}`) throw Error("wrong_origin");
          const frame = JSON.parse(Buffer.from(init!.body as Uint8Array).toString("utf8"));
          return Response.json(await request(frame.operation, frame.body));
        }) as typeof fetch;
        // This is the same install entry point called by verified install.sh.
        const code = await runCli(["install", "--user", "--code", message.code], {
          home: message.home, request: http,
          execute: async () => ({ code: 0, stdout: "" }),
          stdout: s => logs.push(s), stderr: s => logs.push(s),
        });
        if (code !== 0) throw Error("install_failed");
        const config = JSON.parse(readFileSync(join(message.home, ".config/unbound-connector/config.json"), "utf8"));
        const bootPairFile = join(config.dataDir, "boot-pair.json");
        stage = "connector_boot_import";
        core = new DeliveryStore(config.dataDir);
        const runtime = await HostedE2ERuntime.start({ ...config, bootPairFile }, core);
        if (runtime.pairingStatus(binding).state !== "pending") throw Error("boot_import_failed");
        await runtime.close();
        if (existsSync(bootPairFile)) throw Error("boot_input_retained");
        stage = "connector_announce";
        db = new Database(join(config.dataDir, "delivery.sqlite"));
        store = new E2EStore(db, readFileSync(join(config.dataDir, "e2e-wrapping.key")));
        self = loadIdentity(store, binding);
        session = new BootPairingSession(store, self, binding, event => logs.push(event));
        await request("announce", { connector: self.device, envelope: session.announce(message.body), candidate_token: token });
      }
      if (message.operation === "select") {
        stage = "connector_receipt";
        if (!session || !self) throw Error("missing_session");
        const receipt = session.receive(message.body.envelope);
        stage = "mailbox_authentication";
        const auth = new DeviceKeyAuthProvider(state), mailbox = new Mailbox(state);
        const challenge = await auth.challenge(origin, binding, self.device.id);
        const signature = hex(sign(self.signing, cat(domain("transport-auth"), C(challenge))));
        const authenticated = await mailbox.authenticate({ type: "auth", provider: "device-key", challenge, token: null, signature }, hex(random(16)), origin, auth);
        stage = "mailbox_registration";
        await mailbox.register(authenticated.id, store!.get(binding, "list")!);
        stage = "relay_result";
        await request("result", { envelope: receipt });
        if (session.state().secret !== null) throw Error("secret_retained");
      }
      stage = "privacy_check";
      if ([pairingCode, bootSecret, token].some(value => value && logs.join().includes(value))) throw Error("secret_logged");
      process.stdout.write(JSON.stringify({ result }) + "\n");
    } catch (error) {
      process.stdout.write(JSON.stringify({ error: "manual_bridge_failed", stage }) + "\n");
    }
  }
} finally { store?.destroy(); db?.close(); core?.close(); }
