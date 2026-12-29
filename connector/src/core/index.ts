// SPDX-License-Identifier: MIT
import type { ConnectorCore, ConnectorConfig, RunningConnector } from "./api";
import { purgeE2EBinding } from "../e2e/store";
import { DeliveryStore, type StorageLimits } from "./store";
import { MediaService } from "./media";
import { startServer } from "./server";
import { loopback } from "../shared/security";
import { requireValue } from "../shared/errors";
import type { AppTransport } from "./app-transport";
import type { CommitHooks } from "./application";
export interface CoreOptions extends CommitHooks {
  readonly homeTarget?: typeof import('./hermes-home-target').reconcileHermesHomeTarget;
  readonly titleSync?: import("./hermes-title-sync").TitleSyncOptions;
  readonly limits?: Partial<StorageLimits>;
  readonly transport?: (store: DeliveryStore) => AppTransport | Promise<AppTransport>;
}
export function createConnectorCore(options: CoreOptions = {}): ConnectorCore {
  const open = (dir: string) => new DeliveryStore(dir, options.limits);
  return {
    async startConnector(config: ConnectorConfig): Promise<RunningConnector> {
      requireValue(loopback(config.listen.host), "loopback_required");
      requireValue(!config.bootPairFile || !!config.e2e?.hosted, "boot_hosted_required");
      requireValue(!config.devPlaintext || !config.e2e?.hosted, "downgrade_refused");
      const store = open(config.dataDir);
      try {
        requireValue(!config.devPlaintext || !store.db.query("SELECT 1 FROM e2e_state WHERE kind='list' LIMIT 1").get(), "downgrade_refused");
        return await startServer(config, store, options);
      }
      catch (error) {
        store.close();
        throw error;
      }
    },
    async listBindings(dataDir) {
      const store = open(dataDir);
      try {
        return store.bindings();
      }
      finally {
        store.close();
      }
    },
    async createBinding(config, profile) {
      requireValue(loopback(config.listen.host), "loopback_required");
      const store = open(config.dataDir);
      try {
        const result = store.createBinding(profile);
        const base = `http://${config.listen.host === "::1" ? "[::1]" : config.listen.host}:${config.listen.port}`;
        return { ...result, hermesEnrollEnv: { GATEWAY_RELAY_IDP_CLIENT_ID: "", GATEWAY_RELAY_IDP_CLIENT_SECRET: "", GATEWAY_RELAY_IDP_TOKEN_URL: `${base}/relay/idp/${result.binding.id}/${result.enrollmentToken}` }, hermesEnrollArgs: ["--profile", profile, "gateway", "enroll", "--connector-url", `http://${config.listen.host === "::1" ? "[::1]" : config.listen.host}:${config.listen.port}`, "--token", result.enrollmentToken, "--gateway-id", result.binding.id] };
      }
      finally {
        store.close();
      }
    },
    async createOpenClawBinding(config, profile, gatewayUrl) {
      requireValue(loopback(config.listen.host), "loopback_required");
      const url = new URL(gatewayUrl);
      requireValue(url.protocol === "ws:" && loopback(url.hostname.replace(/^\[|\]$/g, "")) && !url.username && !url.password && !url.search && !url.hash, "loopback_required");
      const store = open(config.dataDir);
      try {
        return store.createOpenClawBinding(profile, url.href);
      } finally { store.close(); }
    },
    async removeBinding(dataDir, id) {
      const store = open(dataDir);
      try {
        store.transaction(() => {
          purgeE2EBinding(store.db, id);
          store.db.query("DELETE FROM bindings WHERE id=?").run(id);
          store.log("binding_removed");
        });
        new MediaService(store);
      }
      finally {
        store.close();
      }
    },
    async readLog(dataDir, limit) {
      const store = open(dataDir);
      try {
        return store.logs(limit);
      }
      finally {
        store.close();
      }
    },
  };
}
export const connectorCore: ConnectorCore = createConnectorCore();
export const startConnector = connectorCore.startConnector;
export const listBindings = connectorCore.listBindings;
export const createBinding = connectorCore.createBinding;
export const removeBinding = connectorCore.removeBinding;
export const readLog = connectorCore.readLog;
