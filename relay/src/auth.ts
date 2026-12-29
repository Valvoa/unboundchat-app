// SPDX-License-Identifier: MIT
import {
  AUTH_TIMEOUT_MS,
  MAX_AUTH_RESPONSE_BYTES,
} from "./limits";
import { isUuid } from "./operation-protocol";

export { isUuid } from "./operation-protocol";

interface VerifiedAccount {
  accountId: string;
  sessionId?: string;
}

export type AccountVerification =
  | { ok: true; account: VerifiedAccount }
  | {
      ok: false;
      status: 401 | 503;
      code: "unauthorized" | "auth_unavailable";
      retryAfter?: number;
    };

export type AccountVerifier = (
  request: Request,
  env: Env,
) => Promise<AccountVerification>;

interface SupabaseVerifierOptions {
  supabaseUrl: string;
  publishableKey: string;
  fetchFn?: typeof fetch;
  timeoutMs?: number;
  maximumResponseBytes?: number;
}

export function parseBearer(authorization: string | null): string | null {
  return authorization?.match(/^Bearer ([^\s]+)$/)?.[1] ?? null;
}

export async function verifySupabaseBearer(
  authorization: string | null,
  options: SupabaseVerifierOptions,
): Promise<AccountVerification> {
  const bearer = parseBearer(authorization);
  if (bearer === null) return unauthorizedResult();
  if (
    options.supabaseUrl.length < 1 ||
    options.publishableKey.length < 1 ||
    options.supabaseUrl.length > 2_048 ||
    options.publishableKey.length > 4_096
  ) {
    return unavailableResult();
  }

  let endpoint: string;
  try {
    endpoint = `${new URL(options.supabaseUrl).origin}/auth/v1/user`;
  } catch (error) {
    void error;
    return unavailableResult();
  }

  let stage: "user" | "session" = "user";
  console.log(JSON.stringify({ code: "relay.account_auth.started" }));
  const controller = new AbortController();
  const timeout = setTimeout(
    () => controller.abort("auth_timeout"),
    options.timeoutMs ?? AUTH_TIMEOUT_MS,
  );
  try {
    const response = await (options.fetchFn ?? fetch)(endpoint, {
      method: "GET",
      headers: {
        authorization: `Bearer ${bearer}`,
        apikey: options.publishableKey,
        accept: "application/json",
      },
      signal: controller.signal,
    });
    if (response.status === 429 || response.status >= 500) {
      await cancelUnusedResponseBody(response, "auth_upstream_unavailable");
      return unavailableResult();
    }
    if (!response.ok) {
      await cancelUnusedResponseBody(response, "auth_upstream_rejected");
      return unauthorizedResult();
    }

    const body = await readBoundedResponse(
      response,
      options.maximumResponseBytes ?? MAX_AUTH_RESPONSE_BYTES,
      controller.signal,
    );
    if (body === null) return unavailableResult();
    let parsed: unknown;
    try {
      parsed = JSON.parse(body);
    } catch (error) {
      void error;
      return unavailableResult();
    }
    if (parsed === null || typeof parsed !== "object") return unavailableResult();
    const id = (parsed as Record<string, unknown>).id;
    if (!isUuid(id)) return unavailableResult();
    // JWT/user validation alone outlives logout. Use the caller's JWT for the
    // session probe, sharing the original deadline and response-size bound.
    stage = "session";
    const live = await (options.fetchFn ?? fetch)(
      `${new URL(endpoint).origin}/rest/v1/rpc/is_own_auth_session_live`,
      {
        method: "POST",
        headers: {
          authorization: `Bearer ${bearer}`,
          apikey: options.publishableKey,
          accept: "application/json",
          "content-type": "application/json",
        },
        body: "{}",
        signal: controller.signal,
      },
    );
    if (!live.ok) {
      await cancelUnusedResponseBody(live, "auth_session_rejected");
      return live.status === 401
        ? unauthorizedResult(stage)
        : unavailableResult(stage);
    }
    const liveBody = await readBoundedResponse(
      live,
      options.maximumResponseBytes ?? MAX_AUTH_RESPONSE_BYTES,
      controller.signal,
    );
    if (liveBody === null) return unavailableResult(stage);
    const active: unknown = JSON.parse(liveBody);
    if (active === false) return unauthorizedResult(stage);
    if (active !== true) return unavailableResult(stage);
    console.log(JSON.stringify({ code: "relay.account_auth.ok" }));
    const sessionId = verifiedSessionId(bearer, id);
    return { ok: true, account: { accountId: id, ...sessionId ? { sessionId } : {} } };
  } catch (error) {
    void error;
    return unavailableResult(stage, controller.signal.aborted);
  } finally {
    clearTimeout(timeout);
  }
}

// Read provenance only after upstream verifies both the JWT and its live session.
function verifiedSessionId(bearer: string, accountId: string): string | undefined {
  const payload = bearer.split(".")[1];
  if (!payload) return;
  try {
    const claims = JSON.parse(atob(payload.replace(/-/g, "+").replace(/_/g, "/")));
    if (claims?.sub === accountId && isUuid(claims.session_id)) return claims.session_id;
  } catch {
    // Mailbox admission requires an exact session before claiming an endpoint.
  }
}

export async function verifyAccountRequest(
  request: Request,
  env: Env,
): Promise<AccountVerification> {
  return verifySupabaseBearer(request.headers.get("authorization"), {
    supabaseUrl: env.SUPABASE_URL,
    publishableKey: env.SUPABASE_PUBLISHABLE_KEY,
  });
}

async function readBoundedResponse(
  response: Response,
  maximumBytes: number,
  signal: AbortSignal,
): Promise<string | null> {
  const declared = response.headers.get("content-length");
  if (declared !== null) {
    const size = Number(declared);
    if (!Number.isSafeInteger(size) || size < 0 || size > maximumBytes) {
      await cancelUnusedResponseBody(response, "auth_response_declared_too_large");
      return null;
    }
  }
  if (response.body === null) return "";
  const reader = response.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  while (true) {
    const result = await readWithAbort(reader, signal);
    if (result.done) break;
    if (result.value === undefined) continue;
    total += result.value.byteLength;
    if (total > maximumBytes) {
      await reader.cancel("auth_response_too_large");
      return null;
    }
    chunks.push(result.value);
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  try {
    return new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(
      bytes,
    );
  } catch (error) {
    void error;
    return null;
  }
}

async function cancelUnusedResponseBody(
  response: Response,
  reason: string,
): Promise<void> {
  if (response.body === null) return;
  try {
    await response.body.cancel(reason);
  } catch (error) {
    void error;
  }
}

async function readWithAbort(
  reader: ReadableStreamDefaultReader<Uint8Array>,
  signal: AbortSignal,
): Promise<ReadableStreamReadResult<Uint8Array>> {
  if (signal.aborted) throw new Error("auth_timeout");
  return new Promise((resolve, reject) => {
    const aborted = (): void => reject(new Error("auth_timeout"));
    signal.addEventListener("abort", aborted, { once: true });
    reader.read().then(
      (result) => {
        signal.removeEventListener("abort", aborted);
        resolve(result);
      },
      (error: unknown) => {
        signal.removeEventListener("abort", aborted);
        reject(error);
      },
    );
  });
}

function unauthorizedResult(stage = "user"): AccountVerification {
  console.log(JSON.stringify({
    code: "relay.account_auth.blocked",
    stage,
    errorType: "AccountAuthError",
    errorCode: "unauthorized",
  }));
  return { ok: false, status: 401, code: "unauthorized" };
}

function unavailableResult(stage = "user", timedOut = false): AccountVerification {
  console.log(JSON.stringify({
    code: timedOut ? "relay.account_auth.timedOut" : "relay.account_auth.degraded",
    stage,
    errorType: "AccountAuthError",
    errorCode: "auth_unavailable",
  }));
  return {
    ok: false,
    status: 503,
    code: "auth_unavailable",
    retryAfter: 1,
  };
}
