// SPDX-License-Identifier: MIT
import { expect, setDefaultTimeout, test } from "bun:test";
import { Database, constants } from "bun:sqlite";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { DeliveryStore } from "../../src/core/store";
import { HermesTitleSync } from "../../src/core/hermes-title-sync";
import { HermesActions } from "../../src/core/hermes-actions";
import { Application } from "../../src/core/application";
import { MediaService } from "../../src/core/media";
import type { AppTransport } from "../../src/core/app-transport";
import { capabilities, harness } from "./helpers";
import { hermesStatePath } from "../../src/core/hermes-title-sync";
import { validateConfig } from "../../src/cli/config";
import { LoopbackDevTransport } from "../../src/core/dev-transport";
import { devToken } from "../../src/shared/security";

// This bound is not the property under test because title selection and scheduler delays are asserted explicitly, independently of fixture I/O.
setDefaultTimeout(120_000);

function fixture(readError?: string) {
  const scratch = join(import.meta.dir, ".scratch");
  mkdirSync(scratch, { recursive: true });
  const dir = mkdtempSync(join(scratch, "title-sync-"));
  const core = new DeliveryStore(join(dir, "connector"));
  // Keep real WAL/read-only readers; no power-loss or process-crash property is tested here.
  core.db.exec("PRAGMA synchronous=OFF");
  const binding = core.createBinding("default").binding.id, root = core.binding(binding).root_id;
  const conversationId = crypto.randomUUID();
  core.putConversation({ ...core.conversation(binding, root), conversationId, threadId: conversationId,
    parentConversationId: root, legacyChannelId: null, origin: "user" });
  const db = new Database(join(dir, "state.db"));
  db.exec("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; PRAGMA synchronous=OFF;");
  db.exec(readFileSync(join(import.meta.dir, "../fixtures/hermes-sessions.sql"), "utf8"));
  const pending: { run: () => void; delay: number; cancelled: boolean }[] = [], live: unknown[] = [];
  let opens = 0;
  const transport: AppTransport = { attach() {}, publish() {}, transient(_id, event) { live.push(event); }, async close() {} };
  const sync = new HermesTitleSync(core, transport, { home: dir }, {
    schedule(run, delay) {
      const task = { run, delay, cancelled: false }; pending.push(task);
      return () => { task.cancelled = true; };
    },
    openDatabase(uri, flags) {
      opens++;
      expect(uri).toBe(new URL(`file://${dir}/state.db?mode=ro`).href);
      expect(flags & constants.SQLITE_OPEN_READONLY).not.toBe(0);
      expect(flags & (constants.SQLITE_OPEN_READWRITE | constants.SQLITE_OPEN_CREATE)).toBe(0);
      expect(flags & constants.SQLITE_OPEN_URI).not.toBe(0);
      if (readError) throw Object.assign(new Error("PRIVATE_DB_ERROR"), { code: readError });
      const reader = new Database(uri, flags);
      expect(() => reader.exec("CREATE TABLE forbidden(id TEXT)")).toThrow();
      return reader;
    },
  });
  const media = new MediaService(core), hermes = new HermesActions(core, media, transport);
  const app = new Application(core, transport, media, () => {}, { beforeHermesRename: (id, conversationId) => sync.beforeRename(id, conversationId) });
  const registered = app.register(binding, crypto.randomUUID());
  const profile = app.profile(binding, registered.deviceId, registered.deviceGeneration, {
    deviceGeneration: registered.deviceGeneration, expectedRevision: 0, capabilities,
  });
  const scope = { protocolVersion: 3 as const, deviceId: registered.deviceId, deviceGeneration: registered.deviceGeneration,
    capabilityRevision: profile.capabilityRevision, accept: profile.capabilities.join(",") };
  return { dir, core, binding, root, conversationId, db, sync, pending, live, app, scope, transport,
    opens: () => opens,
    setReadError(error?: string) { readError = error; },
    session(id = "session", title = "PRIVATE_LLM_TITLE", source = "llm", started = 1, parent: string | null = null, route = true) {
      db.query("INSERT INTO sessions(id,source,chat_id,chat_type,thread_id,parent_session_id,started_at,title,title_source) VALUES(?,?,?,?,?,?,?,?,?)")
        .run(id, "relay", route ? root : null, route ? "thread" : null, route ? conversationId : null, parent, started, title, source);
    },
    reply(streaming = false) {
      const delivery = hermes.handle(binding, crypto.randomUUID(), { op: "send", chat_id: root, content: "PRIVATE_REPLY",
        metadata: { thread_id: conversationId, streaming } }).delivery!;
      sync.afterReply(delivery);
      return delivery;
    },
    tick() { const task = pending.shift(); expect(task).toBeDefined(); if (!task!.cancelled) task!.run(); },
    rename(title: string | null) {
      return app.mutate(binding, scope, conversationId, { channelId: root, clientActionId: crypto.randomUUID(),
        expectedRevision: core.conversation(binding, conversationId).revision, title }, false);
    },
    close() { sync.close(); db.close(); core.close(); rmSync(dir, { recursive: true, force: true }); },
  };
}

test("an llm title is read-only, applied once, and sent through the existing topology path", () => {
  const f = fixture();
  try {
    f.session(); f.reply();
    expect(f.pending[0]?.delay).toBe(2000);
    f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "PRIVATE_LLM_TITLE", revision: 2 });
    expect(f.live).toEqual([{ version: 2, type: "topology_changed", topologyRevision: f.core.number(f.binding, "topology") }]);
    f.reply();
    f.tick();
    expect(f.pending).toHaveLength(0);
    expect(f.opens()).toBe(2);
    const logs = f.core.logs(100).join();
    expect(logs).toContain("title_sync_started"); expect(logs).toContain("title_sync_ok");
    expect(logs).not.toContain("PRIVATE_LLM_TITLE"); expect(logs).not.toContain("PRIVATE_REPLY");
  } finally { f.close(); }
});

test("a user rename, including clearing a title, wins while a lookup is pending", () => {
  const f = fixture();
  try {
    f.session(); f.reply();
    f.rename("PRIVATE_USER_TITLE"); f.rename(null);
    f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: null, revision: 3 });
    expect(f.opens()).toBe(2);
    expect(f.pending).toHaveLength(0);
    expect(f.core.logs(100).join()).toContain("title_sync_skipped_newer_revision");
    expect(f.core.logs(100).join()).not.toContain("PRIVATE_USER_TITLE");
  } finally { f.close(); }
});

test("config accepts explicit roots and exact profile homes, rejecting unsafe paths", () => {
  const base = { dataDir: "/data", listen: { host: "127.0.0.1", port: 8787 } };
  const hermes = { home: "/agents", profileHomes: { work: "/custom/work" } };
  expect(validateConfig({ ...base, hermes }, false).hermes).toEqual(hermes);
  expect(hermesStatePath("default", hermes)).toBe("/agents/state.db");
  expect(hermesStatePath("personal", hermes)).toBe("/agents/profiles/personal/state.db");
  expect(hermesStatePath("work", hermes)).toBe("/custom/work/state.db");
  expect(hermesStatePath("../../other", hermes)).toBeNull();
  for (const invalid of [null, [], { home: "relative" }, { home: "/nul\0" }, { profileHomes: [] },
    { profileHomes: { work: "relative" } }, { dbPath: "/unknown" }])
    expect(() => validateConfig({ ...base, hermes: invalid }, false)).toThrow();
});

test("state paths match stock profile normalization and exported home resolution", () => {
  // resolve_profile_env normalizes labels but preserves the launch root's case.
  for (const home of ["/Custom/Hermes", "/Custom/Hermes/profiles/old", "/Custom/Hermes/profiles/old/"]) {
    const env = { HERMES_HOME: ` ${home} ` };
    expect(hermesStatePath(" Work ", {}, env)).toBe("/Custom/Hermes/profiles/work/state.db");
    expect(hermesStatePath("DeFaUlT", {}, env)).toBe("/Custom/Hermes/state.db");
    expect(hermesStatePath("TEAM_A-2", {}, env)).toBe("/Custom/Hermes/profiles/team_a-2/state.db");
    expect(hermesStatePath("Work", { home: "/Explicit/Root" }, env)).toBe("/Explicit/Root/profiles/work/state.db");
    expect(hermesStatePath("Work", { profileHomes: { Work: "/Exact/Work" } }, env)).toBe("/Exact/Work/state.db");
  }
  expect(hermesStatePath("work", {}, { HERMES_HOME: "/Custom/Profiles/old" })).toBe("/Custom/Profiles/old/profiles/work/state.db");
});

test("only E2E serve checks after a completed stock reply, never during streaming", async () => {
  for (const devPlaintext of [false, true]) {
    const scheduled: (() => void)[] = [];
    const h = await harness(`title-sync-serve-${devPlaintext}`, {
      transport: store => new LoopbackDevTransport(devToken(store.dataDir)),
      titleSync: { schedule(run) { scheduled.push(run); return () => {}; } },
    }, { devPlaintext, hermes: { home: join(import.meta.dir, "no-such-home") } });
    try {
      await h.register();
      const root = await h.root(), conversationId = crypto.randomUUID(), hermes = await h.connect();
      await h.request("/actions", "POST", { type: "send_text", channelId: root.channelId, conversationId,
        clientMessageId: crypto.randomUUID(), text: "hello" });
      await hermes.next();
      const messageId = crypto.randomUUID();
      expect((await hermes.action({ op: "send", chat_id: root.channelId, message_id: messageId, content: "partial",
        metadata: { thread_id: conversationId, streaming: true } })).success).toBe(true);
      expect(scheduled).toHaveLength(0);
      expect((await hermes.action({ op: "edit", chat_id: root.channelId, message_id: messageId, content: "complete",
        metadata: { thread_id: conversationId, streaming: false } })).success).toBe(true);
      expect(scheduled).toHaveLength(devPlaintext ? 0 : 1);
      if (!devPlaintext) {
        scheduled.shift()!();
        expect((await h.core.readLog(h.dir, 100)).join()).toContain("title_sync_skipped_db_missing");
      }
    } finally { await h.cleanup(); }
  }
});

test("derived is ignored; a background llm upgrade is picked up at the second check", () => {
  const f = fixture();
  try {
    f.session("session", "PRIVATE_DERIVED_TITLE", "derived"); f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId).title).toBeNull();
    expect(f.pending[0]?.delay).toBe(8000);
    f.db.exec("UPDATE sessions SET title='PRIVATE_UPGRADED_TITLE',title_source='llm'");
    f.tick();
    expect(f.core.conversation(f.binding, f.conversationId).title).toBe("PRIVATE_UPGRADED_TITLE");
    expect(f.core.logs(100).join()).toContain("title_sync_skipped_llm_pending");
    expect(f.core.logs(100).join()).not.toContain("PRIVATE_");
  } finally { f.close(); }
});

test("checks stop after 2, 10 and 35 seconds when Hermes has no llm title", () => {
  const f = fixture();
  try {
    f.session("session", "PRIVATE_DERIVED_TITLE", "derived"); f.reply();
    for (const delay of [2000, 8000, 25000]) { expect(f.pending[0]?.delay).toBe(delay); f.tick(); }
    expect(f.pending).toHaveLength(0);
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: null, revision: 1 });
    expect(f.core.logs(100).join()).toContain("title_sync_skipped_exhausted");
  } finally { f.close(); }
});

test("the newest routed session and its newest compression descendant win", () => {
  const f = fixture();
  try {
    f.session("old", "PRIVATE_OLD", "llm", 1);
    f.session("new", "PRIVATE_NEW", "llm", 3);
    f.session("child", "PRIVATE_CHILD", "llm", 4, "new", false);
    f.session("newest", "PRIVATE_NEWEST", "llm", 6, "child", false);
    f.session("sibling", "PRIVATE_SIBLING", "llm", 5, "new", false);
    f.session("old-branch", "PRIVATE_WRONG_BRANCH", "llm", 10, "old", false);
    f.session("unrelated", "PRIVATE_OTHER", "llm", 20, null, false);
    f.session("subagent", "PRIVATE_SUBAGENT", "llm", 30, "new", false);
    f.db.exec("UPDATE sessions SET source='subagent' WHERE id='subagent'");
    f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId).title).toBe("PRIVATE_NEWEST");
    expect(f.core.logs(100).join()).not.toContain("PRIVATE_");
  } finally { f.close(); }
});

test("an older llm title is not used when the newest descendant is still derived", () => {
  const f = fixture();
  try {
    f.session(); f.session("child", "PRIVATE_DERIVED", "derived", 2, "session", false);
    f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId).title).toBeNull();
    expect(f.core.logs(100).join()).toContain("title_sync_skipped_llm_pending");
  } finally { f.close(); }
});

test("a user title before lookup or after sync is never replaced", () => {
  for (const before of [true, false]) {
    const f = fixture();
    try {
      f.session();
      if (!before) { f.reply(); f.tick(); }
      f.rename("PRIVATE_USER_TITLE"); f.reply(); f.tick();
      expect(f.pending).toHaveLength(0);
      expect(f.core.conversation(f.binding, f.conversationId).title).toBe("PRIVATE_USER_TITLE");
      expect(f.core.logs(100).join()).toContain("title_sync_skipped_user_owned");
      expect(f.core.logs(100).join()).not.toContain("PRIVATE_");
    } finally { f.close(); }
  }
});

test("a stock-created connector-owned thread can receive its llm title", () => {
  const f = fixture();
  try {
    const prior = f.core.conversation(f.binding, f.conversationId);
    f.core.db.query("DELETE FROM conversations WHERE binding_id=? AND id=?").run(f.binding, f.conversationId);
    f.core.putConversation({ ...prior, origin: "agent_thread", title: "PRIVATE_INITIAL" });
    f.session(); f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "PRIVATE_LLM_TITLE", revision: 2 });
  } finally { f.close(); }
});

for (const kind of ["missing", "schema", "corrupt", "invalid_title", "missing_session"] as const)
  test(`${kind} is logged without leaking content or changing the title`, () => {
    const f = fixture();
    try {
      if (kind === "missing") {
        f.db.close(); rmSync(join(f.dir, "state.db"));
      } else if (kind === "schema") f.db.exec("ALTER TABLE sessions RENAME COLUMN title_source TO incompatible");
      else if (kind === "corrupt") {
        f.db.close(); writeFileSync(join(f.dir, "state.db"), "PRIVATE_CORRUPT_DATABASE");
      } else if (kind === "invalid_title") f.session("session", "x".repeat(2000));
      f.reply(); f.tick();
      expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: null, revision: 1 });
      const code = { missing: "title_sync_skipped_db_missing", schema: "title_sync_skipped_schema_mismatch",
        corrupt: "title_sync_failed_db_invalid", invalid_title: "title_sync_skipped_invalid_title", missing_session: "title_sync_skipped_llm_pending" }[kind];
      expect(f.core.logs(100).join()).toContain(code);
      expect(f.core.logs(100).join()).not.toContain("PRIVATE_");
    } finally { f.close(); }
  });

// 258 real SQLite session rows: ~0.5 s alone, 5.5 s beside the full premerge
// gate (2026-10-26). The assertion is the skip, not speed; bun's 5 s default
// is not a product bound.
test("an overlong compression chain is a logged skip, never a stale title", () => {
  const f = fixture();
  try {
    f.session();
    for (let i = 1; i <= 257; i++) f.session(`child-${i}`, "PRIVATE_CHAIN", "llm", i + 1, i === 1 ? "session" : `child-${i - 1}`, false);
    f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId).title).toBeNull();
    expect(f.core.logs(100).join()).toContain("title_sync_skipped_chain_limit");
  } finally { f.close(); }
}, 30_000);

for (const code of ["SQLITE_BUSY", "SQLITE_CANTOPEN"]) test(`${code} is bounded and logged with no raw error`, () => {
  const f = fixture(code);
  try {
    f.reply(); f.tick(); f.tick(); f.tick();
    expect(f.pending).toHaveLength(0);
    expect(f.opens()).toBe(3);
    const logs = f.core.logs(100).join();
    expect(logs).toContain(code === "SQLITE_BUSY" ? "title_sync_skipped_db_busy" : "title_sync_failed_db_open");
    expect(logs).toContain("title_sync_skipped_exhausted");
    expect(logs).not.toContain("PRIVATE_DB_ERROR");
  } finally { f.close(); }
});

test("failed E2E enqueue rolls back the title and retries without dropping the hint", () => {
  const f = fixture();
  try {
    const enqueue = f.transport.transient;
    f.transport.transient = () => { throw Error("PRIVATE_TRANSPORT_ERROR"); };
    f.session(); f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: null, revision: 1 });
    expect(f.core.logs(100).join()).toContain("title_sync_failed_commit");
    expect(f.core.logs(100).join()).not.toContain("PRIVATE_TRANSPORT_ERROR");
    f.transport.transient = enqueue; f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "PRIVATE_LLM_TITLE", revision: 2 });
    expect(f.live).toHaveLength(1);
  } finally { f.close(); }
});

test("shutdown cancels checks, and a deleted conversation is a logged skip", () => {
  for (const deleted of [true, false]) {
    const f = fixture();
    try {
      f.reply();
      if (deleted) f.app.mutate(f.binding, f.scope, f.conversationId, { channelId: f.root,
        clientActionId: crypto.randomUUID(), expectedRevision: 1 }, true);
      else f.sync.close();
      f.tick();
      expect(f.opens()).toBe(0);
      expect(f.pending).toHaveLength(0);
      expect(f.core.logs(100).join()).toContain(deleted ? "title_sync_skipped_inactive" : "title_sync_skipped_stopped");
      if (!deleted) { f.reply(); expect(f.pending).toHaveLength(0); }
    } finally { f.close(); }
  }
});

test("a missing conversation or unsafe profile path is a logged skip", () => {
  for (const missing of [true, false]) {
    const f = fixture();
    try {
      f.reply();
      if (missing) f.core.db.query("DELETE FROM conversations WHERE binding_id=? AND id=?").run(f.binding, f.conversationId);
      else f.core.db.query("UPDATE bindings SET profile='../../escape' WHERE id=?").run(f.binding);
      f.tick();
      expect(f.opens()).toBe(0);
      expect(f.core.logs(100).join()).toContain(missing ? "title_sync_skipped_missing_conversation" : "title_sync_skipped_profile_path");
    } finally { f.close(); }
  }
});

for (const automatic of [false, true]) test(`stock user title reconciles after menu rename (automatic=${automatic})`, () => {
  const f = fixture();
  try {
    f.session();
    if (automatic) { f.reply(); f.tick(); }
    f.rename("QA renamed");
    const revision = f.core.conversation(f.binding, f.conversationId).revision;
    const hints = f.live.length;
    f.db.exec("UPDATE sessions SET title='Second name',title_source='user'");
    f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "Second name", revision: revision + 1 });
    expect(f.live.slice(hints)).toEqual([{ version: 2, type: "topology_changed", topologyRevision: f.core.number(f.binding, "topology") }]);
    f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId).revision).toBe(revision + 1);
    expect(f.live).toHaveLength(hints + 1);
    expect(f.core.logs(100).join()).toContain("title_sync_skipped_unchanged");
  } finally { f.close(); }
});

test("stale user observations cannot overwrite a newer rename or its pending title command", async () => {
  const f = fixture();
  try {
    f.session("session", "Old name", "user"); f.reply(); f.tick();
    f.rename("QA renamed");
    const accepted = await f.app.submit(f.binding, f.scope, { type: "send_text", channelId: f.root,
      conversationId: f.conversationId, clientMessageId: crypto.randomUUID(), text: "/title QA renamed" });
    const revision = f.core.conversation(f.binding, f.conversationId).revision;
    f.db.exec("UPDATE sessions SET title='Stale name'");
    f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "QA renamed", revision });
    expect(f.core.logs(100).join()).toContain("title_sync_skipped_rename_pending");
    f.core.acknowledgeInbound(f.binding, (accepted.value as { bufferId: string }).bufferId);
    f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "QA renamed", revision });
    f.db.exec("UPDATE sessions SET title='QA renamed'"); f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId).revision).toBe(revision);
    f.rename("Newer app name"); f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId).title).toBe("Newer app name");
    expect(f.core.logs(100).join()).not.toContain("QA renamed");
  } finally { f.close(); }
});

test("persisted user observations survive reader restart and retain ownership over automatic titles", () => {
  const f = fixture();
  try {
    f.session("session", "Stock name", "user"); f.reply(); f.tick();
    const revision = f.core.conversation(f.binding, f.conversationId).revision, hints = f.live.length;
    f.sync.close();
    const scheduled: (() => void)[] = [];
    const restarted = new HermesTitleSync(f.core, f.transport, { home: f.dir }, {
      schedule(run) { scheduled.push(run); return () => {}; },
    });
    try {
      restarted.afterReply(f.reply()); scheduled.shift()!();
      expect(f.core.conversation(f.binding, f.conversationId).revision).toBe(revision);
      f.db.exec("UPDATE sessions SET title='Automatic name',title_source='llm'");
      restarted.afterReply(f.reply()); scheduled.shift()!();
      expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "Stock name", revision });
      expect(f.live).toHaveLength(hints);
      expect(f.core.logs(100).join()).toContain("title_sync_skipped_user_owned");
    } finally { restarted.close(); }
  } finally { f.close(); }
});

test("a completed reply after an app rename replaces the older attempt without losing its revision fence", () => {
  const f = fixture();
  try {
    f.session("session", "Old stock name", "user");
    f.reply(); f.tick();
    f.reply();
    f.rename("QA renamed");
    f.db.exec("UPDATE sessions SET title='Third name'");
    f.reply();
    expect(f.pending[0]!.cancelled).toBe(true);
    f.tick(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "Third name", revision: 4 });
    expect(f.core.logs(100).join()).toContain("title_sync_restarted");
    // A still newer app rename after that reply keeps the original fence.
    f.db.exec("UPDATE sessions SET title='Stale name'");
    f.reply(); f.rename("New app name"); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "New app name", revision: 5 });
    expect(f.core.logs(100).join()).toContain("title_sync_skipped_newer_revision");
  } finally { f.close(); }
});

test("a late reply cannot overwrite an app rename with a previously unseen stock title", () => {
  const f = fixture();
  try {
    f.session("session", "Unseen old name", "user"); f.reply();
    f.rename("QA renamed"); f.reply(); f.tick(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "QA renamed", revision: 2 });
    expect(f.core.logs(100).join()).toContain("title_sync_skipped_unchanged");
    f.db.exec("UPDATE sessions SET title='Third name'"); f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "Third name", revision: 3 });
  } finally { f.close(); }
});

test("an unavailable rename baseline logs and blocks stale observations until the app title is observed", () => {
  const f = fixture();
  try {
    f.session("session", "Unseen old name", "user");
    f.setReadError("SQLITE_BUSY"); f.rename("QA renamed"); f.setReadError();
    f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "QA renamed", revision: 2 });
    const codes = f.core.logs(100).join();
    expect(codes).toContain("title_sync_skipped_db_busy");
    expect(codes).toContain("title_sync_rename_fence_degraded");
    expect(codes).toContain("title_sync_skipped_rename_unobserved");
    f.db.exec("UPDATE sessions SET title='QA renamed'"); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId).revision).toBe(2);
    f.db.exec("UPDATE sessions SET title='Third name'"); f.reply(); f.tick();
    expect(f.core.conversation(f.binding, f.conversationId)).toMatchObject({ title: "Third name", revision: 3 });
    expect(f.core.logs(100).join()).not.toContain("Unseen old name");
  } finally { f.close(); }
});
