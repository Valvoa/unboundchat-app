// SPDX-License-Identifier: MIT
import { Database, constants } from "bun:sqlite";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, isAbsolute, join } from "node:path";
import { pathToFileURL } from "node:url";
import { isV3Contract } from "../../../relay/src/conversation-protocol";
import type { AppTransport, OutboundDelivery } from "./app-transport";
import type { DeliveryStore } from "./store";

export interface HermesStateConfig {
  /** Hermes root, containing state.db and profiles/<name>/state.db. */
  readonly home?: string;
  /** Exact homes for profiles launched with a custom HERMES_HOME. */
  readonly profileHomes?: Readonly<Record<string, string>>;
}
export interface TitleSyncOptions {
  readonly schedule?: (run: () => void, delay: number) => () => void;
  readonly openDatabase?: (uri: string, flags: number) => Database;
}
const delays = [2000, 8000, 25000] as const;
type TitleRead = { observation: TitleObservation | null } | { retry: boolean };
interface TitleObservation { id: string; title: string | null; title_source: string | null }
const columns = { id: "TEXT", source: "TEXT", chat_id: "TEXT", thread_id: "TEXT",
  parent_session_id: "TEXT", started_at: "REAL", title: "TEXT", title_source: "TEXT" };

export function hermesStatePath(profile: string, config: HermesStateConfig = {}, env: NodeJS.ProcessEnv = process.env): string | null {
  const explicit = config.profileHomes && Object.hasOwn(config.profileHomes, profile) ? config.profileHomes[profile] : undefined;
  if (explicit) return isAbsolute(explicit) ? join(explicit, "state.db") : null;
  // Stock normalize_profile_name trims display labels and stores named profiles
  // lowercase. Only the profile ID changes case, never a custom launch root.
  profile = profile.trim().toLowerCase();
  const inherited = env.HERMES_HOME?.trim() || undefined;
  const native = process.platform === "win32"
    ? join(env.LOCALAPPDATA || join(homedir(), "AppData", "Local"), `hermes${env.HERMES_DATA_DIR_SUFFIX ?? ""}`)
    : join(homedir(), `.hermes${env.HERMES_DATA_DIR_SUFFIX ?? ""}`);
  const root = config.home ?? (inherited && basename(dirname(inherited)) === "profiles" ? dirname(dirname(inherited)) : inherited) ?? native;
  // Binding names are labels; never allow one to escape the selected home.
  if (!isAbsolute(root) || !/^[A-Za-z0-9_-]+$/.test(profile)) return null;
  return join(profile === "default" ? root : join(root, "profiles", profile), "state.db");
}

/** Only local E2E serve constructs this reader. It never opens Hermes writable. */
export class HermesTitleSync {
  private closed = false;
  private readonly pending = new Map<string, () => void>();
  private readonly schedule: NonNullable<TitleSyncOptions["schedule"]>;
  private readonly openDatabase: NonNullable<TitleSyncOptions["openDatabase"]>;
  constructor(private readonly store: DeliveryStore, private readonly transport: AppTransport,
    private readonly config: HermesStateConfig = {}, options: TitleSyncOptions = {}) {
    this.schedule = options.schedule ?? ((run, delay) => {
      const timer = setTimeout(run, delay); timer.unref(); return () => clearTimeout(timer);
    });
    this.openDatabase = options.openDatabase ?? ((uri, flags) => new Database(uri, flags));
  }
  afterReply(delivery: OutboundDelivery): void {
    if (this.closed) return;
    const { gatewayId: id, conversationId } = delivery.event;
    const key = `${id}:${conversationId}`;
    // A new completed reply is new evidence. Reusing a pre-rename attempt
    // discards that evidence when its revision fence trips, with no next reply
    // left to schedule another lookup. The replacement retains its own fence.
    const previous = this.pending.get(key);
    if (previous) {
      previous();
      this.pending.delete(key);
      this.store.log("title_sync_restarted");
    }
    const reason = this.ineligible(id, conversationId);
    if (reason) { this.store.log(reason); return; }
    const revision = this.store.conversation(id, conversationId).revision;
    this.store.log("title_sync_started");
    const attempt = (index: number) => {
      this.pending.set(key, this.schedule(() => {
        this.pending.delete(key);
        try {
          const reason = this.ineligible(id, conversationId);
          if (reason) { this.store.log(reason); return; }
          if (this.store.conversation(id, conversationId).revision !== revision) {
            this.store.log("title_sync_skipped_newer_revision"); return;
          }
          if (this.apply(id, conversationId)) return;
          if (index + 1 < delays.length) attempt(index + 1);
          else this.store.log("title_sync_skipped_exhausted");
        } catch (error) {
          this.logFailure(error, "state");
          if (index + 1 < delays.length) attempt(index + 1);
          else this.store.log("title_sync_skipped_exhausted");
        }
      }, delays[index]!));
    };
    attempt(0);
  }
  private logFailure(error: unknown, phase: "open" | "read" | "commit" | "state"): void {
    // Raw errors may contain paths or content. These codes retain only the
    // failed step and known SQLite error types, never arbitrary error strings.
    const code = (error as { code?: string } | null)?.code;
    if (code === "SQLITE_BUSY" || code === "SQLITE_LOCKED") this.store.log("title_sync_skipped_db_busy");
    else if (code === "SQLITE_NOTADB" || code === "SQLITE_CORRUPT") this.store.log("title_sync_failed_db_invalid");
    else if (code === "storage_overflow") this.store.log("title_sync_failed_storage");
    else this.store.log(phase === "open" ? "title_sync_failed_db_open" : phase === "read" ? "title_sync_failed_db_read" :
      phase === "commit" ? "title_sync_failed_commit" : "title_sync_failed_state");
  }
  private ineligible(id: string, conversationId: string): string | null {
    const row = this.store.db.query<{ json: string }, [string, string]>(
      "SELECT json FROM conversations WHERE binding_id=? AND id=?").get(id, conversationId);
    if (!row) return "title_sync_skipped_missing_conversation";
    const conversation = JSON.parse(row.json);
    if (conversation.lifecycle !== "active") return "title_sync_skipped_inactive";
    return null;
  }
  private automaticIneligible(id: string, conversationId: string): string | null {
    const row = this.store.db.query<{ title_owned: number; initial_name: string | null }, [string, string]>(
      "SELECT title_owned,initial_name FROM conversations WHERE binding_id=? AND id=?").get(id, conversationId)!;
    const conversation = this.store.conversation(id, conversationId);
    if (this.store.db.query("SELECT 1 FROM receipts WHERE binding_id=? AND scope='hermes_title_user' AND id=?").get(id, conversationId))
      return "title_sync_skipped_user_owned";
    if (this.store.db.query("SELECT 1 FROM receipts WHERE binding_id=? AND scope='hermes_title_sync' AND id=?").get(id, conversationId))
      return "title_sync_skipped_already_applied";
    if (conversation.title && !(row.title_owned === 1 && row.initial_name === conversation.title)) return "title_sync_skipped_user_owned";
    return null;
  }
  /** Snapshot the pre-rename state so a late reply cannot promote a stale,
   * previously unseen Hermes title after the new app revision was captured. */
  beforeRename(id: string, conversationId: string): void {
    this.store.log("title_sync_rename_fence_started");
    const result = this.read(id, conversationId);
    const known = "observation" in result;
    if (known) this.remember(id, conversationId, result.observation);
    const scope = "hermes_title_rename_fence";
    const fence = { blocked: !known };
    if (this.store.receipt(id, scope, conversationId, "state")) this.store.writeReceiptValue(id, scope, conversationId, fence);
    else this.store.saveReceipt(id, scope, conversationId, "state", fence, 200);
    this.store.log(known ? "title_sync_rename_fence_ok" : "title_sync_rename_fence_degraded");
  }
  private remember(id: string, conversationId: string, observation: TitleObservation | null): void {
    if (this.store.receipt(id, "hermes_title_observed", conversationId, "state"))
      this.store.writeReceiptValue(id, "hermes_title_observed", conversationId, observation);
    else this.store.saveReceipt(id, "hermes_title_observed", conversationId, "state", observation, 200);
  }
  private read(id: string, conversationId: string): TitleRead {
    const binding = this.store.binding(id), conversation = this.store.conversation(id, conversationId);
    const path = hermesStatePath(binding.profile, this.config);
    if (!path) { this.store.log("title_sync_skipped_profile_path"); return { retry: false }; }
    if (!existsSync(path)) { this.store.log("title_sync_skipped_db_missing"); return { retry: true }; }
    const uri = pathToFileURL(path); uri.searchParams.set("mode", "ro");
    // immutable would ignore Hermes' live WAL. READONLY also refuses creation.
    let db: Database;
    try { db = this.openDatabase(uri.href, constants.SQLITE_OPEN_READONLY | constants.SQLITE_OPEN_URI); }
    catch (error) { this.logFailure(error, "open"); return { retry: true }; }
    try {
      db.exec("PRAGMA busy_timeout=100; PRAGMA query_only=ON;");
      const schema = db.query<{ name: string; type: string }, []>("PRAGMA table_info(sessions)").all();
      if (!Object.entries(columns).every(([name, type]) => schema.some(column => column.name === name && column.type.toUpperCase() === type))) {
        this.store.log("title_sync_skipped_schema_mismatch"); return { retry: false };
      }
      const chain = db.query<TitleObservation, [string, string | null]>(`
        WITH RECURSIVE chain(id,started_at,title,title_source) AS (
          SELECT id,started_at,title,title_source FROM sessions WHERE id=(
            SELECT id FROM sessions WHERE source='relay' AND chat_id=? AND thread_id IS ?
            ORDER BY started_at DESC,id DESC LIMIT 1
          )
          UNION
          SELECT s.id,s.started_at,s.title,s.title_source FROM sessions s JOIN chain c ON s.parent_session_id=c.id
          WHERE s.source='relay'
          LIMIT 257
        ) SELECT id,title,title_source FROM chain ORDER BY started_at DESC,id DESC
      `).all(binding.root_id, conversation.threadId);
      if (chain.length > 256) { this.store.log("title_sync_skipped_chain_limit"); return { retry: false }; }
      return { observation: chain[0] ?? null };
    } catch (error) { this.logFailure(error, "read"); return { retry: true }; }
    finally { db.close(); }
  }
  private apply(id: string, conversationId: string): boolean {
    const conversation = this.store.conversation(id, conversationId), result = this.read(id, conversationId);
    if ("retry" in result) return !result.retry;
    const observation = result.observation;
    if (!observation || !["llm", "user"].includes(observation.title_source ?? "") || !observation.title) {
      this.store.log("title_sync_skipped_llm_pending"); return false;
    }
    if (!isV3Contract("PatchConversationRequest", { channelId: conversation.channelId,
      clientActionId: crypto.randomUUID(), expectedRevision: conversation.revision, title: observation.title })) {
      this.store.log("title_sync_skipped_invalid_title"); return true;
    }
    let renamePending = false;
    try { this.store.transaction(() => {
      const reason = this.ineligible(id, conversationId);
      if (reason) { this.store.log(reason); return; }
      const current = this.store.conversation(id, conversationId);
      if (current.revision !== conversation.revision) { this.store.log("title_sync_skipped_newer_revision"); return; }
      const fence = this.store.receipt<{ blocked: boolean }>(id, "hermes_title_rename_fence", conversationId, "state");
      // If the pre-rename read was unavailable, only seeing that app title in
      // Hermes can establish a safe baseline. A stale observation stays unknown.
      if (fence?.value.blocked) {
        if (current.title !== observation.title) {
          renamePending = true;
          this.store.log("title_sync_skipped_rename_unobserved"); return;
        }
        this.store.writeReceiptValue(id, "hermes_title_rename_fence", conversationId, { blocked: false });
      }
      const observed = this.store.receipt<TitleObservation>(id, "hermes_title_observed", conversationId, "state");
      const unchanged = observed && JSON.stringify(observed.value) === JSON.stringify(observation);
      if (!unchanged) this.remember(id, conversationId, observation);
      // A stock ACK proves admission only. While a rename is still queued,
      // even a changed user observation may predate that newer app rename.
      renamePending = this.store.db.query<{ frame: string }, [string, string]>(
        "SELECT frame FROM queue WHERE binding_id=? AND conversation_id=?").all(id, conversationId)
        .some(row => /^\/title(?:\s|$)/i.test(JSON.parse(row.frame).event?.text ?? ""));
      if (renamePending) { this.store.log("title_sync_skipped_rename_pending"); return; }
      if (observation.title_source === "llm") {
        const reason = this.automaticIneligible(id, conversationId);
        if (reason) { this.store.log(reason); return; }
      }
      if (observation.title_source === "user")
        this.store.db.query("UPDATE conversations SET title_owned=0 WHERE binding_id=? AND id=? AND title_owned<>0").run(id, conversationId);
      if (unchanged || current.title === observation.title) { this.store.log("title_sync_skipped_unchanged"); return; }
      const title = observation.title;
      const updated = { ...current, title, revision: current.revision + 1, updatedAt: Date.now() };
      this.store.putConversation(updated);
      this.store.db.query("UPDATE conversations SET title_owned=?,initial_name=? WHERE binding_id=? AND id=?").run(observation.title_source === "llm" ? 1 : 0, title, id, conversationId);
      if (observation.title_source === "llm")
        this.store.saveReceipt(id, "hermes_title_sync", conversationId, "llm", { applied: true }, 200);
      // The existing encrypted live hint makes the app fetch the new descriptor.
      this.transport.transient(id, { version: 2, type: "topology_changed", topologyRevision: this.store.number(id, "topology") });
      this.store.log("title_sync_ok");
    }); } catch (error) { this.logFailure(error, "commit"); return false; }
    return !renamePending;
  }
  close(): void {
    this.closed = true;
    for (const cancel of this.pending.values()) { cancel(); this.store.log("title_sync_skipped_stopped"); }
    this.pending.clear();
  }
}
