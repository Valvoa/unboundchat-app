// SPDX-License-Identifier: MIT
/** Offline actual-handler cache measurements; no provider/network calls. */
import { assert, assertEquals } from "@std/assert";
import { cpuUsage } from "node:process";
import { withFixture } from "../../supabase/functions/free-tier-proxy/index_test_harness.ts";

const realSetTimeout = globalThis.setTimeout;
const callers = 50;
const catalogRows = 2000;
const simulatedUpstreamMs = 50;
const catalog = JSON.stringify({
  data: Array.from({ length: catalogRows }, (_, index) => ({
    id: index === 0 ? "fixture/cheap" : `fixture/cheap-${index}`,
    pricing: { prompt: "0.0000001", completion: "0.0000002" },
  })),
});
const catalogBytes = new TextEncoder().encode(catalog).byteLength;

interface Measurement {
  variant: "original-handler" | "coalesced-handler";
  phase: "cold" | "expired";
  iteration: number;
  callers: number;
  catalogRows: number;
  simulatedUpstreamMs: number;
  actualCatalogRequests: number;
  actualCatalogResponseBytes: number;
  actualCatalogParseCpuUs: number;
  actualBurstCpuUs: number;
  actualBurstWallMs: number;
  actualRequestP95Ms: number;
  limitations: string;
}

async function measure(
  variant: Measurement["variant"],
  phase: Measurement["phase"],
  iteration: number,
): Promise<Measurement> {
  let result: Measurement | undefined;
  await withFixture(
    async (fixture) => {
      const defaultFetch = globalThis.fetch;
      let requests = 0;
      let parseCpuUs = 0;
      class MeasuredCatalogResponse extends Response {
        override async json(): Promise<unknown> {
          const body = await this.text();
          const start = cpuUsage();
          try {
            return JSON.parse(body);
          } finally {
            const delta = cpuUsage(start);
            parseCpuUs += delta.user + delta.system;
          }
        }
      }
      globalThis.fetch = async (input, init) => {
        const request = new Request(input, init);
        if (request.url !== "https://openrouter.ai/api/v1/models") {
          return await defaultFetch(input, init);
        }
        assertEquals(request.method, "GET");
        requests++;
        fixture.calls.push("models");
        await new Promise<void>((resolve) =>
          realSetTimeout(resolve, simulatedUpstreamMs)
        );
        assert(!request.signal.aborted, "controlled original deadline expired");
        return new MeasuredCatalogResponse(catalog, {
          headers: { "content-type": "application/json" },
        });
      };
      const run = async () => {
        const start = performance.now();
        const response = await fixture.registrations[0](
          new Request("https://edge.test/free-tier-proxy/models", {
            headers: { authorization: "Bearer fake-accepted-key" },
          }),
        );
        fixture.responses.push(response);
        assertEquals(response.status, 200);
        const body = await response.json();
        assertEquals(body.data.length, catalogRows);
        assertEquals(body.data[0].id, "fixture/cheap");
        assertEquals(
          body.data[catalogRows - 1].id,
          `fixture/cheap-${catalogRows - 1}`,
        );
        return performance.now() - start;
      };
      if (phase === "expired") {
        await run();
        assertEquals(requests, 1);
        fixture.clock.advance(5 * 60 * 1000 + 1);
        requests = 0;
        parseCpuUs = 0;
      }
      const cpuStart = cpuUsage();
      const start = performance.now();
      const latency = await Promise.all(Array.from({ length: callers }, run));
      const wall = performance.now() - start;
      const cpuDelta = cpuUsage(cpuStart);
      assertEquals(requests, variant === "original-handler" ? callers : 1);
      latency.sort((left, right) => left - right);
      result = {
        variant,
        phase,
        iteration,
        callers,
        catalogRows,
        simulatedUpstreamMs,
        actualCatalogRequests: requests,
        actualCatalogResponseBytes: requests * catalogBytes,
        actualCatalogParseCpuUs: parseCpuUs,
        actualBurstCpuUs: cpuDelta.user + cpuDelta.system,
        actualBurstWallMs: wall,
        actualRequestP95Ms: latency[Math.ceil(callers * 0.95) - 1],
        limitations:
          "Offline identical synthetic catalog/50ms delay, actual historical/current handlers and locked SDK. CPU measured by process.cpuUsage: parse CPU covers synchronous upstream JSON parsing; burst CPU includes handler/output/assertion work. p95 includes complete response parsing; single process, no fleet/provider/hosted throughput claim.",
      };
    },
    variant === "original-handler"
      ? {
        moduleUrl: new URL(
          "../../build/cloud-catalog-benchmark-20261002/index-before.ts",
          import.meta.url,
        ),
      }
      : {},
  );
  assert(result !== undefined);
  return result;
}

Deno.test("identical cold and expired catalog bursts record actual before/after CPU bytes and p95", async () => {
  const original = await Deno.readFile(
    new URL(
      "../../build/cloud-catalog-benchmark-20261002/index-before-original.ts",
      import.meta.url,
    ),
  );
  const digest = Array.from(
    new Uint8Array(await crypto.subtle.digest("SHA-256", original)),
    (byte) => byte.toString(16).padStart(2, "0"),
  ).join("");
  assertEquals(
    digest,
    "8906bbf7fba43a9bd2b61cdf9a610342f839802241c8f49170a7bbed63fb12e3",
  );
  const actualBaseline = await Deno.readTextFile(
    new URL(
      "../../build/cloud-catalog-benchmark-20261002/index-before.ts",
      import.meta.url,
    ),
  );
  const expectedBaseline = new TextDecoder().decode(original).replace(
    /from "(\.\/[^"]+)"/g,
    (_match, relative: string) =>
      'from "' + new URL(
        relative,
        new URL(
          "../../supabase/functions/free-tier-proxy/index.ts",
          import.meta.url,
        ),
      ).href + '"',
  );
  assertEquals(
    actualBaseline,
    expectedBaseline,
    "Only relative import addresses may change",
  );
  const measurements: Measurement[] = [];
  for (let iteration = 0; iteration < 5; iteration++) {
    // Alternate first variant to retain warmup/order variation in the evidence.
    const variants: Measurement["variant"][] = iteration % 2 === 0
      ? ["original-handler", "coalesced-handler"]
      : ["coalesced-handler", "original-handler"];
    for (const phase of ["cold", "expired"] as const) {
      for (const variant of variants) {
        measurements.push(await measure(variant, phase, iteration));
      }
    }
  }
  assertEquals(measurements.length, 20);
  console.log(
    "UNBOUND_CATALOG_BURST_MEASUREMENTS " + JSON.stringify(measurements),
  );
});
