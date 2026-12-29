// SPDX-License-Identifier: MIT
import { expect } from "bun:test";
import { Database } from "bun:sqlite";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { join, resolve } from "node:path";
import { capabilities } from "../core/helpers";
import { stockHermesTest } from "../helpers/stock-hermes";
import { approvalTransport } from "../helpers/approval-harness";
import { createConnectorCore } from "../../src/core/index";
import { HermesFixtureEvents } from "../support/hermes-boundary";

for (const boundary of ["admission_before_commit", "admission_after_commit", "user_saved", "assistant_saved", "tool_saved", "final_saved", "ack_before_send", "ack_after_send", "effect_before_save", "effect_after_commit", "reply_before_send", "reply_after_send"]) {
  stockHermesTest(`F_Hermes_SIGKILL_${boundary}: accepted input remains accounted for and effect_count(actionId) <= 1`, async ({ python, upstream }) => {
    const started = performance.now(), phases: Record<string, number> = {};
    let waitingFor: string | null = null;
    let previous = started;
    const phase = (name: string) => { const now = performance.now(); phases[name] = Math.round(now - previous); previous = now; waitingFor = null; };
    const parent = join(import.meta.dir, ".scratch"); mkdirSync(parent, { recursive: true });
    const root = mkdtempSync(join(parent, "hermes-"));
    for (const name of ["h", "home", "tmp", "config", "cache", "runtime"]) mkdirSync(join(root, name), { mode: 0o700 });
    let h!: Awaited<ReturnType<typeof approvalTransport>>;
    const core = createConnectorCore({ async transport(store) { h = await approvalTransport(store); return h.transport; } });
    const config = { dataDir: join(root, "connector"), hermes: { profileHomes: { default: join(root, "h") } }, listen: { host: "127.0.0.1", port: 0 } };
    const created = await core.createBinding(config, "default"), running = await core.startConnector(config);
    const credentials: any = await (await fetch(running.listenUrl + "/relay/enroll", { method: "POST", body: JSON.stringify({ gatewayId: created.binding.id, enrollmentToken: created.enrollmentToken }) })).json();
    const actionId = crypto.randomUUID();
    const until = async <T>(read: () => T, predicate: (value: T) => boolean, code: string) => {
      waitingFor = code;
      // This bound is not the property under test because the admission row/ledger outcome, not recovery latency, accounts for accepted input.
      const deadline = performance.now() + 90_000;
      while (performance.now() < deadline) { const value = read(); if (predicate(value)) return value; await Bun.sleep(10); }
      throw Error(code);
    };
    let child: ReturnType<typeof spawn> | undefined, db: Database | undefined;
    function spawn(armed: boolean) {
      const process = Bun.spawn([python, "-B", resolve(import.meta.dir, "hermes-kill.fixture.py")], { cwd: root, stdin: "pipe", stdout: "pipe", stderr: "pipe", env: {
        PATH: "/usr/bin:/bin", HOME: join(root, "home"), TMPDIR: join(root, "tmp"), HERMES_HOME: join(root, "h"), UNBOUND_APPROVAL_RUNTIME: root,
        XDG_CONFIG_HOME: join(root, "config"), XDG_CACHE_HOME: join(root, "cache"), XDG_RUNTIME_DIR: join(root, "runtime"),
        PYTHONPATH: [upstream, Bun.env.UNBOUND_TEST_HERMES_SITE_PACKAGES].filter(Boolean).join(":"), PYTHONDONTWRITEBYTECODE: "1", PYTHONUNBUFFERED: "1", NO_PROXY: "*", OPENAI_API_KEY: "synthetic-loopback-only", HERMES_TELEMETRY_ENABLED: "false",
      } });
      const stderr = new Response(process.stderr).text();
      process.stdin.write(JSON.stringify({ bootstrap: "native", boundary: armed ? boundary : "disabled", actionId, env: { GATEWAY_RELAY_ID: credentials.gatewayId, GATEWAY_RELAY_SECRET: credentials.secret, GATEWAY_RELAY_URL: running.listenUrl } }) + "\n");
      return { process, stderr, events: new HermesFixtureEvents(process.stdout) };
    }
    // This bound is not the property under test because ready/boundary lines prove ordering before SIGKILL regardless of Python import time.
    async function ready(name: string) {
      waitingFor = name;
      expect(await child!.events.next("stock_fixture_ready_missing", 90_000)).toEqual({ ready: true });
    }
    try {
      child = spawn(true); phase("spawn"); await ready("ready"); phase("ready");
      const list = await h.send("conversations", { query: { protocolVersion: 3, accept: capabilities.join(","), ...h.scope(), after: 0, limit: 100 } });
      const channel = list.body.conversations[0].channelId;
      const action = { type: "send_text", channelId: channel, conversationId: channel, clientMessageId: actionId, text: "synthetic-counting-turn" };
      expect((await h.send("actions", action)).operation).toBe("actions_result");
      phase("accepted");
      waitingFor = "boundary";
      expect(await child.events.next(`hermes_boundary_missing:${boundary}`, 90_000)).toEqual({ boundary });
      expect(readFileSync(join(root, "boundary"), "utf8")).toBe(boundary);
      phase("boundary");
      child.process.kill("SIGKILL"); await child.process.exited; await child.stderr; await child.events.close();
      phase("kill");
      const effects = () => existsSync(join(root, "effects")) ? readFileSync(join(root, "effects"), "utf8").trim().split("\n").filter(id => id === actionId).length : 0;
      expect(effects()).toBeLessThanOrEqual(1);
      child = spawn(false); phase("restart_spawn"); await ready("restart_ready"); phase("restart_ready");
      expect((await h.send("actions", action)).operation).toBe("actions_result");
      db = new Database(join(root, "h/state.db"), { readonly: true }); db.exec("PRAGMA busy_timeout=2000");
      const admissions = () => db!.query<any, [string]>("SELECT status,outcome FROM session_admissions WHERE request_id=?").all(actionId);
      const identity = { binding: h.binding, root: channel, namespace: "clientMessageId" as const, id: actionId };
      const rows = await until(admissions, rows => rows.length === 1 && ["unknown", "terminal"].includes(rows[0].status) || h.ledger.state(identity) === "outcome_unknown", "accepted_action_not_accounted_for");
      phase("accounted");
      expect(rows.length).toBeLessThanOrEqual(1);
      if (rows.length === 0) expect(h.ledger.state(identity)).toBe("outcome_unknown");
      expect(effects()).toBeLessThanOrEqual(1);
      if (rows[0]?.outcome === "completed") expect(effects()).toBe(1);
      const eventIds = h.phoneEvents().map(e => e.eventId);
      expect(new Set(eventIds).size).toBe(eventIds.length);
      if (boundary.startsWith("effect_") || boundary.startsWith("reply_") || boundary === "tool_saved" || boundary === "final_saved") expect(effects()).toBe(1);
      expect(db.query("PRAGMA integrity_check").get()).toEqual({ integrity_check: "ok" });
      expect(h.events().filter(e => e.messageId === actionId && e.direction === "app_to_hermes")).toHaveLength(1);
      expect(h.codes().join()).not.toContain("synthetic-counting-turn");
    } finally {
      const marker = join(root, "boundary"), markerExists = existsSync(marker);
      const diagnostics = waitingFor ? { marker_exists: markerExists, marker_complete: markerExists && readFileSync(marker, "utf8") === boundary, codes: h.codes().slice(-10) } : undefined;
      db?.close(); if (child) { child.process.kill("SIGKILL"); await child.process.exited; await child.stderr; await child.events.close(); }
      await running.stop(); await h.close(); rmSync(root, { recursive: true, force: true });
      console.info(JSON.stringify({ code: "hermes_kill_phases", boundary, phases, waiting_for: waitingFor, waiting_ms: waitingFor ? Math.round(performance.now() - previous) : 0, diagnostics, total_ms: Math.round(performance.now() - started) }));
    }
  // This bound is not the property under test because two child startups and real durable recovery have no total latency contract.
  }, 300_000, true);
}
