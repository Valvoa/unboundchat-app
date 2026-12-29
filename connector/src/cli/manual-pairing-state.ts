// SPDX-License-Identifier: MIT
import { Database } from "bun:sqlite";
import { existsSync, lstatSync, readFileSync } from "node:fs";
import { join } from "node:path";
import type { ConnectorConfig } from "../core/api";
import type { BootInput } from "../e2e/boot-pairing";
import { canonical, C, cat, unhex, verify } from "../e2e/crypto";
import { E2EStore, purgeE2EBinding } from "../e2e/store";
import { domain } from "../e2e/wire";
import { CliError } from "./args";

export function manualPairingRefused(paired = false): CliError {
  return new CliError(paired ? "This server is already paired. Use its existing paired device to manage it." :
    'This pairing attempt cannot resume. Tap "Pair this device" again in the app for a new command.', 1, "pair_used");
}
function removedCommittedBinding(db: Database, config: ConnectorConfig): string | undefined {
  const lists = db.query<{ binding: string }, []>("SELECT binding FROM e2e_state WHERE kind='list'").all();
  if (!lists.length) return;
  const binding = config.e2e?.hosted?.binding;
  // Kinds and binding IDs are plaintext; only payloads are sealed. The runtime
  // writes this exact marker only after the relay confirms mailbox_deleted.
  if (!binding || lists.length !== 1 || lists[0]!.binding !== binding ||
      !db.query("SELECT 1 FROM e2e_state WHERE binding=? AND kind='hosted_binding_removed' AND id='current'").get(binding) ||
      db.query("SELECT 1 FROM e2e_state WHERE kind='boot_pair' AND binding<>? LIMIT 1").get(binding)) throw manualPairingRefused(true);
  return binding;
}
/** Read-only early refusal avoids stopping an already paired service. The
 * stopped-service check below remains authoritative against a concurrent commit.
 */
export function assertManualPairingUncommitted(config: ConnectorConfig): void {
  if (config.e2e && !config.e2e.hosted) throw manualPairingRefused(true);
  const path = join(config.dataDir, "delivery.sqlite");
  if (!existsSync(path)) return;
  const db = new Database(path, { readonly: true });
  try {
    if (db.query("SELECT 1 FROM sqlite_master WHERE name='e2e_state'").get()) removedCommittedBinding(db, config);
  } finally { db.close(); }
}
function privateBytes(path: string): Buffer {
  const st = lstatSync(path);
  // System installs run as root over the dedicated service user's private files.
  if (!st.isFile() || st.isSymbolicLink() || st.mode & 0o077 || process.getuid?.() !== 0 && st.uid !== process.getuid?.()) throw Error("unsafe_boot_input");
  return readFileSync(path);
}

/** Called only with the service stopped. Keep the DB open until both install
 * files are written, then retire exactly the proved provisional or removed route.
 */
export function prepareManualPairing(config: ConnectorConfig, input: BootInput, log: (code: string) => void): { retire(): void; close(): void } {
  const path = join(config.dataDir, "delivery.sqlite"), boot = join(config.dataDir, "boot-pair.json");
  const db = existsSync(path) ? new Database(path, { strict: true }) : undefined;
  let store: E2EStore | undefined;
  let retire: string | undefined;
  let removed: string | undefined;
  try {
    if (config.e2e && !config.e2e.hosted) throw manualPairingRefused(true);
    if (db) {
      db.exec("PRAGMA busy_timeout=5000; PRAGMA foreign_keys=ON;");
      if (db.query("SELECT 1 FROM sqlite_master WHERE name='e2e_state'").get()) {
        // Receipt delivery never grants reset; only confirmed mailbox removal
        // lets a fresh binding replace committed authority.
        removed = removedCommittedBinding(db, config);
        if (removed) {
          if (input.setup.binding === removed) throw manualPairingRefused();
          retire = removed;
        } else {
          const rows = db.query<{ binding: string }, []>("SELECT binding FROM e2e_state WHERE kind='boot_pair'").all();
          if (rows.length) {
            const key = privateBytes(join(config.dataDir, "e2e-wrapping.key"));
            try { store = new E2EStore(db, key); } finally { key.fill(0); }
            store.recoverLegacyBufferKey(log);
            for (const row of rows) {
              const state = store.get<{ setup: BootInput["setup"]; secret: string | null; candidate_token?: string; state: string }>(row.binding, "boot_pair")!;
              if (state.state === "paired") throw manualPairingRefused(true);
              if (rows.length !== 1 || row.binding !== config.e2e?.hosted?.binding || state.setup.provider !== "manual" ||
                  !["pending", "announced", "expired", "cancelled"].includes(state.state)) throw manualPairingRefused();
              const exact = state.setup.expires > Date.now() && ["pending", "announced"].includes(state.state) &&
                canonical(state.setup) === canonical(input.setup) && state.secret === input.secret && state.candidate_token === input.candidate_token;
              if (exact) log("manual_pairing_resumed");
              else {
                if (input.setup.binding === row.binding) throw manualPairingRefused();
                retire = row.binding;
              }
            }
          } else if (config.e2e?.hosted) {
            // A previous installer may have stopped before importing its input.
            if (db.query("SELECT 1 FROM bindings LIMIT 1").get()) throw manualPairingRefused();
            checkUnconsumed();
          }
        }
      } else if (config.e2e) throw manualPairingRefused();
    } else if (config.e2e?.hosted) checkUnconsumed();
    return {
      retire() {
        if (retire && db) db.transaction(() => {
          // Recheck authority at the destructive boundary as well.
          const current = removedCommittedBinding(db, config);
          if (removed ? current !== retire : current !== undefined) throw manualPairingRefused(true);
          purgeE2EBinding(db, retire!);
          db.query("DELETE FROM bindings WHERE id=?").run(retire!);
        }).immediate();
        if (retire) log(removed ? "manual_pairing_replaced_removed" : "manual_pairing_replaced");
      },
      close() { store?.destroy(); db?.close(); },
    };
  } catch (error) { store?.destroy(); db?.close(); throw error; }

  function checkUnconsumed(): void {
    if (!existsSync(boot)) throw manualPairingRefused();
    const old = JSON.parse(privateBytes(boot).toString("utf8")) as BootInput;
    if (old.setup.provider !== "manual" || old.setup.binding !== config.e2e!.hosted!.binding ||
        !verify(unhex(old.setup.device.sign_key), cat(domain("boot-setup"), C(old.setup)), unhex(old.setup_signature))) throw manualPairingRefused();
    const exact = old.setup.expires > Date.now() && canonical(old) === canonical(input);
    if (exact) log("manual_pairing_resumed");
    else {
      if (old.setup.binding === input.setup.binding) throw manualPairingRefused();
      retire = old.setup.binding;
    }
  }
}
