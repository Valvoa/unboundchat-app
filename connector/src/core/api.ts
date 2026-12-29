// SPDX-License-Identifier: MIT
/**
 * Contract between the connector core and its command line. The core lane
 * implements these in `src/core/`; the CLI lane only calls them.
 */

import type { OpenClawBindingConfig } from "../openclaw/binding";

export type BindingConfig = HermesBindingConfig | OpenClawBindingConfig;

/** One binding connects one local agent. */
export interface HermesBindingConfig {
  readonly id: string;
  readonly kind: "hermes";
  readonly profile: string;
  readonly createdAt: string;
}

export interface ConnectorConfig {
  readonly autoUpdate?: boolean;
  /** Same release channel and signing authority used at installation. */
  readonly releaseBaseUrl?: string;
  readonly engine?: { readonly kind: "hermes" } | { readonly kind: "openclaw"; readonly gatewayUrl: string };
  readonly hermes?: import("./hermes-title-sync").HermesStateConfig;
  readonly devPlaintext?: boolean;
  readonly bootPairFile?: string;
  readonly e2e?: {
    readonly binding?: string;
    readonly witness?: { readonly url: string; readonly publicKey: string };
  } & ({
    readonly port: number;
    readonly tlsKey: string;
    readonly tlsCert: string;
    readonly hosted?: never;
  } | {
    readonly hosted: { readonly url: string; readonly binding: string; readonly profile: string };
    readonly port?: never;
    readonly tlsKey?: never;
    readonly tlsCert?: never;
  });
  /** Directory owning the SQLite log, media and keys; created with 0700. */
  readonly dataDir: string;
  /** Hermes dials this on localhost; never bind a public interface by default. */
  readonly listen: { readonly host: string; readonly port: number };
  readonly logLevel?: "info" | "debug";
}

export interface BindingStatus {
  readonly pairing?: { readonly active?: boolean; readonly state: string; readonly enrollment?: string; readonly devices: readonly string[]; readonly mailboxUrl?: string; readonly witness: string };
  readonly id: string;
  readonly profile: string;
  readonly hermesConnected: boolean;
  readonly kind?: BindingConfig["kind"];
  readonly openclawAuthConfigured?: boolean;
  readonly openclawReachability?: "reachable" | "unknown";
  readonly openclawState?: "connecting" | "pairing_pending" | "connected" | "disconnected" | "failed";
  readonly mcpUrl?: string;
  readonly lastSeenAt: string | null;
  readonly queuedToApp: number;
  readonly queuedToHermes: number;
  readonly conversations: number;
}

export interface ConnectorStatus {
  readonly updateBusy?: boolean;
  readonly hermesBinary?: string | null;
  readonly version: string;
  readonly uptimeMs: number;
  readonly listenUrl: string;
  readonly bindings: readonly BindingStatus[];
  readonly storage: { readonly path: string; readonly bytes: number };
}

export interface RunningConnector {
  readonly listenUrl: string;
  status(): ConnectorStatus;
  stop(): Promise<void>;
}

/** Result of adding a binding: the one-time token Hermes uses to enroll. */
export interface NewBinding {
  readonly binding: HermesBindingConfig;
  /** Shown once to the operator; only its hash is stored. */
  readonly enrollmentToken: string;
  /** The `hermes ... gateway enroll` arguments for this binding. */
  readonly hermesEnrollArgs: readonly string[];
  readonly hermesEnrollEnv?: Readonly<Record<string, string>>;
}

export interface ConnectorCore {
  startConnector(config: ConnectorConfig): Promise<RunningConnector>;
  listBindings(dataDir: string): Promise<readonly BindingConfig[]>;
  createBinding(
    config: ConnectorConfig,
    profile: string,
  ): Promise<NewBinding>;
  createOpenClawBinding?(config: ConnectorConfig, profile: string, gatewayUrl: string): Promise<OpenClawBindingConfig>;
  removeBinding(dataDir: string, bindingId: string): Promise<void>;
  /** Content-free recent operational log lines for `logs`. */
  readLog(dataDir: string, limit: number): Promise<readonly string[]>;
}
