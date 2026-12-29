// SPDX-License-Identifier: MIT
import { env, runInDurableObject } from "cloudflare:test";
import { expect, it } from "vitest";
import committed from "./golden/schema.json";
import { fixture } from "./mailbox-fixture";
import { dropFingerprintFixtureTags } from "./fingerprint-legacy-fixture";
import { downgradeConversationFixture, downgradeRetainedHistoryFixture, downgradeRetentionCleanupFixture, downgradeRetentionAdmissionFixture, downgradePushCountsFixture } from "./retained-history-legacy-fixture";
import { paidCloudGrant } from "./cloud-grant-fixture";
import { CloudBindingPlan } from "../src/grants/cloud-plan";
import { configureCloudHistoryCapacity } from "../src/grants/cloud-history";
import { MAX_RETAINED_BYTES, MAX_CHANNEL_RETAINED_BYTES } from "../src/retained-limits";
import { CLOUD_AAD_TABLES } from "../src/grants/cloud-history-schema";
import { GATEWAY_HEALTH_SCHEMA_COLUMNS } from "../src/operation-health-protocol";
import { retainedByteExpression } from "../src/retained-history";

type Row = { type: string; name: string; tbl_name: string; sql: string | null };
function catalog(sql: SqlStorage): Row[] {
  return sql.exec<Row>("SELECT type,name,tbl_name,sql FROM sqlite_master WHERE name NOT GLOB '_cf_*' ORDER BY type,name,tbl_name").toArray().map(row => ({
    ...row, sql: row.sql === null ? null : normalizeSql(row.sql),
  }));
}
// Collapse whitespace only outside SQL strings/quoted identifiers. Literal text,
// identifier spelling, columns, constraints, indexes, triggers and views survive.
function normalizeSql(sql: string): string {
  return sql.match(/'(?:''|[^'])*'|"(?:""|[^"])*"|`(?:``|[^`])*`|\[[^\]]*\]|\s+|[^\s'"`\[]+/g)!.map(token => /^\s+$/.test(token) ? " " : token).join("").trim();
}
function invoke(instance: object, method: string, ...args: unknown[]): void {
  const fn: unknown = Reflect.get(instance, method);
  if (typeof fn !== "function") throw Error(`missing_schema_fixture_method:${method}`);
  Reflect.apply(fn, instance, args);
}
function dropColumn(sql: SqlStorage, table: string, column: string) {
  if (sql.exec<{name:string}>(`PRAGMA table_info(${table})`).toArray().some(row => row.name === column)) sql.exec(`ALTER TABLE ${table} DROP COLUMN ${column}`);
}
function version(sql: SqlStorage, target: number) {
  sql.exec("DELETE FROM _sql_schema_migrations");
  sql.exec("INSERT INTO _sql_schema_migrations VALUES(?,0)", target);
}
function clear(sql: SqlStorage) {
  for (const row of catalog(sql).filter(row => row.type === "view" || row.type === "trigger")) sql.exec(`DROP ${row.type} "${row.name}"`);
  for (const row of catalog(sql).filter(row => row.type === "table" && !row.name.startsWith("sqlite_"))) sql.exec(`DROP TABLE "${row.name}"`);
}

it("preserves every relay SQLite store after fresh creation and supported upgrades", async () => {
  expect(committed).toBeDefined();
  const cases: Record<string, Row[]> = {};
  // An empty, unenrolled gateway avoids credential/data rewriting while exercising
  // the real migration entrypoint and the same predecessor helpers as upgrade tests.
  for (let from = 0; from <= 19; from++) {
    const stub = env.GATEWAY_RELAY.getByName(`gw-golden-schema-${from}`);
    cases[`GatewayRelay/${from === 0 ? "fresh" : `from-v${from}`}`] = await runInDurableObject(stub, async (instance, state) => {
      instance.testRunMigrations();
      const sql = state.storage.sql;
      if (from > 0 && from < 3) { clear(sql); sql.exec("CREATE TABLE _sql_schema_migrations(version INTEGER PRIMARY KEY,applied_at INTEGER NOT NULL)"); version(sql, from); }
      if (from >= 3 && from < 19) {
        if (from < 13) {
          dropFingerprintFixtureTags(sql);
          for (const [table,prefix] of [["gateway_meta","credential"],["device_push_registrations","token"]]) {
            for (const suffix of ["format_version","key_version"]) dropColumn(sql,table!,`${prefix}_${suffix}`);
          }
        }
        else if (from < 14) dropFingerprintFixtureTags(sql);
        else if (from < 17) downgradeRetainedHistoryFixture(sql);
        else downgradeConversationFixture(sql);
        if (from < 15) { sql.exec("DROP TABLE IF EXISTS push_terminal_failure_state"); sql.exec("DROP TABLE IF EXISTS push_failure_coverage"); }
        if (from < 13) {
          // Existing fixture removes key tags; there are no encrypted rows here.
          if (from < 12) {
            sql.exec("DROP TRIGGER IF EXISTS media_blocks_weak_gateway_delete");
            for (const table of ["media_links","media_objects","media_actions","media_object_writes","media_admission_epochs"]) sql.exec(`DROP TABLE ${table}`);
            sql.exec("DROP INDEX IF EXISTS devices_media_ack_expiry");
            sql.exec("DROP INDEX IF EXISTS event_recipients_media_ack");
            for (const name of ["media_ack_replay_json","media_ack_replay_expires_at"]) dropColumn(sql,"devices",name);
            for (const name of ["device_generation","capability_revision_at_event","responsibility","disposition","media_id","disposition_size","disposition_sha256","disposition_reason"]) dropColumn(sql,"event_recipients",name);
          }
          if (from < 11) {
            sql.exec("DROP INDEX channel_parent");
            for (const name of ["parent_channel_id","connector_initial_name","connector_title_owned","root_routing_mode"]) dropColumn(sql,"channels",name);
          }
          if (from < 10) for (const table of ["app_prompt_answers", "app_prompts", "app_control_actions"]) sql.exec(`DROP TABLE ${table}`);
          if (from < 8) for (const name of ["rich_app_socket_nonce", "capability_revision", "capability_names"]) dropColumn(sql,"devices",name);
          if (from < 7) for (const name of ["account_id", "account_generation", "operation_id", "terminal_proof_json"]) dropColumn(sql,"gateway_tombstones",name);
          if (from < 6) sql.exec("DROP TABLE push_deliveries");
          if (from < 5) {
            sql.exec("DROP TABLE device_push_registrations");
            for (const name of ["push_revision", "device_generation"]) dropColumn(sql,"devices",name);
          }
          if (from < 9) sql.exec("DROP TABLE push_provider_admission");
          if (from < 4) { dropColumn(sql,"gateway_meta","hermes_socket_nonce"); dropColumn(sql,"devices","app_socket_nonce"); }
        }
        if (from === 17) {
          const triggers = sql.exec<{name:string;sql:string}>("SELECT name,sql FROM sqlite_master WHERE type='trigger' AND tbl_name='device_push_registrations'").toArray();
          for (const row of triggers) sql.exec(`DROP TRIGGER "${row.name}"`);
          dropColumn(sql,"device_push_registrations","registered_at");
          for (const row of triggers) {
            let body = row.sql;
            const columns = GATEWAY_HEALTH_SCHEMA_COLUMNS.device_push_registrations;
            for (const prefix of ["NEW.","OLD."]) body = body.replaceAll(retainedByteExpression(columns,prefix),retainedByteExpression(columns.filter(column => column !== "registered_at"),prefix));
            sql.exec(body);
          }
        }
        version(sql,from);
      }
      instance.testRunMigrations();
      expect(sql.exec("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version).toBe(19);
      return catalog(sql);
    }).catch(error => { throw new Error(`gateway_schema_fixture:${from}`, { cause: error }); });
  }
  // Independent private schema revisions have no wire-version bump.
  for (const path of ["cleanup", "admission", "push-counts", "cloud-aad", "unifiedpush", "media-writers", "media-columns", "undelivered-ledger"] as const) {
    cases[`GatewayRelay/private-${path}`] = await runInDurableObject(env.GATEWAY_RELAY.getByName(`gw-golden-private-${path}`), (instance,state) => {
      instance.testRunMigrations();
      const sql = state.storage.sql;
      if (path === "undelivered-ledger") {
        downgradeRetainedHistoryFixture(sql);
        version(sql,16);
        for (const row of sql.exec<{name:string;sql:string}>("SELECT name,sql FROM sqlite_master WHERE type='trigger'").toArray()) if (row.name.startsWith("undelivered_bytes_")) sql.exec(`DROP TRIGGER "${row.name}"`);
        dropColumn(sql,"gateway_meta","undelivered_bytes");
      }
      if (path === "cleanup") downgradeRetentionCleanupFixture(sql);
      if (path === "admission") downgradeRetentionAdmissionFixture(sql,state.storage.kv);
      if (path === "push-counts") downgradePushCountsFixture(sql);
      if (path === "cloud-aad") {
        // Same genuine predecessor setup as cloud-history-schema.test.ts.
        const triggers = sql.exec<{name:string;sql:string}>("SELECT name,sql FROM sqlite_master WHERE type='trigger' ORDER BY rowid").toArray();
        for (const row of triggers) sql.exec(`DROP TRIGGER "${row.name}"`);
        for (const table of CLOUD_AAD_TABLES) sql.exec(`ALTER TABLE ${table} DROP COLUMN aad_expires_at`);
        for (const row of triggers) {
          if (CLOUD_AAD_TABLES.some(table => row.name === `cloud_${table}_ciphertext_update`)) continue;
          let body = row.sql;
          for (const table of CLOUD_AAD_TABLES) if (row.name.startsWith(`retained_${table}_`)) {
            const columns = GATEWAY_HEALTH_SCHEMA_COLUMNS[table];
            for (const prefix of ["NEW.","OLD."]) body = body.replaceAll(retainedByteExpression(columns,prefix),retainedByteExpression(columns.filter(column => column !== "aad_expires_at"),prefix));
          }
          sql.exec(body);
        }
        state.storage.kv.delete("cloud-history-schema:v1");
      }
      if (path === "unifiedpush") {
        for (const table of ["device_push_registrations", "push_provider_admission"]) {
          const definition = sql.exec<{sql:string}>("SELECT sql FROM sqlite_master WHERE name=?",table).one().sql;
          const dependents = sql.exec<{sql:string}>("SELECT sql FROM sqlite_master WHERE tbl_name=? AND type IN ('index','trigger') AND sql IS NOT NULL",table).toArray();
          sql.exec(`DROP TABLE ${table}`);
          sql.exec(definition.replace(/,\s*'unifiedpush'/g,""));
          for (const row of dependents) sql.exec(row.sql);
        }
        state.storage.kv.delete("push-provider-schema:v1");
      }
      if (path === "media-columns") {
        downgradeRetainedHistoryFixture(sql);
        version(sql,16);
        dropColumn(sql,"media_admission_epochs","inventory_baseline_id");
        const definition = sql.exec<{sql:string}>("SELECT sql FROM sqlite_master WHERE name='media_actions'").one().sql;
        const predecessor = definition.replace(/submission_event_sequence INTEGER,/, "").replace(/CHECK \(submission_event_sequence IS NULL OR[^]*?submission_event_sequence > 0\)\),/, "");
        expect(predecessor).not.toContain("submission_event_sequence");
        const dependents = sql.exec<{sql:string}>("SELECT sql FROM sqlite_master WHERE tbl_name='media_actions' AND type IN ('index','trigger') AND sql IS NOT NULL").toArray().filter(row => !row.sql.includes("submission_event_sequence"));
        sql.exec("DROP TABLE media_actions");
        sql.exec(predecessor);
        for (const row of dependents) sql.exec(row.sql);
      }
      if (path === "media-writers") {
        // This journal predates retained meters; do not invent a v19 legacy
        // journal whose table rebuild would discard authority triggers.
        downgradeRetainedHistoryFixture(sql);
        version(sql,16);
        const definition = sql.exec<{sql:string}>("SELECT sql FROM sqlite_master WHERE name='media_object_writes'").one().sql;
        const dependents = sql.exec<{sql:string}>("SELECT sql FROM sqlite_master WHERE tbl_name='media_object_writes' AND type IN ('index','trigger') AND sql IS NOT NULL").toArray();
        sql.exec("DROP TABLE media_object_writes");
        sql.exec(definition.replace("'TERMINAL_MARKER','ROTATION_PAYLOAD','HEAD','DELETE'", "'TERMINAL_MARKER','ROTATION_PAYLOAD'"));
        for (const row of dependents) sql.exec(row.sql);
      }
      instance.testRunMigrations();
      return catalog(sql);
    }).catch(error => { throw new Error(`private_schema_fixture:${path}`, { cause: error }); });
  }
  for (const mode of ["paid-fresh", "paid-binary-upgrade"]) {
    cases[`GatewayRelay/${mode}`] = await runInDurableObject(env.GATEWAY_RELAY.getByName(`gw-golden-${mode}`), (instance,state) => {
      instance.testRunMigrations();
      const sql = state.storage.sql, kv = state.storage.kv;
      const plan = new CloudBindingPlan(kv,Date.now,"on");
      plan.record(paidCloudGrant());
      if (mode === "paid-binary-upgrade") {
        const triggers = sql.exec<{name:string;sql:string}>("SELECT name,sql FROM sqlite_master WHERE type='trigger' ORDER BY rowid").toArray();
        for (const row of triggers) sql.exec(`DROP TRIGGER "${row.name}"`);
        for (const row of triggers) {
          let body = row.sql;
          if (row.name.startsWith("retained_")) for (const from of [MAX_RETAINED_BYTES - 65536,MAX_RETAINED_BYTES,MAX_CHANNEL_RETAINED_BYTES]) body = body.replace(new RegExp(`(?<![0-9])${from}(?![0-9])`,"g"),"53687091200");
          sql.exec(body);
        }
        kv.put("cloud:sql-capacity:v1",true);
        kv.delete("cloud:sql-capacity:v2");
      }
      configureCloudHistoryCapacity(sql,kv,plan);
      return catalog(sql);
    });
  }
  for (let from = 0; from <= 10; from++) {
    cases[`EnrollmentToken/${from === 0 ? "fresh" : `from-v${from}`}`] = await runInDurableObject(env.ENROLLMENT_TOKEN.getByName(`golden-token-${from}`), (instance,state) => {
      const sql = state.storage.sql;
      if (from > 0 && from < 3) { clear(sql); sql.exec("CREATE TABLE _sql_schema_migrations(version INTEGER PRIMARY KEY,applied_at INTEGER NOT NULL)"); }
      else if (from > 0) {
        for (const row of catalog(sql).filter(row => row.type === "trigger")) sql.exec(`DROP TRIGGER "${row.name}"`);
        if (from < 10) dropColumn(sql,"enrollment_token","claimed_at");
        if (from < 9) for (const name of ["envelope_format_version","enrollment_signing_key_version","gateway_id_key_version","assigned_gateway_id"]) dropColumn(sql,"enrollment_token",name);
        if (from < 8) for (const prefix of ["token_secret","credential"]) for (const suffix of ["format_version","key_version"]) dropColumn(sql,"enrollment_token",`${prefix}_${suffix}`);
        if (from < 7) dropColumn(sql,"token_tombstones","prepared_gateway_proof_json");
        if (from < 6) for (const name of ["activation_id","gateway_id","gateway_generation","prepared_gateway_verified"]) dropColumn(sql,"token_tombstones",name);
        if (from < 5) {
          for (const name of ["token_do_id","account_id","account_generation","reservation_id","operation_id"]) dropColumn(sql,"token_tombstones",name);
          sql.exec("ALTER TABLE enrollment_token ADD COLUMN token_secret TEXT");
        }
      }
      if (from) version(sql,from);
      invoke(instance,"migrate");
      return catalog(sql);
    });
  }
  for (let from = 0; from <= 5; from++) {
    cases[`RelayAccount/${from === 0 ? "fresh" : `from-v${from}`}`] = await runInDurableObject(env.RELAY_ACCOUNT.getByName(`golden-account-${from}`), (instance,state) => {
      invoke(instance,"applySchema",true);
      const sql = state.storage.sql;
      if (from > 0 && from < 3) { clear(sql); sql.exec("CREATE TABLE _sql_schema_migrations(version INTEGER PRIMARY KEY,applied_at INTEGER NOT NULL)"); }
      else if (from > 0 && from < 5) {
        for (const row of catalog(sql).filter(row => row.type === "trigger")) sql.exec(`DROP TRIGGER "${row.name}"`);
        if (from === 3) {
          for (const name of ["prepared_activation_id","prepared_gateway_id","prepared_gateway_generation","terminal_token_verified","terminal_gateway_verified","terminal_token_proof_json","terminal_directory_proof_json","terminal_gateway_proof_json","media_proof_required","media_admission_epoch","media_qualification_id","cleanup_attempts","cleanup_next_at"]) dropColumn(sql,"reservations",name);
          sql.exec("DROP TABLE inventory_qualification");
        }
        dropColumn(sql,"terminal_account_deletions","child_snapshots_json");
        if (from < 4) sql.exec("DROP TABLE terminal_account_deletions");
      }
      if (from) version(sql,from);
      invoke(instance,"applySchema",true);
      return catalog(sql);
    });
  }
  cases["GatewayDirectory/fresh-kv-only"] = await runInDurableObject(env.GATEWAY_DIRECTORY.getByName("golden-directory"), (_instance,state) => catalog(state.storage.sql));
  cases["AbuseGuard/fresh-kv-only"] = await runInDurableObject(env.ABUSE_GUARD.getByName("golden-abuse"), (_instance,state) => catalog(state.storage.sql));
  cases["AbuseGuard/mailbox"] = await runInDurableObject(env.ABUSE_GUARD.getByName("golden-abuse-mailbox"), (instance,state) => { invoke(instance,"guestStore"); return catalog(state.storage.sql); });
  cases["ApnsProviderCredentials/fresh"] = await runInDurableObject(env.APNS_PROVIDER_CREDENTIALS.getByName("golden-apns"), (instance,state) => { invoke(instance,"initialize"); return catalog(state.storage.sql); });
  const f = await fixture();
  const mailbox = env.GATEWAY_RELAY.getByName(f.binding);
  await mailbox.initializeMailbox({ binding: f.binding, connector: f.connector.device, expires: Date.now()+600000 });
  cases["GatewayRelay/mailbox"] = await runInDurableObject(mailbox, (_instance,state) => catalog(state.storage.sql));

  // Keep the full fresh catalog once, then exact row deltas for each upgrade.
  // This avoids duplicating hundreds of unchanged trigger definitions per case.
  const output: Record<string, unknown> = {};
  for (const [name, rows] of Object.entries(cases)) {
    const store = name.split("/")[0]!;
    const baseline = cases[`${store}/fresh`];
    if (!baseline || name === `${store}/fresh`) { output[name] = rows; continue; }
    const key = (row: Row) => `${row.type}/${row.name}`;
    const before = new Map(baseline.map(row => [key(row),row]));
    const after = new Map(rows.map(row => [key(row),row]));
    output[name] = { relativeTo: `${store}/fresh`, removed: baseline.filter(row => !after.has(key(row))).map(key), changedOrAdded: rows.filter(row => JSON.stringify(row) !== JSON.stringify(before.get(key(row)))) };
  }
  await expect(JSON.stringify(output,null,2)+"\n").toMatchFileSnapshot("./golden/schema.json");
}, 60_000);
