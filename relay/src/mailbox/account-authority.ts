// SPDX-License-Identifier: MIT
import { isUuid } from "../auth";
import { cloudLog } from "../grants/cloud-plan";
import { authRequire } from "./auth-error";
import { endpointKey, type Registry, type Session } from "./auth";
import type { DevicePrincipal } from "./boot-grants";
import type { MailboxStorage } from "./storage";
import { boundedBody, C, canonical, digest, MailboxError, members, requireThat, ZERO, type Device } from "./wire";

// Once enabled, unpinned members on account-rooted bindings need live proof.
const STRICT_ACCOUNT_ADMISSION = false;

export interface VerifiedAccountProof { accountId: string; sessionId: string }
interface EndpointClaim {
  binding: string;
  endpoint: string;
  signKey: string;
  isRoot: boolean;
  setupHash?: string;
}
interface AccountClaim extends EndpointClaim, VerifiedAccountProof { rootKey?: string }
type Admission =
  | { claim: AccountClaim; state: "pending" | "registered" | "provisional" | "denied" }
  | { claim: EndpointClaim & { accountId: string }; state: "historical" };
type ExactAdmission = Extract<Admission, { claim: AccountClaim }>;
interface BootRoute {
  setup: { binding: string; owner_key: string; device: Device };
  account?: string;
  principal?: DevicePrincipal;
  serviceAdmitted?: boolean;
  selected?: string;
  cancelled?: boolean;
}

const admissionKey = (endpoint: string) => `account-admission:v1:${endpoint}`;

export class MailboxAccountAuthority {
  readonly enforcing: boolean;

  constructor(private readonly store: MailboxStorage,
    private readonly env: Env & { MAILBOX_ACCOUNT_ADMISSION_FENCE?: string },
    private readonly strict = STRICT_ACCOUNT_ADMISSION) {
    this.enforcing = env.MAILBOX_ACCOUNT_ADMISSION_FENCE === "on";
    cloudLog("mailbox_account_authority", "mode", { strict, fence: this.enforcing ? "on" : "off" });
  }

  private get captureEnabled(): boolean {
    return this.enforcing || !!this.env.UNBOUND_SUPABASE_SECRET_KEY?.trim();
  }

  skipCapture(operation: "boot" | "connect" | "register"): boolean {
    if (this.captureEnabled) return false;
    cloudLog("mailbox_account_authority", "skipped", { operation, reason: "authority_key_missing" });
    return true;
  }

  private admission(endpoint: string): Admission | undefined {
    return this.store.get<Admission>(admissionKey(endpoint));
  }

  /** Snapshot surviving legacy session evidence before retiring sockets. */
  retainHistoricalAdmissions(): void {
    if (!this.captureEnabled) return;
    this.store.transaction(() => {
      for (const { key, value } of this.store.scan<Session>("session:", 64)) {
        if (key === `session:${value.id}`) this.retainHistoricalSession(value);
      }
    });
  }

  retainHistoricalSession(session: Session): void {
    if (!this.captureEnabled) return;
    const current = this.store.get<Registry>("registry");
    if (!current || this.store.get("deleted") || !this.supportsBearer(current) ||
        session.provider !== "supabase" || session.subject !== current.provisional.accountId ||
        session.binding !== current.provisional.binding || session.listHash !== (current.hash ?? ZERO) ||
        session.epoch !== (current.list?.body.epoch ?? 0) || this.admission(session.endpoint)) return;
    const device = (current.list ? members(current.list) : [current.provisional.connector]).find(d => d.id === session.endpoint);
    if (!device) return;
    this.store.put(admissionKey(device.id), { state: "historical", claim: {
      binding: session.binding, endpoint: device.id, signKey: device.sign_key, isRoot: false, accountId: session.subject,
    } } satisfies Admission);
  }

  supportsBearer(current: Registry): boolean {
    const account = current.provisional.accountId;
    const boot = this.bootRoute(current);
    return isUuid(account) && !boot?.principal && (!boot || boot.serviceAdmitted !== true);
  }

  async admit(current: Registry, endpoint: string, signKey: string, verified?: VerifiedAccountProof): Promise<boolean> {
    const binding = current.provisional.binding, saved = this.admission(endpoint);
    const old = saved?.claim.binding === binding && saved.claim.endpoint === endpoint &&
      saved.claim.signKey === signKey ? saved : undefined;
    const proof = (!saved || old) && this.supportsBearer(current) &&
      verified?.accountId === current.provisional.accountId ? verified : undefined;
    if (old && old.state !== "historical" && this.enforcing && proof) {
      this.requireAccount(old.claim.accountId === proof.accountId && old.claim.sessionId === proof.sessionId);
    }
    if (proof && (!old || old.state === "historical")) {
      const rootKey = current.list?.body.owner_key ?? this.bootRoute(current)?.setup.owner_key;
      const claim: AccountClaim = { binding, endpoint, signKey, isRoot: false, ...rootKey ? { rootKey } : {}, ...proof };
      if (rootKey) await this.capture(claim);
      else {
        this.store.put(admissionKey(endpoint), { claim, state: "provisional" } satisfies Admission);
      }
    } else if (old?.state === "pending" && !this.skipCapture("register")) {
      await this.capture(old.claim);
    }
    await this.requireCurrent(current, endpoint);
    return proof !== undefined;
  }

  async finalizeGenesis(current: Registry, endpoint: string, ownerKey: string): Promise<void> {
    const saved = this.admission(endpoint);
    if ((saved?.state === "provisional" || saved?.state === "pending") && !this.skipCapture("register")) {
      this.requireAccount(!saved.claim.rootKey || saved.claim.rootKey === ownerKey);
      await this.capture({ ...saved.claim, rootKey: ownerKey });
    }
    await this.requireCurrent(current, endpoint);
  }

  async pinBoot(binding: string, setupHash: string, ownerKey: string, device: Device,
    proof: VerifiedAccountProof): Promise<void> {
    await this.capture({ binding, endpoint: device.id, signKey: device.sign_key,
      rootKey: ownerKey, isRoot: true, setupHash, ...proof });
  }

  async requireBoot(route: BootRoute): Promise<void> {
    if (!this.enforcing) return;
    const pin = await this.bootPin(route);
    if (pin) await this.requirePinned(pin);
  }

  private async bootPin(route: BootRoute): Promise<ExactAdmission | undefined> {
    if (route.principal || route.serviceAdmitted === true) return;
    const { setup } = route;
    const setupHash = await digest(C(setup));
    const pin = this.exact(setup.binding, setup.device.id, setup.device.sign_key);
    return pin?.claim.isRoot && pin.claim.rootKey === setup.owner_key &&
      pin.claim.accountId === route.account && pin.claim.setupHash === setupHash ? pin : undefined;
  }

  async requireCurrent(current: Registry, endpoint: string): Promise<void> {
    if (!this.enforcing) return;
    const { binding, connector } = current.provisional;
    const signKey = endpointKey(current, endpoint, Date.now());
    if (connector.id === endpoint && !current.list) {
      const boot = this.bootRoute(current);
      const root = boot && await this.bootPin(boot);
      if (root) {
        const connectorPin = this.exact(binding, endpoint, signKey);
        if (connectorPin) await this.requireTogether(root, connectorPin);
        else await this.requirePinned(root);
        return;
      }
    }
    const pin = this.exact(binding, endpoint, signKey);
    if (pin) await this.requirePinned(pin);
    else if (connector.id !== endpoint && !this.admission(endpoint) && this.strict && this.supportsBearer(current)) {
      this.missingProof();
    }
  }

  async requireReplayAdmin(current: Registry, connector: Device, admin: Device): Promise<void> {
    if (!this.enforcing ||
        !current.list?.body.devices.some(device => device.id === admin.id && device.sign_key === admin.sign_key && device.admin)) return;
    const binding = current.provisional.binding;
    const adminPin = this.exact(binding, admin.id, admin.sign_key);
    if (!adminPin) return;
    const connectorPin = this.exact(binding, connector.id, connector.sign_key);
    if (connectorPin) await this.requireTogether(adminPin, connectorPin);
    else await this.requirePinned(adminPin);
  }

  private async requireTogether(primary: ExactAdmission, connector: ExactAdmission): Promise<void> {
    this.requireAccount(primary.state !== "denied" && connector.state !== "denied");
    if (primary.state !== "registered" || connector.state === "pending") {
      throw new MailboxError("temporarily_unavailable", 503);
    }
    const provisional = connector.state === "provisional";
    const endpoints = provisional ? [primary.claim.endpoint] : [primary.claim.endpoint, connector.claim.endpoint];
    const accepted = await this.check(primary.claim.binding, endpoints, provisional ? connector.claim : undefined);
    this.requireAccount(accepted && this.admission(primary.claim.endpoint)?.state === "registered" &&
      this.admission(connector.claim.endpoint)?.state === connector.state);
  }

  private exact(binding: string, endpoint: string, signKey: string): ExactAdmission | undefined {
    const pin = this.admission(endpoint);
    return pin && pin.state !== "historical" && pin.claim.binding === binding &&
      pin.claim.endpoint === endpoint && pin.claim.signKey === signKey ? pin : undefined;
  }

  private async requirePinned(pin: ExactAdmission): Promise<void> {
    this.requireAccount(pin.state !== "denied");
    if (pin.state === "pending") throw new MailboxError("temporarily_unavailable", 503);
    await this.requireExact(pin, pin.state === "registered" ? [pin.claim.endpoint] : []);
  }

  private bootRoute(current: Registry): BootRoute | undefined {
    const route = this.store.get<BootRoute>("boot:route");
    return route?.setup.binding === current.provisional.binding && route.selected && !route.cancelled ? route : undefined;
  }

  private missingProof(): never {
    cloudLog("mailbox_account_authority", "blocked", { errorType: "MailboxError", errorCode: "account_proof_required" });
    throw new MailboxError("account_proof_required", 401);
  }

  private requireAccount(value: unknown): asserts value {
    if (!value) cloudLog("mailbox_account_authority", "blocked", { errorType: "MailboxError", errorCode: "account_rejected" });
    authRequire(value, "account_rejected");
  }

  private async capture(claim: AccountClaim): Promise<void> {
    try {
      await this.register(claim);
    } catch (error) {
      if (this.enforcing || !(error instanceof MailboxError)) throw error;
      // Registration already reports failure. Keep the durable tuple for R2.
    }
  }

  private async register(claim: AccountClaim): Promise<void> {
    this.requireAccount(!this.store.get("deleted") && claim.rootKey && isUuid(claim.accountId) && isUuid(claim.sessionId));
    const key = admissionKey(claim.endpoint);
    const old = this.admission(claim.endpoint);
    this.requireAccount(old?.state !== "denied");
    if (old?.state === "pending" || old?.state === "registered") {
      this.requireAccount(canonical(old.claim) === canonical(claim));
      if (old.state === "registered") return;
    }
    this.store.put(key, { claim, state: "pending" } satisfies Admission);
    const accepted = await this.rpc("register_mailbox_account_admission", {
      p_binding: claim.binding, p_endpoint: claim.endpoint, p_sign_key: claim.signKey,
      p_root_key: claim.rootKey, p_is_root: claim.isRoot, p_account: claim.accountId, p_session: claim.sessionId,
    });
    if (!accepted) this.deny(claim);
    this.requireAccount(accepted);
    const settled = this.admission(claim.endpoint);
    this.requireAccount(!this.store.get("deleted") && settled?.state !== "denied" &&
      canonical(settled?.claim ?? null) === canonical(claim));
    this.store.put(key, { claim, state: "registered" } satisfies Admission);
  }

  private deny(claim: AccountClaim): void {
    const current = this.admission(claim.endpoint);
    if (!this.store.get("deleted") && current && canonical(current.claim) === canonical(claim)) {
      this.store.put(admissionKey(claim.endpoint), { claim, state: "denied" } satisfies Admission);
    }
  }

  private async requireExact(pin: ExactAdmission, endpoints: string[]): Promise<void> {
    const accepted = await this.check(pin.claim.binding, endpoints, pin.state === "provisional" ? pin.claim : undefined);
    if (!accepted) this.deny(pin.claim);
    this.requireAccount(accepted && this.admission(pin.claim.endpoint)?.state !== "denied");
  }

  private check(binding: string, endpoints: string[], proof?: VerifiedAccountProof): Promise<boolean> {
    return this.rpc("check_mailbox_auth_admission", {
      p_binding: binding, p_endpoints: endpoints, p_account: proof?.accountId ?? null, p_session: proof?.sessionId ?? null,
    });
  }

  private async rpc(operation: "register_mailbox_account_admission" | "check_mailbox_auth_admission",
    body: object): Promise<boolean> {
    const started = Date.now(), operationId = crypto.randomUUID();
    cloudLog("mailbox_account_authority", "started", { operation, operationId });
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), 2000);
    try {
      const apikey = this.env.UNBOUND_SUPABASE_SECRET_KEY?.trim();
      requireThat(apikey, "temporarily_unavailable", 503);
      const response = await fetch(new URL(`/rest/v1/rpc/${operation}`, this.env.SUPABASE_URL), {
        method: "POST", redirect: "error", cache: "no-store",
        headers: { apikey, "content-type": "application/json" },
        body: JSON.stringify(body), signal: controller.signal,
      });
      if (!response.ok) {
        await response.body?.cancel();
        throw new MailboxError("temporarily_unavailable", 503);
      }
      const result: unknown = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(await boundedBody(response, 4096, 2000)));
      requireThat(typeof result === "boolean", "temporarily_unavailable", 503);
      cloudLog("mailbox_account_authority", "ok", { operation, operationId, elapsedMs: Date.now() - started });
      return result;
    } catch (error) {
      cloudLog("mailbox_account_authority", "failed", { operation, operationId, elapsedMs: Date.now() - started,
        errorType: error instanceof MailboxError ? "MailboxError" : "Error", errorCode: "temporarily_unavailable" });
      throw new MailboxError("temporarily_unavailable", 503);
    } finally {
      clearTimeout(timer);
    }
  }
}
