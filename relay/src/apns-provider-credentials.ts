// SPDX-License-Identifier: MIT
import { DurableObject } from "cloudflare:workers";
import { openApnsProviderJson, sealApnsProviderJson, sha256,
  verifyApnsProviderProof, operationalWriteKeyVersion,
  type ApnsProviderProofInput, type InternalProofKeyEnvironment,
  type OperationalKeyUsage } from "./crypto";
import { APNS_PROVIDER_OWNER, type ApnsEnvironment, type ApnsIssuerToken } from "./apns";
export { APNS_PROVIDER_OWNER } from "./apns";
import { OperationControl, sameOperationIdentity, type OperationIdentity,
  type OperationHold, type OperationPermit, type OperationChangeInput } from "./operation-control";

const REUSE_MS = 40 * 60 * 1000;
const ISSUANCE_FLOOR_MS = 20 * 60 * 1000;
export interface ApnsConfiguration {
  teamId: string;
  keyId: string;
  privateKey: string;
  credentialRevision: string;
  environment: ApnsEnvironment;
  topic: string;
}
interface ProviderEnvironment extends InternalProofKeyEnvironment {
  RELAY_OPERATIONAL_KEYS?: string;
  RELAY_OPERATIONAL_KEY_VERSION?: string;
  APNS_PROVIDER_CREDENTIALS: DurableObjectNamespace<ApnsProviderCredentials>;
  HERMES_APNS_ENABLED?: string;
  APNS_TEAM_ID?: string;
  APNS_KEY_ID?: string;
  APNS_PRIVATE_KEY?: string;
  APNS_CREDENTIAL_REVISION?: string;
  APNS_ENVIRONMENT?: string;
  APNS_TOPIC?: string;
  RELAY_OPERATIONS_MODE?: string;
}
export function readApnsConfiguration(env: Partial<ProviderEnvironment>): ApnsConfiguration | null {
  if (env.HERMES_APNS_ENABLED !== "true" || env.RELAY_OPERATIONS_MODE !== "serving" ||
      typeof env.APNS_TEAM_ID !== "string" || !/^[A-Z0-9]{10}$/.test(env.APNS_TEAM_ID) ||
      typeof env.APNS_KEY_ID !== "string" || !/^[A-Z0-9]{10}$/.test(env.APNS_KEY_ID) ||
      typeof env.APNS_CREDENTIAL_REVISION !== "string" ||
      !/^[A-Za-z0-9_-]{1,100}$/.test(env.APNS_CREDENTIAL_REVISION) ||
      (env.APNS_ENVIRONMENT !== "sandbox" && env.APNS_ENVIRONMENT !== "production") ||
      typeof env.APNS_TOPIC !== "string" || !/^[A-Za-z0-9][A-Za-z0-9.-]{0,199}$/.test(env.APNS_TOPIC) ||
      typeof env.APNS_PRIVATE_KEY !== "string" || privateKeyBytes(env.APNS_PRIVATE_KEY) === null) return null;
  return { teamId: env.APNS_TEAM_ID, keyId: env.APNS_KEY_ID, privateKey: env.APNS_PRIVATE_KEY,
    credentialRevision: env.APNS_CREDENTIAL_REVISION, environment: env.APNS_ENVIRONMENT, topic: env.APNS_TOPIC };
}
export function sameApnsConfiguration(a: ApnsConfiguration, b: ApnsConfiguration | null): boolean {
  return b !== null && a.teamId === b.teamId && a.keyId === b.keyId && a.privateKey === b.privateKey &&
    a.credentialRevision === b.credentialRevision && a.environment === b.environment && a.topic === b.topic;
}
export async function apnsConfigurationHash(configuration: ApnsConfiguration): Promise<string> {
  return sha256(JSON.stringify(["unboundchat-apns-configuration:v1", configuration.teamId,
    configuration.keyId, await sha256(configuration.privateKey), configuration.credentialRevision,
    configuration.environment, configuration.topic]));
}
interface TokenRow extends Record<string, SqlStorageValue> {
  revision: number;
  configuration_hash: string;
  issued_at: number;
  reuse_until: number;
  key_version: number;
  nonce: ArrayBuffer;
  ciphertext: ArrayBuffer;
}
function base64url(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
}
// Validate the complete PEM envelope and decode only its captured body. Signing
// uses this same parser, rather than stripping arbitrary marker occurrences.
function privateKeyBytes(value: string): Uint8Array | null {
  if (value.length > 4096) return null;
  const match = /^-----BEGIN PRIVATE KEY-----\s+([A-Za-z0-9+/=\s]+)-----END PRIVATE KEY-----\s*$/.exec(value);
  if (match === null) return null;
  const encoded = match[1]!.replace(/\s/g, "");
  if (encoded.length === 0 || encoded.length % 4 !== 0 || !/^[A-Za-z0-9+/]+={0,2}$/.test(encoded)) return null;
  try {
    const binary = atob(encoded);
    if (btoa(binary) !== encoded) return null;
    return Uint8Array.from(binary, character => character.charCodeAt(0));
  } catch (error) {
    // Malformed credential input is refused without exposing its contents.
    void error;
    return null;
  }
}
async function signProviderJwt(configuration: ApnsConfiguration, issuedAt: number): Promise<string> {
  const bytes = privateKeyBytes(configuration.privateKey);
  if (bytes === null) throw new Error("invalid_apns_private_key");
  const key = await crypto.subtle.importKey("pkcs8", bytes,
    { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const encoder = new TextEncoder();
  const head = base64url(encoder.encode(JSON.stringify({ alg: "ES256", kid: configuration.keyId })));
  const claims = base64url(encoder.encode(JSON.stringify({ iss: configuration.teamId, iat: Math.floor(issuedAt / 1000) })));
  const input = `${head}.${claims}`;
  const signature = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, encoder.encode(input)));
  if (signature.byteLength !== 64) throw new Error("apns_signature_format_invalid");
  return `${input}.${base64url(signature)}`;
}

/** Single provider-owned credential object. Its floor survives JWT expiry,
 * cancellation and restart; this object does not belong to any app account. */
export class ApnsProviderCredentials extends DurableObject<ProviderEnvironment> {
  private tail: Promise<void> = Promise.resolve();
  private admitted = 0;
  private schemaReady = false;
  private originalConfiguration: ApnsConfiguration | null = null;
  private permanentlyLost = false;
  private readonly operationControl: OperationControl;
  private activeIssueHold: OperationHold | null = null;

  constructor(ctx: DurableObjectState, env: ProviderEnvironment) {
    super(ctx, env);
    // Namespace/owner are deployment authority, independent of every account.
    // Inspection never seeds the private issuer SQL schema.
    this.operationControl = new OperationControl(ctx.storage, env,
      () => this.providerIdentity(), undefined, () => true);
  }
  private providerIdentity(): Extract<OperationIdentity, { kind: "provider" }> | null {
    const providerDoId = this.ctx.id.toString();
    return providerDoId === this.env.APNS_PROVIDER_CREDENTIALS.idFromName(APNS_PROVIDER_OWNER).toString()
      ? { kind: "provider", provider: "apns", providerDoId } : null;
  }
  private assertProviderIdentity(identity: OperationIdentity): void {
    const actual = this.providerIdentity();
    if (actual === null || !sameOperationIdentity(actual, identity)) throw new Error("apns_provider_refused");
  }
  private providerDrain() {
    const drain = this.operationControl.drainStatus();
    // A queued invocation has not yet created its native crypto hold. Its
    // actual serial tail is still owned and cannot certify an idle owner.
    return this.admitted > 0 && drain.state === "DRAINED"
      ? { ...drain, state: "DRAINING" as const, active: this.admitted } : drain;
  }
  inspectOperation(identity: OperationIdentity) {
    this.assertProviderIdentity(identity);
    let schemaVersion: number | null = null;
    let schemaStatus: "EMPTY" | "SUPPORTED" | "UNSUPPORTED" = "UNSUPPORTED";
    let providerState: { floor: number; revision: number; configurationHash: string | null } | null = null;
    try {
      if (!this.hasStoredSchema()) {
        schemaVersion = 0; schemaStatus = "EMPTY";
        providerState = { floor: 0, revision: 0, configurationHash: null };
      } else {
        this.initialize();
        const floor = this.ctx.storage.sql.exec<{ last_issued_at: number; revision: number }>("SELECT last_issued_at,revision FROM provider_floor WHERE singleton=1").one();
        const row = this.ctx.storage.sql.exec<TokenRow>("SELECT * FROM provider_token WHERE singleton=1").toArray()[0];
        if (!Number.isSafeInteger(floor.last_issued_at) || floor.last_issued_at < 0 ||
          !Number.isSafeInteger(floor.revision) || floor.revision < 0 ||
          row !== undefined && (!/^[0-9a-f]{64}$/.test(row.configuration_hash) || row.revision !== floor.revision || row.issued_at !== floor.last_issued_at || row.reuse_until !== row.issued_at + REUSE_MS)) {
          throw new Error("apns_provider_lineage_unknown");
        }
        schemaVersion = 1; schemaStatus = "SUPPORTED";
        providerState = { floor: floor.last_issued_at, revision: floor.revision, configurationHash: row?.configuration_hash ?? null };
      }
    } catch { /* Unsupported/unknown private state remains explicit; never an empty key proof. */ }
    const operation = this.operationControl.inspect();
    return { identity: this.providerIdentity()!, operation: { ...operation, drain: this.providerDrain() },
      schemaVersion, schemaStatus, providerState, inventoryQualified: false as const };
  }
  inspectOperationalKeyUsage(identity: OperationIdentity) {
    const inspected = this.inspectOperation(identity);
    const known = inspected.schemaStatus !== "UNSUPPORTED" && inspected.operation.state !== "UNKNOWN" &&
      inspected.operation.drain.state === "DRAINED";
    const rows = known && inspected.schemaVersion === 1
      ? this.ctx.storage.sql.exec<TokenRow>("SELECT * FROM provider_token WHERE singleton=1").toArray() : [];
    return { identity: this.providerIdentity()!, state: known ? "KNOWN" as const : "UNKNOWN" as const,
      operationalKeysKnown: known, keyPurposes: rows.map(row => ({ family: "operational" as const,
        purpose: "apns_provider_token" as const, formatVersion: 2 as const, keyVersion: row.key_version,
        recordCount: 1, byteCount: row.nonce.byteLength + row.ciphertext.byteLength })),
      requiresLegacyInternalKey: false, inventoryQualified: false as const };
  }
  async drainOperation(identity: OperationIdentity) {
    this.assertProviderIdentity(identity);
    await this.tail; // Original invocation/crypto joins; no timeout resets debt.
    this.assertProviderIdentity(identity);
    return this.providerDrain();
  }
  changeOperation(input: OperationChangeInput) {
    // Pause persistence closes admission synchronously, before native signing
    // can settle. Shared provider ownership is never an account deletion target.
    return this.operationControl.change(input);
  }

  private owned<T>(work: () => Promise<T>): Promise<T> {
    if (this.admitted >= 256) return Promise.reject(new Error("apns_provider_busy"));
    this.admitted++;
    const result = this.tail.then(work);
    // Failure stays visible to its original caller. Serial ownership is released
    // only after the actual crypto/storage invocation has settled.
    this.tail = result.then(() => undefined, () => undefined);
    void result.finally(() => { this.admitted--; }).catch(() => undefined);
    return result;
  }
  private current(configuration: ApnsConfiguration): void {
    if (this.activeIssueHold !== null) this.operationControl.recheck(this.activeIssueHold);
    if (this.permanentlyLost || !sameApnsConfiguration(configuration, readApnsConfiguration(this.env))) {
      this.permanentlyLost = true;
      throw new Error("apns_configuration_departed");
    }
  }
  private async authenticate(input: ApnsProviderProofInput, proof: string,
    operation: ApnsProviderProofInput["operation"]): Promise<ApnsConfiguration> {
    const configuration = readApnsConfiguration(this.env);
    if (this.originalConfiguration !== null && !sameApnsConfiguration(this.originalConfiguration, configuration)) this.permanentlyLost = true;
    if (configuration === null || this.permanentlyLost || input.operation !== operation ||
        input.ownerId !== this.ctx.id.toString() ||
        input.ownerId !== this.env.APNS_PROVIDER_CREDENTIALS.idFromName(APNS_PROVIDER_OWNER).toString()) {
      throw new Error("apns_provider_refused");
    }
    if (this.originalConfiguration !== null && !sameApnsConfiguration(this.originalConfiguration, configuration)) {
      this.permanentlyLost = true;
      throw new Error("apns_configuration_departed");
    }
    this.originalConfiguration ??= configuration;
    const hash = await apnsConfigurationHash(configuration);
    this.current(configuration);
    if (input.configurationHash !== hash || !await verifyApnsProviderProof(input, proof, this.env)) {
      throw new Error("apns_provider_refused");
    }
    this.current(configuration);
    if (input.expiresAt <= Date.now()) throw new Error("apns_provider_proof_expired");
    return configuration;
  }
  private async authenticateControl(input: ApnsProviderProofInput, proof: string,
    operation: "inspect" | "retire"): Promise<void> {
    // Disabling issuance must not hide the provider's encrypted key debt.
    // This purpose-bound maintenance proof grants no APNs send authority.
    if (input.operation !== operation || input.ownerId !== this.ctx.id.toString() ||
        input.ownerId !== this.env.APNS_PROVIDER_CREDENTIALS.idFromName(APNS_PROVIDER_OWNER).toString() ||
        !await verifyApnsProviderProof(input, proof, this.env) || input.expiresAt <= Date.now()) {
      throw new Error("apns_provider_refused");
    }
    if (operation === "retire" && this.env.RELAY_OPERATIONS_MODE !== "serving") {
      throw new Error("apns_provider_retirement_unavailable");
    }
    if (this.hasStoredSchema()) {
      this.initialize();
      const row = this.ctx.storage.sql.exec<TokenRow>("SELECT * FROM provider_token WHERE singleton=1").toArray()[0];
      if (row !== undefined && row.configuration_hash !== input.configurationHash) throw new Error("apns_provider_refused");
    }
  }
  private hasStoredSchema(): boolean {
    return this.ctx.storage.sql.exec<{ count: number }>("SELECT COUNT(*) AS count FROM sqlite_master WHERE type='table' AND name NOT GLOB 'sqlite_*' AND name NOT IN ('_cf_KV','_cf_METADATA')").one().count > 0;
  }
  private initialize(): void {
    if (this.schemaReady) return;
    const sql = this.ctx.storage.sql;
    this.ctx.storage.transactionSync(() => {
      const tables = sql.exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type='table' AND name NOT GLOB 'sqlite_*' AND name NOT IN ('_cf_KV','_cf_METADATA')").toArray();
      if (tables.length === 0) {
        sql.exec("CREATE TABLE _sql_schema_migrations(version INTEGER PRIMARY KEY,applied_at INTEGER NOT NULL)");
        sql.exec("CREATE TABLE provider_floor(singleton INTEGER PRIMARY KEY CHECK(singleton=1),last_issued_at INTEGER NOT NULL,revision INTEGER NOT NULL)");
        sql.exec("INSERT INTO provider_floor VALUES(1,0,0)");
        sql.exec("CREATE TABLE provider_token(singleton INTEGER PRIMARY KEY CHECK(singleton=1),revision INTEGER NOT NULL,configuration_hash TEXT NOT NULL,issued_at INTEGER NOT NULL,reuse_until INTEGER NOT NULL,key_version INTEGER NOT NULL,nonce BLOB NOT NULL,ciphertext BLOB NOT NULL)");
        sql.exec("INSERT INTO _sql_schema_migrations VALUES(1,?)", Date.now());
      } else if (tables.length !== 3 || !tables.every(t => ["_sql_schema_migrations", "provider_floor", "provider_token"].includes(t.name)) ||
          sql.exec<{ version: number }>("SELECT MAX(version) AS version FROM _sql_schema_migrations").one().version !== 1) {
        throw new Error("apns_provider_schema_unknown");
      }
    });
    this.schemaReady = true;
  }
  issue(input: ApnsProviderProofInput, proof: string): Promise<ApnsIssuerToken> {
    input = Object.freeze({ ...input });
    if (this.providerIdentity() === null) return Promise.reject(new Error("apns_provider_refused"));
    // Close admission synchronously, and preserve the original permit across
    // serial waiting. Resume must not lend a newer revision to a queued call.
    const originalDrain = this.operationControl.drainStatus();
    if (!originalDrain.bounded || originalDrain.unknown > 0) return Promise.reject(new Error("apns_provider_native_debt_unknown"));
    let permit: OperationPermit;
    try { permit = this.operationControl.admission(); }
    catch (error) { return Promise.reject(error); }
    return this.owned(async () => {
      this.operationControl.recheck(permit);
      const hold = this.operationControl.beginIo("crypto");
      this.activeIssueHold = hold;
      try {
      const configuration = await this.authenticate(input, proof, "issue");
      this.initialize();
      const sql = this.ctx.storage.sql;
      const now = Date.now();
      const floor = sql.exec<{ last_issued_at: number; revision: number }>("SELECT last_issued_at,revision FROM provider_floor WHERE singleton=1").one();
      if (!Number.isSafeInteger(floor.last_issued_at) || floor.last_issued_at < 0 || floor.last_issued_at > now) throw new Error("apns_provider_clock_refused");
      const row = sql.exec<TokenRow>("SELECT * FROM provider_token WHERE singleton=1").toArray()[0];
      if (row !== undefined && row.configuration_hash === input.configurationHash && row.reuse_until > now) {
        if (row.issued_at !== floor.last_issued_at || row.revision !== floor.revision ||
            row.reuse_until !== row.issued_at + REUSE_MS) throw new Error("apns_provider_lineage_unknown");
        const saved = await openApnsProviderJson<ApnsIssuerToken>({ formatVersion: 2, keyVersion: row.key_version,
          nonce: row.nonce, ciphertext: row.ciphertext }, { ownerId: input.ownerId,
          configurationHash: row.configuration_hash, revision: row.revision }, this.env);
        this.current(configuration);
        if (saved.configurationHash !== row.configuration_hash || saved.issuedAt !== row.issued_at ||
            saved.reuseUntil !== row.reuse_until || typeof saved.token !== "string" || saved.token.length > 2048 ||
            !/^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$/.test(saved.token)) throw new Error("apns_provider_lineage_unknown");
        if (row.key_version !== operationalWriteKeyVersion(this.env)) {
          const sealed = await sealApnsProviderJson(saved, { ownerId: input.ownerId,
            configurationHash: row.configuration_hash, revision: row.revision }, this.env);
          this.current(configuration);
          sql.exec("UPDATE provider_token SET key_version=?,nonce=?,ciphertext=? WHERE singleton=1 AND revision=? AND configuration_hash=? AND key_version=?",
            sealed.keyVersion, sealed.nonce, sealed.ciphertext, row.revision, row.configuration_hash, row.key_version);
        }
        if (saved.reuseUntil <= Date.now() || input.expiresAt <= Date.now()) throw new Error("apns_provider_expired");
        return saved;
      }
      if (floor.last_issued_at > 0 && now < floor.last_issued_at + ISSUANCE_FLOOR_MS) throw new Error("apns_provider_issuance_floor");
      if (!Number.isSafeInteger(floor.revision) || floor.revision < 0 || floor.revision >= Number.MAX_SAFE_INTEGER) throw new Error("apns_provider_revision_exhausted");
      const revision = floor.revision + 1;
      // This durable reservation precedes signing: a crash cannot cause an
      // immediate second issuance even if no token ciphertext reached commit.
      sql.exec("UPDATE provider_floor SET last_issued_at=?,revision=? WHERE singleton=1 AND revision=?", now, revision, floor.revision);
      const token = await signProviderJwt(configuration, now);
      this.current(configuration);
      const result = { token, issuedAt: now, reuseUntil: now + REUSE_MS, configurationHash: input.configurationHash };
      const sealed = await sealApnsProviderJson(result,
        { ownerId: input.ownerId, configurationHash: input.configurationHash, revision }, this.env);
      this.current(configuration);
      if (input.expiresAt <= Date.now() || result.reuseUntil <= Date.now()) throw new Error("apns_provider_proof_expired");
      this.ctx.storage.transactionSync(() => {
        const actual = sql.exec<{ revision: number; last_issued_at: number }>("SELECT revision,last_issued_at FROM provider_floor WHERE singleton=1").one();
        if (actual.revision !== revision || actual.last_issued_at !== now) throw new Error("apns_provider_lineage_unknown");
        sql.exec("INSERT INTO provider_token VALUES(1,?,?,?,?,?,?,?) ON CONFLICT(singleton) DO UPDATE SET revision=excluded.revision,configuration_hash=excluded.configuration_hash,issued_at=excluded.issued_at,reuse_until=excluded.reuse_until,key_version=excluded.key_version,nonce=excluded.nonce,ciphertext=excluded.ciphertext",
          revision, input.configurationHash, now, result.reuseUntil, sealed.keyVersion, sealed.nonce, sealed.ciphertext);
      });
      await this.ctx.storage.setAlarm(result.reuseUntil);
      this.current(configuration);
      return result;
      } finally {
        // Every original auth/key/sign/encryption/storage await has settled.
        // A retained hold from another process owner is never removed here.
        this.activeIssueHold = null;
        this.operationControl.settleIo(hold);
      }
    });
  }
  inspect(input: ApnsProviderProofInput, proof: string): Promise<{ schemaVersion: number; floor: number; revision: number; keyUsage: OperationalKeyUsage[] }> {
    input = Object.freeze({ ...input });
    return this.owned(async () => {
      await this.authenticateControl(input, proof, "inspect");
      if (!this.hasStoredSchema()) return { schemaVersion: 0, floor: 0, revision: 0, keyUsage: [] };
      const floor = this.ctx.storage.sql.exec<{ last_issued_at: number; revision: number }>("SELECT last_issued_at,revision FROM provider_floor WHERE singleton=1").one();
      const rows = this.ctx.storage.sql.exec<TokenRow>("SELECT * FROM provider_token WHERE singleton=1").toArray();
      return { schemaVersion: 1, floor: floor.last_issued_at, revision: floor.revision,
        keyUsage: rows.map(row => ({ family: "operational", purpose: "apns_provider_token", formatVersion: 2,
          keyVersion: row.key_version, recordCount: 1, byteCount: row.nonce.byteLength + row.ciphertext.byteLength })) };
    });
  }
  retire(input: ApnsProviderProofInput, proof: string, expected: { revision: number; reuseUntil: number; keyVersion: number }): Promise<boolean> {
    input = Object.freeze({ ...input });
    expected = Object.freeze({ ...expected });
    return this.owned(async () => {
      await this.authenticateControl(input, proof, "retire");
      if (!this.hasStoredSchema()) return true;
      const row = this.ctx.storage.sql.exec<TokenRow>("SELECT * FROM provider_token WHERE singleton=1").toArray()[0];
      if (row === undefined) return true;
      if (row.revision !== expected.revision || row.reuse_until !== expected.reuseUntil || row.key_version !== expected.keyVersion || row.reuse_until > Date.now()) return false;
      this.ctx.storage.sql.exec("DELETE FROM provider_token WHERE singleton=1 AND revision=? AND reuse_until=? AND key_version=?", row.revision, row.reuse_until, row.key_version);
      return true;
    });
  }
  alarm(): Promise<void> {
    return this.owned(async () => {
      // An alarm never activates an unconfigured or quarantined provider owner.
      if (readApnsConfiguration(this.env) === null ||
          this.ctx.id.toString() !== this.env.APNS_PROVIDER_CREDENTIALS.idFromName(APNS_PROVIDER_OWNER).toString()) return;
      this.initialize();
      const row = this.ctx.storage.sql.exec<TokenRow>("SELECT * FROM provider_token WHERE singleton=1").toArray()[0];
      if (row !== undefined && row.reuse_until <= Date.now()) {
        this.ctx.storage.sql.exec("DELETE FROM provider_token WHERE singleton=1 AND revision=? AND reuse_until=?", row.revision, row.reuse_until);
      } else if (row !== undefined) await this.ctx.storage.setAlarm(row.reuse_until);
    });
  }
}
