// SPDX-License-Identifier: MIT
import { env } from "cloudflare:test";
import { expect, test, vi } from "vitest";
import { verifyAccountRequest } from "../src/auth";
import { MailboxAccountAuthority } from "../src/mailbox/account-authority";
import { MemoryMailboxStorage } from "../src/mailbox/storage";
import { MailboxTransport } from "../src/mailbox/transport";
import { C, canonical, digest, type AuthChallenge } from "../src/mailbox/wire";
import { SocketDriver } from "./helpers";
import { fixture, signature, type Identity } from "./mailbox-fixture";

const origin = "https://relay.test";
const fixtureOrigin = "https://supabase.invalid";

interface Actor { token: string; session: string }
interface Run { account: string; root: Actor; peer: Actor }
const bridge = (env as Env & { MAILBOX_AUTH_DRILL_BRIDGE: Fetcher }).MAILBOX_AUTH_DRILL_BRIDGE;

async function transition(action: string): Promise<Response> {
  const result = await bridge.fetch(`${fixtureOrigin}/control/${action}`, { method: "POST" });
  expect(result.status).toBe(200);
  return result;
}

test("native global and per-device revocation fence signed Mailbox reconnects", async t => {
  const fetch = vi.spyOn(globalThis, "fetch").mockImplementation(async (input, init) => {
    const url = new URL(String(input));
    if (url.origin !== fixtureOrigin) throw new Error("Foreign drill request");
    return bridge.fetch(new Request(url, init));
  });
  const logs = vi.spyOn(console, "log").mockImplementation(() => {});
  const clients: SocketDriver[] = [];
  t.onTestFinished(() => {
    for (const client of clients) client.close();
    fetch.mockRestore();
    logs.mockRestore();
  });
  const relayEnv = { ...env, UNBOUND_SUPABASE_SECRET_KEY: "synthetic-bridge-key", MAILBOX_ACCOUNT_ADMISSION_FENCE: "on" };

  for (const mode of ["global", "root"]) {
    const run = await (await transition(`begin-${mode}`)).json<Run>();
    const f = await fixture({ admin: ["a"] }), store = new MemoryMailboxStorage();
    const sockets: WebSocket[] = [];
    const transport = new MailboxTransport(store, {
      accept(socket) { socket.accept(); sockets.push(socket); },
      sockets: () => sockets, async alarm() {}, async sendWake() { return true; },
    }, relayEnv);
    transport.box.provision({ binding: f.binding, connector: f.connector.device,
      expires: Date.now() + 600000, accountId: run.account });

    async function connect(device: Identity, token: string | null = null) {
      const upgrade = await transport.fetch(new Request(`${origin}/e2e/v1?binding=${f.binding}&endpoint=${device.device.id}`,
        { headers: { upgrade: "websocket" } }));
      expect(upgrade.status).toBe(101);
      if (!upgrade.webSocket) throw new Error("Missing drill WebSocket");
      upgrade.webSocket.accept();
      const client = new SocketDriver(upgrade.webSocket), server = sockets.at(-1)!;
      clients.push(client);
      const { body: challenge } = await client.next() as { body: AuthChallenge };
      const send = (frame: unknown) => transport.message(server, canonical(frame));
      await send({ type: "auth", provider: token ? "supabase" : "device-key",
        token, challenge, signature: await signature(device.signing, "transport-auth", challenge) });
      return { client, send,
        outcome: await Promise.race([client.next().catch(() => client.closed()), client.closed()]) };
    }

    // Prepare the root and a signed roster as fixture inputs. The actual
    // reconnects below go through the transport's ordinary signed challenge.
    const setup = { binding: f.binding, owner_key: f.list.body.owner_key, device: f.a.device };
    const proof = await verifyAccountRequest(new Request(fixtureOrigin,
      { headers: { authorization: `Bearer ${run.root.token}` } }), relayEnv);
    expect(proof.ok).toBe(true);
    if (!proof.ok || !proof.account.sessionId) throw new Error("Missing fixture root session");
    await new MailboxAccountAuthority(store, relayEnv).pinBoot(f.binding, await digest(C(setup)),
      setup.owner_key, f.a.device, { accountId: proof.account.accountId, sessionId: proof.account.sessionId });

    const connector = await connect(f.connector);
    expect(connector.outcome).toMatchObject({ type: "authenticated" });
    await connector.send({ type: "register", list: f.list });
    await connector.client.closed();
    store.put("boot:route", { setup, selected: "fixture", account: run.account, connector: f.connector.device });

    const failed = await connect(f.b, run.peer.token);
    expect(failed.outcome).toMatchObject({ code: 4401, reason: "temporarily_unavailable" });
    const admitted = await connect(f.b, run.peer.token);
    expect(admitted.outcome).toMatchObject({ type: "authenticated" });
    expect((await connect(f.a)).outcome).toMatchObject({ type: "authenticated" });

    await transition(mode === "global" ? "global-then-local" : "revoke-root");
    expect((await connect(f.a)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
    if (mode === "global") {
      expect((await connect(f.b)).outcome).toMatchObject({ code: 4401, reason: "account_rejected" });
    } else {
      await admitted.send({ type: "lists", after_epoch: 0, limit: 1 });
      expect(await admitted.client.next()).toMatchObject({ type: "list_batch" });
      expect((await connect(f.b)).outcome).toMatchObject({ type: "authenticated" });
    }
    const records = JSON.stringify(logs.mock.calls);
    expect(records).toContain('"reason":"account_rejected"');
    expect(records).toContain("cloud.mailbox_account_authority.failed");
    for (const token of [run.root.token, run.peer.token]) {
      if (records.includes(token) || JSON.stringify(store.scan("", 128)).includes(token)) {
        throw new Error("Bearer escaped into drill diagnostics or storage");
      }
    }
  }
});
