// SPDX-License-Identifier: MIT
import { validEnrollmentKeySelection, type EnrollmentKeySelection } from "../src/crypto";
import { SELF, env, runInDurableObject } from "cloudflare:test";

export interface EnrolledGateway {
  accountId: string;
  access: import("../src").GatewayAccess;
  gatewayId: string;
  secret: string;
  deliveryKey: string;
  tenant: string;
  stub: DurableObjectStub<import("../src").GatewayRelay>;
}

export const ACCOUNT_A = "11111111-1111-4111-8111-111111111111";
export const ACCOUNT_B = "22222222-2222-4222-8222-222222222222";

/** Explicit synthetic qualification through the production binding RPC chain. */
export async function qualifyMediaGateway(gateway: EnrolledGateway): Promise<void> {
  const qualified = await gateway.stub.qualifyMediaInventory({
    ...gateway.access,
    mediaAdmissionEpoch: crypto.randomUUID(),
    qualificationId: "synthetic-workerd-r2-v1",
    inventoryBaselineId: "synthetic-test-fresh-namespace-v1",
  });
  if (!qualified) throw new Error("synthetic_media_qualification_failed");
}

/** Flips the PR11b self-serve admission flag on one gateway instance. Both
 * self-serve test files need it, and the deployed default must stay off. */
export async function setSelfServeAdmission(
  gateway: EnrolledGateway,
  enabled: boolean,
): Promise<void> {
  await runInDurableObject(gateway.stub, (instance) => {
    const instanceEnv = Reflect.get(instance, "env") as Record<string, unknown>;
    Reflect.set(instance, "env", {
      ...instanceEnv,
      HERMES_MEDIA_SELF_SERVE_ADMISSION: enabled ? "true" : "false",
    });
  });
}

let gatewaySequence = 0;

function fetchEnrollment(url: string, init: RequestInit, signal?: AbortSignal): Promise<Response> {
  if (signal === undefined) return SELF.fetch(url, init);
  signal.throwIfAborted();

  let onAbort!: () => void;
  const cancelled = new Promise<never>((_resolve, reject) => {
    onAbort = () => reject(signal.reason);
    signal.addEventListener("abort", onAbort, { once: true });
  });
  let response: Promise<Response>;
  try { response = SELF.fetch(url, { ...init, signal }); }
  catch (error) { response = Promise.reject(error); }
  // Workerd can copy an abort error at the transport boundary. Use the
  // case's reason when its abort wins, and keep an already-settled fetch.
  return Promise.race([response, cancelled])
    .finally(() => signal.removeEventListener("abort", onAbort));
}

export async function enrollGateway(
  accountId = crypto.randomUUID(),
  gatewayId = `gw-stock-hermes-host-${++gatewaySequence}`,
  issue?: () => Promise<Response>,
  signal?: AbortSignal,
): Promise<EnrolledGateway> {
  const bearer =
    accountId === ACCOUNT_B
      ? "test-account-b"
      : accountId === ACCOUNT_A
        ? "test-account-a"
        : `test-account:${accountId}`;
  const tokenResponse = issue ? await issue() : await fetchEnrollment(
    "https://relay.test/v1/relay/enrollment-tokens",
    {
      method: "POST",
      headers: {
        authorization: `Bearer ${bearer}`,
        "content-type": "application/json",
      },
      body: "{}",
    },
    signal,
  );
  if (tokenResponse.status !== 201) {
    throw new Error(`token_issue_failed_${tokenResponse.status}`);
  }
  const token = (await tokenResponse.json()) as {
    enrollmentToken: string;
    expiresAt: number;
  };
  signal?.throwIfAborted();
  const response = await fetchEnrollment("https://relay.test/relay/enroll", {
    method: "POST",
    headers: {
      authorization: `Bearer ${bearer}`,
      "content-type": "application/json",
    },
    body: JSON.stringify({
      enrollmentToken: token.enrollmentToken,
      gatewayId,
    }),
  }, signal);
  if (response.status !== 200) throw new Error(`enrollment_failed_${response.status}`);
  const body = (await response.json()) as Omit<
    EnrolledGateway,
    "accountId" | "access" | "stub"
  >;
  const assignedGatewayId = body.gatewayId;
  const access = await env.RELAY_ACCOUNT.getByName(accountId).getActiveGateway(
    accountId,
    assignedGatewayId,
  );
  if (access === null) throw new Error("enrollment_access_missing");
  return {
    ...body,
    accountId,
    access,
    stub: env.GATEWAY_RELAY.getByName(assignedGatewayId),
  };
}

export async function hermesAuthToken(
  gatewayId: string,
  secret: string,
  expiresAt = Math.floor(Date.now() / 1000) + 300,
): Promise<string> {
  const encoder = new TextEncoder();
  const message = `${gatewayId}:${expiresAt}`;
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signed = new Uint8Array(
    await crypto.subtle.sign("HMAC", key, encoder.encode(message)),
  );
  const hex = Array.from(signed, (byte) =>
    byte.toString(16).padStart(2, "0"),
  ).join("");
  const bytes = encoder.encode(`${message}:${hex}`);
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary)
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");
}

export async function connectHermes(
  gatewayId: string,
  secret: string,
): Promise<SocketDriver> {
  const token = await hermesAuthToken(gatewayId, secret);
  const response = await SELF.fetch("https://relay.test/relay", {
    headers: { upgrade: "websocket", authorization: `Bearer ${token}` },
  });
  if (response.status !== 101 || response.webSocket === null) {
    throw new Error(`upgrade_failed_${response.status}`);
  }
  response.webSocket.accept();
  return new SocketDriver(response.webSocket);
}

export class SocketDriver {
  readonly socket: WebSocket;
  private readonly frames: unknown[] = [];
  private readonly waiters: Array<(value: unknown) => void> = [];
  private closeResult: { code: number; reason: string } | undefined;
  private readonly closeWaiters: Array<
    (value: { code: number; reason: string }) => void
  > = [];

  constructor(socket: WebSocket) {
    this.socket = socket;
    socket.addEventListener("message", (event) => {
      for (const line of String(event.data).split("\n")) {
        if (line.trim().length === 0) continue;
        const value: unknown = JSON.parse(line);
        const waiter = this.waiters.shift();
        if (waiter === undefined) this.frames.push(value);
        else waiter(value);
      }
    });
    socket.addEventListener("close", (event) => {
      this.closeResult = { code: event.code, reason: event.reason };
      for (const waiter of this.closeWaiters.splice(0)) waiter(this.closeResult);
    });
  }

  send(value: unknown): void {
    this.socket.send(`${JSON.stringify(value)}\n`);
  }

  async next(timeoutMs = 2_000): Promise<unknown> {
    const queued = this.frames.shift();
    if (queued !== undefined) return queued;
    return new Promise<unknown>((resolve, reject) => {
      const waiter = (value: unknown): void => {
        clearTimeout(timeout);
        resolve(value);
      };
      const timeout = setTimeout(() => {
        const index = this.waiters.indexOf(waiter);
        if (index !== -1) this.waiters.splice(index, 1);
        reject(new Error("websocket_frame_timeout"));
      }, timeoutMs);
      this.waiters.push(waiter);
    });
  }

  close(): void {
    this.socket.close(1000, "test_done");
  }

  closed(): Promise<{ code: number; reason: string }> {
    if (this.closeResult !== undefined) return Promise.resolve(this.closeResult);
    return new Promise((resolve) => this.closeWaiters.push(resolve));
  }
}

// Explicit synthetic profile used by the preexisting trusted-DO lifecycle tests.
// These tests exercise deliberately chosen/colliding routes, not issuance vectors.
export const syntheticEnrollmentSelection = Object.freeze({
  formatVersion: 2, signingKeyVersion: 1, routingKeyVersion: 1,
} satisfies EnrollmentKeySelection);

export async function bindSyntheticTokenRoute(
  token: DurableObjectStub<import("../src").EnrollmentToken>, gatewayId: string,
): Promise<void> {
  await runInDurableObject(token, (_instance, state) => {
    const row = state.storage.sql.exec<{ state:string;gateway_id:string|null;envelope_format_version:1|2;enrollment_signing_key_version:number;gateway_id_key_version:number }>(
      "SELECT state,gateway_id,envelope_format_version,enrollment_signing_key_version,gateway_id_key_version FROM enrollment_token WHERE singleton=1",
    ).one();
    const envelope = {formatVersion:row.envelope_format_version,signingKeyVersion:row.enrollment_signing_key_version,routingKeyVersion:row.gateway_id_key_version};
    if (row.state !== "ISSUED" || row.gateway_id !== null || !validEnrollmentKeySelection(envelope) ||
        envelope.formatVersion !== syntheticEnrollmentSelection.formatVersion ||
        envelope.signingKeyVersion !== syntheticEnrollmentSelection.signingKeyVersion ||
        envelope.routingKeyVersion !== syntheticEnrollmentSelection.routingKeyVersion ||
        state.storage.kv.get("synthetic-route-bound") !== undefined) throw new Error("invalid_synthetic_route_fixture");
    state.storage.sql.exec("UPDATE enrollment_token SET assigned_gateway_id=? WHERE singleton=1", gatewayId);
    state.storage.kv.put("synthetic-route-bound",true);
  });
}

/** Classification/lease tests choose alarm turns; scheduler tests stay real.
 * Always restore the method and cancel this fixture's pending alarm, even on failure.
 */
export async function withControlledGatewayAlarms<T>(
  gateway: EnrolledGateway,
  test: (alarm: () => Promise<void>) => Promise<T>,
): Promise<T> {
  const control = await runInDurableObject(gateway.stub, (instance) => {
    const descriptor = Object.getOwnPropertyDescriptor(instance, "alarm");
    const alarm = instance.alarm.bind(instance);
    instance.alarm = async () => {};
    return { alarm, descriptor };
  });
  try {
    return await test(control.alarm);
  } finally {
    await runInDurableObject(gateway.stub, async (instance, state) => {
      try {
        await state.storage.deleteAlarm();
      } finally {
        if (control.descriptor === undefined) {
          Reflect.deleteProperty(instance, "alarm");
        } else {
          Object.defineProperty(instance, "alarm", control.descriptor);
        }
      }
    });
  }
}
