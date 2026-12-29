// SPDX-License-Identifier: MIT
import { assert, assertEquals, assertRejects, assertThrows } from "@std/assert";
import { DeletionStepError } from "./cleanup.ts";
import {
  HERMES_TERMINAL_PURGE_TIMEOUT_MS,
  type HermesDeletionOperation,
  type HermesTerminalPurgeConfig,
  isCanonicalHttpsOrigin,
  loadHermesTerminalPurgeConfig,
  parseHermesTerminalPending,
  parseHermesTerminalProof,
  requestHermesTerminalPurge,
  runHermesTerminalPurge,
} from "./hermes_terminal_purge.ts";

const ACCOUNT = "11111111-1111-4111-8111-111111111111";
const ACTOR = "22222222-2222-4222-8222-222222222222";
const OPERATION = "44444444-4444-4444-8444-444444444444";
const ORIGIN = "https://relay.example.test";
const BASELINE = "baseline-v1";

function operation(
  overrides: Partial<HermesDeletionOperation> = {},
): HermesDeletionOperation {
  return {
    operation_id: OPERATION,
    user_id: ACCOUNT,
    caller_kind: "admin",
    actor_user_id: ACTOR,
    status: "hermes",
    progress: {},
    hermes_policy: "required",
    hermes_target_origin: ORIGIN,
    hermes_inventory_baseline_id: BASELINE,
    ...overrides,
  };
}

function config(
  overrides: Partial<HermesTerminalPurgeConfig> = {},
): HermesTerminalPurgeConfig {
  return {
    policy: "required",
    targetOrigin: ORIGIN,
    inventoryBaselineId: BASELINE,
    serviceBearer: "service-secret",
    ...overrides,
  };
}

function completedPayload(overrides: Record<string, unknown> = {}) {
  return {
    account_id: ACCOUNT,
    operation_id: OPERATION,
    state: "COMPLETED",
    verified: true,
    account_generation: "55555555-5555-4555-8555-555555555555",
    inventory_version: 2,
    expected_token_count: 2,
    expected_gateway_count: 1,
    started_at: 1000,
    verified_at: 2000,
    inventory_baseline_id: BASELINE,
    ...overrides,
  };
}

function pendingPayload(reason = "cleanup_pending") {
  return {
    account_id: ACCOUNT,
    operation_id: OPERATION,
    state: "PURGING",
    verified: false,
    pending_reason: reason,
    inventory_version: 2,
    started_at: 1000,
  };
}

function envReader(overrides: Record<string, string | undefined> = {}) {
  const values: Record<string, string | undefined> = {
    HERMES_ACCOUNT_DELETION_POLICY: "required",
    HERMES_TERMINAL_PURGE_ORIGIN: ORIGIN,
    HERMES_INVENTORY_BASELINE_ID: BASELINE,
    RELAY_DELETION_TOKEN: "service-secret",
    ...overrides,
  };
  return (name: string) => values[name];
}

Deno.test("Hermes settings are required and the origin is canonical HTTPS", () => {
  assertEquals(loadHermesTerminalPurgeConfig(envReader()), config());
  for (
    const [name, value] of [
      ["HERMES_ACCOUNT_DELETION_POLICY", undefined],
      ["HERMES_ACCOUNT_DELETION_POLICY", "optional"],
      ["HERMES_TERMINAL_PURGE_ORIGIN", "http://relay.example.test"],
      ["HERMES_TERMINAL_PURGE_ORIGIN", `${ORIGIN}/path`],
      ["HERMES_TERMINAL_PURGE_ORIGIN", "https://user@relay.example.test"],
      ["HERMES_INVENTORY_BASELINE_ID", "bad baseline"],
      ["RELAY_DELETION_TOKEN", ""],
    ] as const
  ) {
    assertThrows(
      () => loadHermesTerminalPurgeConfig(envReader({ [name]: value })),
      DeletionStepError,
      "MISSING_HERMES_PURGE_CONFIG",
    );
  }
  assert(isCanonicalHttpsOrigin(ORIGIN));
  assert(!isCanonicalHttpsOrigin(`${ORIGIN}/`));
});

Deno.test("strict completed proof accepts only the exact frozen receipt", () => {
  assertEquals(
    parseHermesTerminalProof(completedPayload(), operation(), config()),
    {
      accountId: ACCOUNT,
      operationId: OPERATION,
      state: "COMPLETED",
      verified: true,
      inventoryVersion: 2,
      accountGeneration: "55555555-5555-4555-8555-555555555555",
      expectedTokenCount: 2,
      expectedGatewayCount: 1,
      startedAt: 1000,
      verifiedAt: 2000,
      inventoryBaselineId: BASELINE,
    },
  );

  for (
    const invalid of [
      completedPayload({ account_id: ACTOR }),
      completedPayload({ operation_id: ACCOUNT }),
      completedPayload({ state: "PURGING" }),
      completedPayload({ verified: false }),
      completedPayload({ inventory_version: 1 }),
      completedPayload({ expected_token_count: "2" }),
      completedPayload({ expected_gateway_count: -1 }),
      completedPayload({ started_at: 1.5 }),
      completedPayload({ verified_at: 999 }),
      completedPayload({ inventory_baseline_id: "other" }),
      { ...completedPayload(), future_field: true },
    ]
  ) {
    assertThrows(
      () => parseHermesTerminalProof(invalid, operation(), config()),
      DeletionStepError,
      "INVALID_HERMES_PURGE_PROOF",
    );
  }
});

Deno.test("pending reasons keep retry and pause policy exact", () => {
  for (
    const [reason, retryable] of [
      ["cleanup_pending", true],
      ["cleanup_retry", true],
      ["inventory_unqualified", false],
      ["automatic_retries_exhausted", false],
    ] as const
  ) {
    const pending = parseHermesTerminalPending(
      pendingPayload(reason),
      operation(),
    );
    assertEquals(pending.reason, reason);
    assertEquals(pending.retryable, retryable);
  }
  assertThrows(
    () => parseHermesTerminalPending(pendingPayload("future"), operation()),
    DeletionStepError,
    "INVALID_HERMES_PURGE_PROOF",
  );
});

Deno.test("fixed POST and later GET use the same identity and redirect fence", async () => {
  const requests: Array<{ url: string; init: RequestInit }> = [];
  const fetcher: typeof fetch = (input, init) => {
    requests.push({ url: String(input), init: init ?? {} });
    return Promise.resolve(
      new Response(JSON.stringify(pendingPayload()), { status: 202 }),
    );
  };
  const signal = new AbortController().signal;

  await requestHermesTerminalPurge(
    operation(),
    config(),
    fetcher,
    () => signal,
  );
  await requestHermesTerminalPurge(
    operation({ progress: { hermes_request_started: true } }),
    config(),
    fetcher,
    () => signal,
  );

  assertEquals(
    requests[0].url,
    `${ORIGIN}/internal/v1/accounts/${ACCOUNT}/terminal-purge`,
  );
  assertEquals(requests[0].init.method, "POST");
  assertEquals(
    requests[0].init.body,
    JSON.stringify({ operation_id: OPERATION }),
  );
  assertEquals(requests[0].init.redirect, "error");
  assertEquals(requests[0].init.signal, signal);
  assertEquals(
    requests[1].url,
    `${ORIGIN}/internal/v1/accounts/${ACCOUNT}/terminal-purge/${OPERATION}`,
  );
  assertEquals(requests[1].init.method, "GET");
  assertEquals(requests[1].init.body, undefined);
  assertEquals(HERMES_TERMINAL_PURGE_TIMEOUT_MS, 25_000);
});

Deno.test("only explicit exhausted retry restarts a saved Hermes request", async () => {
  const requests: Array<{ url: string; init: RequestInit }> = [];
  const fetcher: typeof fetch = (input, init) => {
    requests.push({ url: String(input), init: init ?? {} });
    return Promise.resolve(
      new Response(JSON.stringify(pendingPayload()), { status: 202 }),
    );
  };
  const requestWithIntent = requestHermesTerminalPurge as unknown as (
    current: HermesDeletionOperation,
    currentConfig: HermesTerminalPurgeConfig,
    currentFetcher: typeof fetch,
    deadlineSignal: () => AbortSignal,
    intent: { retryHermesCleanup: boolean },
  ) => ReturnType<typeof requestHermesTerminalPurge>;
  const signal = new AbortController().signal;

  await requestWithIntent(
    operation({
      progress: {
        hermes_request_started: true,
        hermes_pending_reason: "automatic_retries_exhausted",
      },
    }),
    config(),
    fetcher,
    () => signal,
    { retryHermesCleanup: true },
  );
  await requestWithIntent(
    operation({
      progress: {
        hermes_request_started: true,
        hermes_pending_reason: "automatic_retries_exhausted",
      },
    }),
    config(),
    fetcher,
    () => signal,
    { retryHermesCleanup: false },
  );
  await requestWithIntent(
    operation({
      progress: {
        hermes_request_started: true,
        hermes_pending_reason: "inventory_unqualified",
      },
    }),
    config(),
    fetcher,
    () => signal,
    { retryHermesCleanup: true },
  );

  assertEquals(requests[0].init.method, "POST");
  assertEquals(
    requests[0].url,
    `${ORIGIN}/internal/v1/accounts/${ACCOUNT}/terminal-purge`,
  );
  assertEquals(
    requests[0].init.body,
    JSON.stringify({ operation_id: OPERATION }),
  );
  assertEquals(requests[1].init.method, "GET");
  assertEquals(requests[2].init.method, "GET");
});

Deno.test("redirect, auth, conflict, timeout, and malformed replies never prove cleanup", async () => {
  const cases: Array<[number | "throw", string]> = [
    ["throw", "HERMES_PURGE_UNAVAILABLE"],
    [301, "HERMES_PURGE_UNAVAILABLE"],
    [401, "HERMES_PURGE_AUTH_FAILED"],
    [403, "HERMES_PURGE_AUTH_FAILED"],
    [409, "HERMES_OPERATION_MISMATCH"],
    [500, "HERMES_PURGE_UNAVAILABLE"],
  ];
  for (const [status, code] of cases) {
    await assertRejects(
      () =>
        requestHermesTerminalPurge(
          operation(),
          config(),
          status === "throw"
            ? (() => Promise.reject(new TypeError("redirect or timeout")))
            : (() => Promise.resolve(new Response(null, { status }))),
        ),
      DeletionStepError,
      code,
    );
  }
  await assertRejects(
    () =>
      requestHermesTerminalPurge(
        operation(),
        config(),
        () => Promise.resolve(new Response("not-json", { status: 200 })),
      ),
    DeletionStepError,
    "INVALID_HERMES_PURGE_PROOF",
  );
});

Deno.test("one config snapshot binds before fetch and checkpoints exact proof", async () => {
  const events: string[] = [];
  const reads: string[] = [];
  const result = await runHermesTerminalPurge(
    operation({
      hermes_policy: "historical_unknown",
      hermes_target_origin: null,
      hermes_inventory_baseline_id: null,
    }),
    "55555555-5555-4555-8555-555555555555",
    () => {
      events.push("heartbeat");
      return Promise.resolve();
    },
    {
      bind(current, _lease, loaded) {
        events.push("bind");
        return Promise.resolve({
          ...current,
          hermes_policy: "required",
          hermes_target_origin: loaded.targetOrigin,
          hermes_inventory_baseline_id: loaded.inventoryBaselineId,
        });
      },
      persistPending() {
        return Promise.reject(new Error("unexpected pending"));
      },
      checkpoint(_operationId, _lease, proof) {
        events.push(`checkpoint:${proof.expectedTokenCount}`);
        return Promise.resolve(operation({ status: "auth" }));
      },
    },
    {
      readEnv(name) {
        reads.push(name);
        return envReader()(name);
      },
      fetcher: (_input, init) => {
        events.push("fetch");
        assertEquals(init?.redirect, "error");
        return Promise.resolve(
          new Response(JSON.stringify(completedPayload()), { status: 200 }),
        );
      },
    },
  );
  assertEquals(result.kind, "completed");
  assertEquals(events, [
    "bind",
    "heartbeat",
    "fetch",
    "heartbeat",
    "checkpoint:2",
  ]);
  assertEquals(reads, [
    "HERMES_ACCOUNT_DELETION_POLICY",
    "HERMES_TERMINAL_PURGE_ORIGIN",
    "HERMES_INVENTORY_BASELINE_ID",
    "RELAY_DELETION_TOKEN",
  ]);
});

Deno.test("missing or changed config makes zero relay requests", async () => {
  let fetches = 0;
  const fetcher: typeof fetch = () => {
    fetches++;
    return Promise.resolve(new Response(null, { status: 500 }));
  };
  const persistence = {
    bind() {
      return Promise.reject(new DeletionStepError("HERMES_TARGET_MISMATCH"));
    },
    persistPending() {
      return Promise.resolve(operation());
    },
    checkpoint() {
      return Promise.resolve(operation({ status: "auth" }));
    },
  };
  await assertRejects(
    () =>
      runHermesTerminalPurge(
        operation(),
        "55555555-5555-4555-8555-555555555555",
        async () => {},
        persistence,
        {
          readEnv: envReader({ HERMES_TERMINAL_PURGE_ORIGIN: undefined }),
          fetcher,
        },
      ),
    DeletionStepError,
    "MISSING_HERMES_PURGE_CONFIG",
  );
  await assertRejects(
    () =>
      runHermesTerminalPurge(
        operation(),
        "55555555-5555-4555-8555-555555555555",
        async () => {},
        persistence,
        {
          readEnv: envReader({
            HERMES_TERMINAL_PURGE_ORIGIN: "https://other.test",
          }),
          fetcher,
        },
      ),
    DeletionStepError,
    "HERMES_TARGET_MISMATCH",
  );
  assertEquals(fetches, 0);
});

Deno.test("lost relay responses retry the same operation identity", async () => {
  const bodies: string[] = [];
  let attempts = 0;
  const fetcher: typeof fetch = (_input, init) => {
    bodies.push(String(init?.body));
    attempts++;
    if (attempts === 1) return Promise.reject(new TypeError("lost response"));
    return Promise.resolve(
      new Response(JSON.stringify(completedPayload()), { status: 200 }),
    );
  };
  await assertRejects(
    () => requestHermesTerminalPurge(operation(), config(), fetcher),
    DeletionStepError,
  );
  const second = await requestHermesTerminalPurge(
    operation(),
    config(),
    fetcher,
  );
  assertEquals(second.kind, "completed");
  assertEquals(bodies, [
    JSON.stringify({ operation_id: OPERATION }),
    JSON.stringify({ operation_id: OPERATION }),
  ]);
});

Deno.test("a lost binding response retries the identical durable binding", async () => {
  const durable = { binding: null as HermesDeletionOperation | null };
  let loseFirstResponse = true;
  let fetches = 0;
  const initial = operation({
    hermes_policy: "historical_unknown",
    hermes_target_origin: null,
    hermes_inventory_baseline_id: null,
  });
  const persistence = {
    bind(
      current: HermesDeletionOperation,
      _lease: string,
      loaded: HermesTerminalPurgeConfig,
    ) {
      durable.binding ??= {
        ...current,
        hermes_policy: "required",
        hermes_target_origin: loaded.targetOrigin,
        hermes_inventory_baseline_id: loaded.inventoryBaselineId,
      };
      if (loseFirstResponse) {
        loseFirstResponse = false;
        return Promise.reject(new TypeError("binding response lost"));
      }
      return Promise.resolve(durable.binding);
    },
    persistPending() {
      return Promise.resolve(durable.binding!);
    },
    checkpoint() {
      return Promise.resolve(operation({ status: "auth" }));
    },
  };
  const options = {
    readEnv: envReader(),
    fetcher: (() => {
      fetches++;
      return Promise.resolve(
        new Response(JSON.stringify(completedPayload()), { status: 200 }),
      );
    }) as typeof fetch,
  };

  await assertRejects(() =>
    runHermesTerminalPurge(
      initial,
      "55555555-5555-4555-8555-555555555555",
      async () => {},
      persistence,
      options,
    )
  );
  assertEquals(fetches, 0);
  const resumed = await runHermesTerminalPurge(
    initial,
    "55555555-5555-4555-8555-555555555555",
    async () => {},
    persistence,
    options,
  );

  assertEquals(resumed.kind, "completed");
  assertEquals(fetches, 1);
  assertEquals(durable.binding?.operation_id, OPERATION);
  assertEquals(durable.binding?.hermes_target_origin, ORIGIN);
  assertEquals(durable.binding?.hermes_inventory_baseline_id, BASELINE);
});

Deno.test("v1 is readable but cannot authorize a new checkpoint", async () => {
  const historical = completedPayload({ inventory_version: 1 });
  Reflect.deleteProperty(historical, "account_generation");
  assertEquals(
    parseHermesTerminalProof(historical, operation(), config())
      .inventoryVersion,
    1,
  );
  let checkpoints = 0;
  await assertRejects(
    () =>
      runHermesTerminalPurge(operation(), "lease", async () => {}, {
        bind(current) {
          return Promise.resolve(current);
        },
        persistPending() {
          return Promise.reject(new Error("unexpected_pending"));
        },
        checkpoint() {
          checkpoints++;
          return Promise.resolve(operation());
        },
      }, {
        readEnv: envReader(),
        fetcher: () => Promise.resolve(Response.json(historical)),
      }),
    DeletionStepError,
    "INVALID_HERMES_PURGE_PROOF",
  );
  assertEquals(checkpoints, 0);
});

Deno.test("v2 needs exact generation or a qualified empty account", () => {
  for (const generation of [undefined, "invalid", "", 42, null]) {
    assertThrows(
      () =>
        parseHermesTerminalProof(
          completedPayload({ account_generation: generation }),
          operation(),
          config(),
        ),
      DeletionStepError,
      "INVALID_HERMES_PURGE_PROOF",
    );
  }
  const empty = parseHermesTerminalProof(
    completedPayload({
      account_generation: null,
      expected_token_count: 0,
      expected_gateway_count: 0,
    }),
    operation(),
    config(),
  );
  assertEquals(empty.inventoryVersion, 2);
  if (empty.inventoryVersion === 2) assertEquals(empty.accountGeneration, null);
});
