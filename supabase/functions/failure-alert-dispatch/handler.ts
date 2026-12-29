// SPDX-License-Identifier: MIT
import { timingSafeEqual } from "node:crypto";
import { readBoundedText, RequestBodyError } from "../_shared/request_body.ts";

export interface DispatchDatabase {
  rpc(
    name: "claim_failure_alert" | "finish_failure_alert",
    args: Record<string, unknown>,
  ): PromiseLike<{ data: unknown; error: unknown }>;
}

const encoder = new TextEncoder();
const digest = (value: string) =>
  crypto.subtle.digest("SHA-256", encoder.encode(value));

export function createFailureAlertDispatchHandler(options: {
  secret: string;
  database: DispatchDatabase | null;
  log?: (code: string) => void;
}): (request: Request) => Promise<Response> {
  const configured = encoder.encode(options.secret).length >= 32 &&
    options.database !== null;
  const expected = digest(`Bearer ${options.secret}`);
  const log = options.log ?? ((code) => console.log(JSON.stringify({ code })));
  const reply = (code: string, status: number, data: unknown = null) => {
    log(code);
    return Response.json(data, {
      status,
      headers: { "cache-control": "no-store" },
    });
  };
  return async (request) => {
    if (!configured) return reply("dispatch_unconfigured", 403);
    const actual = await digest(request.headers.get("authorization") ?? "");
    // Fixed-size digests avoid leaking the bearer value or its length through
    // the comparison. Never log the header, database result, or exception.
    if (
      !timingSafeEqual(new Uint8Array(actual), new Uint8Array(await expected))
    ) {
      return reply("dispatch_unauthorized", 401);
    }
    const path = new URL(request.url).pathname;
    const route = path === "/failure-alert-dispatch/claim"
      ? "claim"
      : path === "/failure-alert-dispatch/finish"
      ? "finish"
      : null;
    if (request.method !== "POST" || !route) {
      return reply("dispatch_not_found", 404);
    }
    let args: Record<string, unknown> = {};
    try {
      const text = await readBoundedText(request, 1024);
      if (route === "finish") {
        const body = JSON.parse(text);
        if (
          !body || Array.isArray(body) || typeof body !== "object" ||
          Object.keys(body).length !== 2 || !Number.isSafeInteger(body.id) ||
          body.id <= 0 || typeof body.sent !== "boolean"
        ) return reply("dispatch_invalid_input", 400);
        args = { p_id: body.id, p_sent: body.sent };
      }
    } catch (error) {
      return reply(
        "dispatch_invalid_input",
        error instanceof RequestBodyError && error.code === "REQUEST_TOO_LARGE"
          ? 413
          : 400,
      );
    }
    try {
      const { data, error } = await options.database!.rpc(
        route === "claim" ? "claim_failure_alert" : "finish_failure_alert",
        args,
      );
      if (error) return reply("dispatch_database_failed", 502);
      return reply("dispatch_ok", 200, route === "claim" ? data : null);
    } catch (error) {
      // A transport failure may follow a committed mutation. The relay owns
      // reconciliation and never retries an uncertain email delivery.
      return reply(
        error instanceof DOMException && error.name === "TimeoutError"
          ? "dispatch_database_unknown"
          : "dispatch_database_failed",
        502,
      );
    }
  };
}
