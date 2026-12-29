// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { createConnectorCore } from "../../src/core/index";
import { Hermes } from "./helpers";

test("boot readiness observes the current authenticated Hermes socket", async () => {
  const base = new URL("../../../build/p9-checks/", import.meta.url).pathname;
  mkdirSync(base, { recursive: true });
  const dir = mkdtempSync(join(base, "presence-")), events: boolean[] = [];
  const core = createConnectorCore({ transport: () => ({
    attach: () => {}, publish: () => {}, transient: () => {}, close: async () => {},
    hermesConnection: (_binding, connected) => events.push(connected),
  }) });
  const config = { dataDir: dir, listen: { host: "127.0.0.1", port: 0 } };
  const added = await core.createBinding(config, "main"), running = await core.startConnector(config);
  try {
    const identity = await (await fetch(running.listenUrl + new URL(added.hermesEnrollEnv!.GATEWAY_RELAY_IDP_TOKEN_URL!).pathname)).json() as { access_token: string };
    const credentials = await (await fetch(running.listenUrl + "/relay/enroll", { method: "POST", headers: { authorization: `Bearer ${identity.access_token}` }, body: JSON.stringify({ gatewayId: added.binding.id, enrollmentToken: added.enrollmentToken }) })).json() as { secret: string };
    expect(events).toEqual([]);
    const hermes = new Hermes(running.listenUrl, added.binding.id, credentials.secret);
    await hermes.next(); expect(events).toEqual([true]);
    hermes.ws.close();
    const until = Date.now() + 2000;
    while (events.length < 2 && Date.now() < until) await Bun.sleep(10);
    expect(events).toEqual([true, false]);
  } finally { await running.stop(); rmSync(dir, { recursive: true, force: true }); }
});
