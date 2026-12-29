// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";

const ENV = {
  OPENROUTER_FREE_TIER_KEY: "fake-openrouter-key",
  SUPABASE_URL: "https://supabase.test",
  SUPABASE_SECRET_KEYS: JSON.stringify({
    default: "sb_secret_synthetic-test-key",
  }),
  FREE_TIER_CLIENT_HASH_SECRET: "synthetic-legacy-hash-salt",
  SUPABASE_ANON_KEY: "fake-anon-key",
  FREE_TIER_ACCEPTED_KEYS: "fake-accepted-key",
  FREE_TIER_DISABLED: "false",
  FREE_TIER_REQUIRE_ADMISSION: "true",
  FREE_TIER_NAMING_MODEL: "fixture/cheap",
  FREE_TIER_GLOBAL_DAILY_REQUESTS: "2000",
  FREE_TIER_GLOBAL_DAILY_COST_USD: "10",
};

export const DEVICE_ID = "11111111-1111-4111-8111-111111111111";
export const OTHER_DEVICE_ID = "22222222-2222-4222-8222-222222222222";
export const TOKEN = "a".repeat(43);
export const PARTIAL = 'data: {"choices":[{"delta":{"content":"hello"}}]}\n\n';
export const KNOWN_SSE = PARTIAL +
  'data: {"usage":{"prompt_tokens":123,"completion_tokens":45,"cost":0.012345}}\n\n' +
  "data: [DONE]\n\n";

type Handler = (request: Request) => Promise<Response>;
type Parameters = Record<string, unknown>;
export interface RpcCall {
  name: string;
  parameters: Parameters;
}
interface Options {
  /** Historical handler only; retain its algorithm with the current locked SDK. */
  moduleUrl?: URL;
  /** null deletes the obsolete deployment flag; no option grants authority. */
  admissionFlag?: string | null;
  revoked?: boolean;
  upstreamStatus?: number;
  upstreamHeaders?: Record<string, string>;
  /** Raw upstream error body; the default is a JSON body without metadata. */
  upstreamBody?: string;
  denied?: boolean;
  /** Reservation refusal code, as the reserve RPC reports it. */
  reservationCode?: string;
  /** The admission issuance RPC declines to issue. */
  admissionRefused?: boolean;
  /** The refusal code the issuance RPC reports; omitted, it reports none. */
  admissionCode?: string;
  dispatchFails?: boolean;
  completion?: "known" | "headers-stall" | "controlled";
  settlementFails?: boolean;
  holdSettlement?: boolean;
  messageLimit?: number;
  /** The status's device row on free_tier_usage; omitted, there is none. */
  deviceUsage?: Record<string, unknown>;
  /** The address's 24-hour window; omitted, it is empty. */
  clientWindow?: { messages_used: number; cost_usd: number } | "fails";
  models?: { id: string; pricing: { prompt: string; completion: string } }[];
}

function deferred() {
  let resolve!: () => void;
  const promise = new Promise<void>((done) => resolve = done);
  return { promise, resolve };
}

/** Only time and external I/O are replaced; the SDK and handler stay real. */
class Clock {
  now = 1_800_000_000_000;
  private nextId = 1;
  readonly timers = new Map<
    number,
    { due: number; callback: () => void; signal: boolean; repeat?: number }
  >();

  set(
    callback: () => void,
    ms: number,
    signal = false,
    repeat?: number,
  ): number {
    const id = this.nextId++;
    this.timers.set(id, { due: this.now + ms, callback, signal, repeat });
    return id;
  }

  advance(ms: number): void {
    const target = this.now + ms;
    for (;;) {
      const next = [...this.timers].filter(([, timer]) => timer.due <= target)
        .sort((a, b) => a[1].due - b[1].due)[0];
      if (!next) break;
      this.now = next[1].due;
      this.timers.delete(next[0]);
      if (next[1].repeat !== undefined) {
        this.timers.set(next[0], {
          ...next[1],
          due: this.now + next[1].repeat,
        });
      }
      next[1].callback();
    }
    this.now = target;
  }

  hasDelay(ms: number): boolean {
    return [...this.timers.values()].some((timer) =>
      !timer.signal && timer.due - this.now === ms
    );
  }
}

export class Fixture {
  readonly registrations: Handler[] = [];
  module: Record<string, unknown> = {};
  readonly calls: string[] = [];
  readonly rpcs: RpcCall[] = [];
  readonly outcomes: Parameters[] = [];
  readonly logs: unknown[][] = [];
  readonly background: Promise<void>[] = [];
  readonly unexpected: string[] = [];
  readonly completionBodies: Record<string, unknown>[] = [];
  private messagesUsed = 0;
  readonly clock = new Clock();
  readonly settlementDone = deferred();
  readonly settlementGate = deferred();
  readonly responses: Response[] = [];
  successfulSettlements = 0;
  completionSignal: AbortSignal | null = null;
  readonly settlementSignals: AbortSignal[] = [];
  private source: ReadableStreamDefaultController<Uint8Array> | undefined;
  private sourceEnded = false;

  constructor(
    readonly options: Options,
    private readonly realSetTimeout: typeof setTimeout,
  ) {}

  async waitFor(predicate: () => boolean, label: string): Promise<void> {
    for (let turn = 0; turn < 500; turn++) {
      if (predicate()) return;
      // Yield for real crypto operations without advancing the fake deadlines.
      await new Promise<void>((resolve) => this.realSetTimeout(resolve, 0));
    }
    throw new Error(`Timed out waiting for ${label}`);
  }

  rpc(name: string): RpcCall[] {
    return this.rpcs.filter((call) => call.name === name);
  }

  async chat(
    options: {
      signal?: AbortSignal;
      authorized?: boolean;
      token?: string | null;
      body?: Record<string, unknown>;
    } = {},
  ): Promise<Response> {
    const headers = new Headers({
      authorization: `Bearer ${
        options.authorized === false ? "fake-wrong-key" : "fake-accepted-key"
      }`,
      "content-type": "application/json",
      "x-device-id": OTHER_DEVICE_ID,
      "x-forwarded-for": "192.0.2.1",
    });
    const token = options.token === undefined ? TOKEN : options.token;
    if (token !== null) headers.set("x-free-tier-admission", token);
    const response = await this.registrations[0](
      new Request("https://edge.test/free-tier-proxy/chat/completions", {
        method: "POST",
        signal: options.signal,
        headers,
        body: JSON.stringify({
          model: "fixture/cheap",
          messages: [{ role: "user", content: "fixture message" }],
          ...options.body,
        }),
      }),
    );
    this.responses.push(response);
    return response;
  }

  enqueue(text: string): void {
    assert(this.source && !this.sourceEnded, "controlled source is not open");
    this.source.enqueue(new TextEncoder().encode(text));
  }

  eof(): void {
    assert(this.source && !this.sourceEnded, "controlled source is not open");
    this.source.close();
    this.sourceEnded = true;
  }

  readonly fetch: typeof fetch = async (input, init) => {
    const request = new Request(input, init);
    const url = new URL(request.url);
    const key = `${request.method} ${url.href}`;
    const rejectUnexpected = (): never => {
      this.unexpected.push(key);
      throw new Error(`Unexpected offline fetch: ${key}`);
    };
    if (
      url.href === "https://openrouter.ai/api/v1/models" &&
      request.method === "GET"
    ) {
      this.calls.push("models");
      return Response.json({
        data: this.options.models ?? [{
          id: "fixture/cheap",
          pricing: { prompt: "0.0000001", completion: "0.0000002" },
        }],
      });
    }
    if (
      url.href === "https://openrouter.ai/api/v1/chat/completions" &&
      request.method === "POST"
    ) {
      this.calls.push("completion");
      this.completionSignal = request.signal;
      assertEquals(
        request.headers.get("authorization"),
        "Bearer fake-openrouter-key",
      );
      const body = await request.json();
      this.completionBodies.push(body);
      assert((this.options.models ?? [{ id: "fixture/cheap" }])
        .some((model) => model.id === body.model));
      assertEquals(body.stream, true);
      assertEquals(body.usage, { include: true });
      if (this.options.upstreamStatus !== undefined) {
        return new Response(
          this.options.upstreamBody ??
            JSON.stringify({ error: "CONTENT_SENTINEL" }),
          {
            status: this.options.upstreamStatus,
            headers: {
              "content-type": "application/json",
              ...this.options.upstreamHeaders,
            },
          },
        );
      }
      if (this.options.completion === "headers-stall") {
        return await new Promise<Response>((_resolve, reject) => {
          if (request.signal.aborted) {
            reject(request.signal.reason);
          } else {
            request.signal.addEventListener(
              "abort",
              () => reject(request.signal.reason),
              { once: true },
            );
          }
        });
      }
      if (this.options.completion === "controlled") {
        return new Response(
          new ReadableStream<Uint8Array>({
            start: (controller) => this.source = controller,
            cancel: () => {
              this.sourceEnded = true;
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      return new Response(
        new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(new TextEncoder().encode(KNOWN_SSE));
            controller.close();
          },
        }),
        { headers: { "content-type": "text/event-stream" } },
      );
    }
    if (
      url.origin === ENV.SUPABASE_URL && request.method === "GET" &&
      (url.pathname === "/rest/v1/free_tier_usage" ||
        url.pathname === "/rest/v1/free_tier_global_usage")
    ) {
      const table = url.pathname.slice("/rest/v1/".length);
      this.calls.push(table);
      if (table === "free_tier_global_usage") return Response.json([]);
      assertEquals(url.searchParams.get("device_id"), `eq.${DEVICE_ID}`);
      const row = this.options.deviceUsage;
      return Response.json(row === undefined ? [] : [row]);
    }
    if (
      url.origin !== ENV.SUPABASE_URL || request.method !== "POST" ||
      url.search || !url.pathname.startsWith("/rest/v1/rpc/")
    ) {
      return rejectUnexpected();
    }
    const name = url.pathname.slice("/rest/v1/rpc/".length);
    if (
      ![
        "record_failure_proxy_outcome",
        "issue_free_tier_install_admission",
        "resolve_free_tier_install_admission",
        "reserve_free_tier_request",
        "mark_free_tier_request_dispatched",
        "settle_free_tier_request",
        "free_tier_client_window_usage",
      ].includes(name)
    ) return rejectUnexpected();
    assertEquals(
      request.headers.get("apikey"),
      JSON.parse(ENV.SUPABASE_SECRET_KEYS).default,
    );
    assertEquals(request.headers.get("authorization"), null);
    const parameters = await request.json();
    if (name === "record_failure_proxy_outcome") {
      this.outcomes.push(parameters);
      return Response.json(null);
    }
    this.calls.push(name);
    this.rpcs.push({ name, parameters });
    switch (name) {
      case "issue_free_tier_install_admission":
        assertEquals(Object.keys(parameters).sort(), [
          "p_client_hash",
          "p_device_id",
          "p_token_hash",
        ]);
        return Response.json({
          issued: !this.options.admissionRefused,
          ...(this.options.admissionCode === undefined
            ? {}
            : { code: this.options.admissionCode }),
        });
      case "resolve_free_tier_install_admission":
        assertEquals(Object.keys(parameters), ["p_token_hash"]);
        assert(/^[0-9a-f]{64}$/.test(parameters.p_token_hash));
        return Response.json(this.options.revoked ? null : DEVICE_ID);
      case "reserve_free_tier_request": {
        const limit = this.options.messageLimit;
        if (this.options.reservationCode !== undefined) {
          return Response.json({
            granted: false,
            code: this.options.reservationCode,
          });
        }
        if (
          this.options.denied ||
          (limit !== undefined && this.messagesUsed >= limit)
        ) {
          return Response.json({ granted: false, code: "device_limit" });
        }
        if (limit !== undefined) this.messagesUsed++;
        return Response.json({
          granted: true,
          messages_used: limit === undefined ? 1 : this.messagesUsed,
          remaining: limit === undefined ? 9 : limit - this.messagesUsed,
        });
      }
      case "free_tier_client_window_usage": {
        assertEquals(Object.keys(parameters), ["p_client_hash"]);
        assert(/^[0-9a-f]{64}$/.test(parameters.p_client_hash));
        const usage = this.options.clientWindow ??
          { messages_used: 0, cost_usd: 0 };
        if (usage === "fails") {
          return Response.json({
            code: "fixture_failure",
            message: "CONTENT_SENTINEL",
          }, { status: 500 });
        }
        return Response.json([usage]);
      }
      case "mark_free_tier_request_dispatched":
        return Response.json(!this.options.dispatchFails);
      case "settle_free_tier_request":
        this.settlementSignals.push(request.signal);
        if (this.options.holdSettlement) await this.settlementGate.promise;
        if (this.options.settlementFails) {
          return Response.json({
            code: "fixture_failure",
            message: "offline fixture",
          }, {
            status: 500,
          });
        }
        this.successfulSettlements++;
        return Response.json({
          settled: true,
          code: parameters.p_delivered ? "settled" : "refunded",
        });
      default:
        return rejectUnexpected();
    }
  };

  async waitSettlement(): Promise<void> {
    let done = false;
    void this.settlementDone.promise.then(() => done = true);
    await this.waitFor(() => done, "background settlement completion");
    await this.settlementDone.promise;
    // Let competing EOF/cancel continuations run before counting finalizations.
    await new Promise<void>((resolve) => this.realSetTimeout(resolve, 0));
  }

  async cleanup(): Promise<void> {
    this.settlementGate.resolve();
    for (const response of this.responses) {
      if (response.body && !response.body.locked && !response.bodyUsed) {
        await response.body.cancel();
      }
    }
    if (this.source && !this.sourceEnded) this.eof();
  }
}

let active = false;

/** Serialized scopes reset module caches and restore globals even on failure. */
export async function withFixture(
  run: (fixture: Fixture) => Promise<void>,
  options: Options = {},
): Promise<void> {
  assert(!active, "global fixtures must never overlap");
  active = true;
  const previousEnv = new Map(
    Object.keys(ENV).map((name) => [name, Deno.env.get(name)]),
  );
  const originals = {
    edgeRuntime: Reflect.get(globalThis, "EdgeRuntime"),
    serve: Deno.serve,
    fetch: globalThis.fetch,
    setTimeout: globalThis.setTimeout,
    clearTimeout: globalThis.clearTimeout,
    setInterval: globalThis.setInterval,
    clearInterval: globalThis.clearInterval,
    unrefTimer: Reflect.get(Deno, "unrefTimer"),
    timeout: AbortSignal.timeout,
    now: Date.now,
    log: console.log,
    error: console.error,
  };
  const fixture = new Fixture(options, originals.setTimeout);
  try {
    for (const [name, value] of Object.entries(ENV)) Deno.env.set(name, value);
    if (options.admissionFlag === null) {
      Deno.env.delete("FREE_TIER_REQUIRE_ADMISSION");
    } else if (options.admissionFlag !== undefined) {
      Deno.env.set("FREE_TIER_REQUIRE_ADMISSION", options.admissionFlag);
    }
    Deno.serve = ((handler: Handler) => {
      fixture.registrations.push(handler);
      return {};
    }) as typeof Deno.serve;
    Reflect.set(globalThis, "EdgeRuntime", {
      waitUntil: (task: Promise<void>) => fixture.background.push(task),
    });
    globalThis.fetch = fixture.fetch;
    globalThis.setTimeout =
      ((callback: (...args: unknown[]) => void, ms = 0, ...args: unknown[]) =>
        fixture.clock.set(
          () => callback(...args),
          ms,
        )) as unknown as typeof setTimeout;
    globalThis.clearTimeout = (id) => {
      if (typeof id === "number") fixture.clock.timers.delete(id);
    };
    globalThis.setInterval =
      ((callback: (...args: unknown[]) => void, ms = 0, ...args: unknown[]) =>
        fixture.clock.set(
          () => callback(...args),
          ms,
          false,
          Math.max(1, ms),
        )) as unknown as typeof setInterval;
    globalThis.clearInterval = globalThis.clearTimeout;
    Reflect.set(Deno, "unrefTimer", (id: number) => {
      if (!fixture.clock.timers.has(id)) originals.unrefTimer?.(id);
    });
    Date.now = () => fixture.clock.now;
    AbortSignal.timeout = (ms) => {
      const controller = new AbortController();
      fixture.clock.set(
        () => controller.abort(new DOMException("Timed out", "TimeoutError")),
        ms,
        true,
      );
      return controller.signal;
    };
    // RPC response consumption precedes the detached handler's completion.
    // Its existing success/failure log marks the end, without a production hook.
    console.log = (...args) => {
      fixture.logs.push(args);
      originals.log(...args);
      if (args[0] === "free-tier: usage updated") {
        fixture.settlementDone.resolve();
      }
    };
    console.error = (...args) => {
      fixture.logs.push(args);
      originals.error(...args);
      if (
        args[0] ===
          "free-tier: settlement permanently failed after retries, reservation left pending"
      ) {
        fixture.settlementDone.resolve();
      }
    };
    const moduleUrl = options.moduleUrl === undefined
      ? new URL("./index.ts", import.meta.url)
      : new URL(options.moduleUrl.href);
    moduleUrl.searchParams.set("fixture", crypto.randomUUID());
    fixture.module = await import(moduleUrl.href);
    await run(fixture);
    await Promise.all(fixture.background);
    // Supabase starts a zero-delay auth tick even with no signed-in user.
    fixture.clock.advance(0);
    await new Promise<void>((resolve) => originals.setTimeout(resolve, 0));
    assertEquals(fixture.registrations.length, 1);
    assertEquals(
      fixture.unexpected,
      [],
      "unexpected fetch was swallowed by handler",
    );
    assertEquals(
      [...fixture.clock.timers.values()].filter((timer) =>
        !timer.signal && timer.repeat === undefined
      )
        .length,
      0,
      "handler left a deadline or retry timer pending",
    );
  } finally {
    try {
      await fixture.cleanup();
    } finally {
      fixture.clock.timers.clear();
      Reflect.set(globalThis, "EdgeRuntime", originals.edgeRuntime);
      Deno.serve = originals.serve;
      globalThis.fetch = originals.fetch;
      globalThis.setTimeout = originals.setTimeout;
      globalThis.clearTimeout = originals.clearTimeout;
      globalThis.setInterval = originals.setInterval;
      globalThis.clearInterval = originals.clearInterval;
      Reflect.set(Deno, "unrefTimer", originals.unrefTimer);
      AbortSignal.timeout = originals.timeout;
      Date.now = originals.now;
      console.log = originals.log;
      console.error = originals.error;
      for (const [name, value] of previousEnv) {
        if (value === undefined) Deno.env.delete(name);
        else Deno.env.set(name, value);
      }
      active = false;
    }
  }
}
