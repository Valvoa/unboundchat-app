// SPDX-License-Identifier: MIT
import {
  AbuseGuard,
  ApnsProviderCredentials,
  createRelayWorker,
  EnrollmentToken,
  GatewayDirectory,
  RelayAccount,
} from "../src/index";
import {
  type HermesDescriptorProfile,
  isGatewayId,
} from "../src/protocol";
import { parseBearer } from "../src/auth";
import { GatewayRelay as ReceiptGatewayRelay, type StockActionType } from "./stock-action-receipt";

type MutationReceipt =
  | { state: "started" | "cancelled" }
  | { state: "completed"; status: number; body: string; retryAfter: string | null };

/** Test-only transport witness in a separate, run-owned DO. A missing receipt
 * is fenced before reporting absence: a delayed original cannot then execute.
 * A crash between execution and completion stays UNKNOWN, never replayable. */
export class GatewayRelay extends ReceiptGatewayRelay {
  constructor(private readonly journalState: DurableObjectState, env: Env) {
    super(journalState, env);
  }

  async stockMutationClaim(id: string): Promise<MutationReceipt | null> {
    return new StockMutationJournal(this.journalState.storage).claim(id);
  }

  async stockMutationObserve(id: string): Promise<MutationReceipt> {
    return new StockMutationJournal(this.journalState.storage).observe(id);
  }

  async stockMutationComplete(id: string, receipt: MutationReceipt): Promise<void> {
    await new StockMutationJournal(this.journalState.storage).complete(id, receipt);
  }
}

export class StockMutationJournal {
  constructor(private readonly storage: DurableObjectStorage) {}

  async claim(id: string): Promise<MutationReceipt | null> {
    return this.storage.transaction(async storage => {
      const previous = await storage.get<MutationReceipt>(id);
      if (previous !== undefined) return previous;
      await storage.put(id, { state: "started" });
      return null;
    });
  }

  async observe(id: string): Promise<MutationReceipt> {
    return this.storage.transaction(async storage => {
      const previous = await storage.get<MutationReceipt>(id);
      if (previous !== undefined) return previous;
      const cancelled = { state: "cancelled" } as const;
      await storage.put(id, cancelled);
      return cancelled;
    });
  }

  async complete(id: string, receipt: MutationReceipt): Promise<void> {
    await this.storage.put(id, receipt);
  }
}


export {
  AbuseGuard,
  ApnsProviderCredentials,
  EnrollmentToken,
  GatewayDirectory,
  RelayAccount,
};

type StockEnv = Env & { STOCK_INSTANCE_ID: string };

const STOCK_ACCOUNT_ID = "33333333-3333-4333-8333-333333333333";
const STOCK_GATEWAY_PREFIX = "gw-stock-hermes-v2026-8-31-";
const STOCK_BEARER = "stock-hermes-test-identity";
const stockWorker = createRelayWorker(async (request) => {
  if (new URL(request.url).pathname === "/relay/enroll") {
    throw new Error("stock_enrollment_must_not_call_account_verifier");
  }
  if (parseBearer(request.headers.get("authorization")) !== STOCK_BEARER) {
    return { ok: false, status: 401, code: "unauthorized" };
  }
  return { ok: true, account: { accountId: STOCK_ACCOUNT_ID } };
});

export default {
  async fetch(request, env, ctx): Promise<Response> {
    const url = new URL(request.url);
    const id = request.headers.get("x-stock-mutation-id");
    if (url.pathname === "/__stock/mutation-receipt" || id !== null) {
      if (Reflect.get(env, "RELAY_TEST_MODE") !== "true" ||
          parseBearer(request.headers.get("authorization")) !== STOCK_BEARER) {
        return Response.json({ error: "unauthorized" }, { status: 401 });
      }
      const receiptId = id ?? url.searchParams.get("id");
      if (!receiptId || !/^[0-9a-f-]{36}$/.test(receiptId) ||
          !/^[0-9a-f]{64}$/.test(env.STOCK_INSTANCE_ID)) return invalidRequest();
      const journal = stockGateway(env, `stock-journal-${env.STOCK_INSTANCE_ID}`);
      if (url.pathname === "/__stock/mutation-receipt") {
        if (request.method !== "GET" || id !== null) return invalidRequest();
        return Response.json(await journal.stockMutationObserve(receiptId));
      }
      if (!["POST", "PUT", "PATCH", "DELETE"].includes(request.method)) return invalidRequest();
      const prior = await journal.stockMutationClaim(receiptId);
      if (prior !== null) {
        // Even identical replay is forbidden once execution has started. The
        // caller must read the receipt, or surface the unknown outcome.
        return Response.json({ error: "stock_mutation_already_claimed" }, { status: 409 });
      }
      const response = await stockFetch(request, env, ctx);
      const body = await response.clone().text();
      await journal.stockMutationComplete(receiptId, {
        state: "completed", status: response.status, body,
        retryAfter: response.headers.get("retry-after"),
      });
      return response;
    }
    return stockFetch(request, env, ctx);
  },
} satisfies ExportedHandler<StockEnv>;

async function stockFetch(request: Request, env: StockEnv, ctx: ExecutionContext): Promise<Response> {
    void ctx;
    const url = new URL(request.url);

    if (url.pathname === "/__stock/action-receipt") {
      if (parseBearer(request.headers.get("authorization")) !== STOCK_BEARER) {
        return Response.json({ error: "unauthorized" }, { status: 401 });
      }
      const gatewayId = url.searchParams.get("gatewayId");
      const channelId = url.searchParams.get("channelId");
      const id = url.searchParams.get("id");
      const type = url.searchParams.get("type");
      if (request.method !== "GET" || !isStockGatewayId(gatewayId) ||
          !channelId || !id || id.length > 256 ||
          !["send_text", "answer_prompt", "stop_run"].includes(type ?? "")) return invalidRequest();
      const access = await stockAccess(env, gatewayId);
      return Response.json(await stockGateway(env, gatewayId).stockActionReceipt(
        access, type as StockActionType, channelId, id));
    }

    if (url.pathname === "/__stock/health") {
      if (request.method !== "GET" || url.search !== "") {
        return Response.json({ error: "invalid_request" }, { status: 400 });
      }
      if (
        typeof env.STOCK_INSTANCE_ID !== "string" ||
        env.STOCK_INSTANCE_ID.length !== 64 ||
        !/^[0-9a-f]{64}$/.test(env.STOCK_INSTANCE_ID)
      ) {
        return Response.json({ error: "stock_instance_missing" }, { status: 503 });
      }
      return Response.json({ ready: true, instanceId: env.STOCK_INSTANCE_ID });
    }

    if (url.pathname === "/__stock/seed" && request.method === "POST") {
      const id = env.ENROLLMENT_TOKEN.newUniqueId();
      const account = env.RELAY_ACCOUNT.getByName(STOCK_ACCOUNT_ID);
      const reservation = await account.reserveEnrollment({
        accountId: STOCK_ACCOUNT_ID,
        tokenDoId: id.toString(),
        tokenGeneration: crypto.randomUUID(),
        expiresInSeconds: 300,
        observedLifecycle: await account.getIssuanceLifecycle(STOCK_ACCOUNT_ID),
      });
      if (!reservation.ok) throw new Error("stock_reservation_failed");
      const token = await env.ENROLLMENT_TOKEN.get(id).issue({
        accountId: reservation.accountId,
        accountGeneration: reservation.accountGeneration,
        reservationId: reservation.reservationId,
        tokenDoId: reservation.tokenDoId,
        tokenGeneration: reservation.tokenGeneration,
        expiresInSeconds: 300,
      });
      return Response.json({
        ...token,
        accountId: STOCK_ACCOUNT_ID,
        gatewayId: `${STOCK_GATEWAY_PREFIX}${crypto.randomUUID()}`,
      });
    }

    if (url.pathname === "/__stock/profile" && request.method === "POST") {
      if (parseBearer(request.headers.get("authorization")) !== STOCK_BEARER) {
        return Response.json({ error: "unauthorized" }, { status: 401 });
      }
      const body = await readObject(request);
      if (body === null) {
        return invalidRequest();
      }
      if (!isStockGatewayId(body.gatewayId) || !isStockProfile(body.profile)) {
        return invalidRequest();
      }
      await stockAccess(env, body.gatewayId);
      await stockGateway(env, body.gatewayId)
        .testSetNewHermesConnectionDescriptorProfile(body.profile);
      return Response.json({
        gatewayId: body.gatewayId,
        profile: body.profile,
      });
    }

    if (url.pathname === "/__stock/media-qualification" && request.method === "POST") {
      if (parseBearer(request.headers.get("authorization")) !== STOCK_BEARER) {
        return Response.json({ error: "unauthorized" }, { status: 401 });
      }
      const body = await readObject(request);
      if (body === null || !isStockGatewayId(body.gatewayId)) return invalidRequest();
      const access = await stockAccess(env, body.gatewayId);
      const qualified = await stockGateway(env, body.gatewayId).qualifyMediaInventory({
        ...access,
        mediaAdmissionEpoch: crypto.randomUUID(),
        qualificationId: "synthetic-workerd-r2-v1",
        inventoryBaselineId: "synthetic-test-fresh-namespace-v1",
      });
      return Response.json({ qualified });
    }

    if (url.pathname === "/__stock/channel" && request.method === "POST") {
      const body = await readObject(request);
      if (
        body === null ||
        !isStockGatewayId(body.gatewayId) ||
        typeof body.displayName !== "string"
      ) {
        return invalidRequest();
      }
      const access = await stockAccess(env, body.gatewayId);
      const channel = await stockGateway(env, body.gatewayId).createChannel({
        ...access,
        displayName: body.displayName,
      });
      return Response.json(channel);
    }

    if (url.pathname === "/__stock/receipt-limit" && request.method === "POST") {
      if (parseBearer(request.headers.get("authorization")) !== STOCK_BEARER) return Response.json({error:"unauthorized"},{status:401});
      const body=await readObject(request);
      if(body===null || !isStockGatewayId(body.gatewayId) || !Number.isSafeInteger(body.limit) || typeof body.limit!=="number" || body.limit<1 || body.limit>100_000) return invalidRequest();
      await stockGateway(env,body.gatewayId).testSetRetainedReceiptLimit(body.limit);
      return Response.json({ok:true});
    }

    if (url.pathname === "/__stock/inbound" && request.method === "POST") {
      const body = await readObject(request);
      if (
        body === null ||
        !isStockGatewayId(body.gatewayId) ||
        typeof body.channelId !== "string" ||
        typeof body.clientMessageId !== "string" ||
        typeof body.text !== "string"
      ) {
        return invalidRequest();
      }
      const access = await stockAccess(env, body.gatewayId);
      const submitted = await stockGateway(env, body.gatewayId).submitUserMessage({
        ...access,
        channelId: body.channelId,
        clientMessageId: body.clientMessageId,
        text: body.text,
      });
      return Response.json(submitted);
    }

    if (url.pathname === "/__stock/events" && request.method === "GET") {
      const gatewayId = url.searchParams.get("gatewayId");
      if (!isStockGatewayId(gatewayId)) return invalidRequest();
      const access = await stockAccess(env, gatewayId);
      const events = await stockGateway(env, gatewayId).readEvents({
        ...access,
        afterCursor: 0,
        limit: 100,
      });
      return Response.json(events);
    }

    return stockWorker.fetch(request, env);
}

function stockGateway(
  env: Env,
  gatewayId: string,
): DurableObjectStub<GatewayRelay> {
  return env.GATEWAY_RELAY.getByName(gatewayId) as DurableObjectStub<GatewayRelay>;
}

async function stockAccess(
  env: Env,
  gatewayId: string,
): Promise<import("../src").GatewayAccess> {
  const access = await env.GATEWAY_DIRECTORY.getByName(gatewayId).lookup(gatewayId);
  if (access === null || access.accountId !== STOCK_ACCOUNT_ID) {
    throw new Error("stock_gateway_access_missing");
  }
  return access;
}

function isStockGatewayId(value: unknown): value is string {
  return typeof value === "string" && isGatewayId(value);
}

function isStockProfile(value: unknown): value is HermesDescriptorProfile {
  return value === "rich" || value === "linked";
}

async function readObject(
  request: Request,
): Promise<Record<string, unknown> | null> {
  try {
    const body: unknown = await request.json();
    return body !== null && typeof body === "object"
      ? (body as Record<string, unknown>)
      : null;
  } catch (error) {
    void error;
    return null;
  }
}

function invalidRequest(): Response {
  return Response.json({ error: "invalid_request" }, { status: 400 });
}
