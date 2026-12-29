// SPDX-License-Identifier: MIT
import { assertEquals } from "@std/assert";
import { DEVICE_ID, KNOWN_SSE, withFixture } from "./index_test_harness.ts";

// Generated and pinned by free_tier_desktop_request_test.dart using the real
// prompt assembler, request builder and default routing settings. No user data.
const desktopBody = JSON.parse(
  await Deno.readTextFile(
    new URL(
      "../../../test/fixtures/free_tier_desktop_request.json",
      import.meta.url,
    ),
  ),
);

Deno.test("fresh desktop plain send reaches the model and receives an answer", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.chat({
      body: desktopBody,
    });
    const text = await response.text();
    assertEquals(response.status, 200, text);
    assertEquals(text, KNOWN_SSE);
    await fixture.waitSettlement();
    assertEquals(fixture.completionBodies.length, 1);
    const reservation = fixture.rpc("reserve_free_tier_request")[0].parameters;
    assertEquals(reservation.p_device_id, DEVICE_ID);
    const digest = await crypto.subtle.digest(
      "SHA-256",
      new TextEncoder().encode("synthetic-legacy-hash-salt:192.0.2.1"),
    );
    assertEquals(
      reservation.p_client_hash,
      Array.from(new Uint8Array(digest)).map((byte) =>
        byte.toString(16).padStart(2, "0")
      ).join(""),
    );
  }, {
    models: [{
      id: desktopBody.model,
      // Synthetic pricing exercises the existing policy, not live availability.
      pricing: { prompt: "0.000001", completion: "0.0000035" },
    }],
  });
});

for (
  const [name, body, reason] of [
    ["conversation remains bounded", {
      messages: [{ role: "user", content: "x".repeat(8001) }],
    }, "messages_invalid"],
    ["system instructions remain bounded", {
      messages: [{ role: "system", content: "x".repeat(24001) }],
    }, "messages_invalid"],
    ["system budget is pooled", {
      messages: [0, 1].map(() => ({
        role: "system",
        content: "x".repeat(12001),
      })),
    }, "messages_invalid"],
    ["multipart system budget is bounded", {
      messages: [{
        role: "system",
        content: [{ type: "text", text: "x".repeat(24001) }],
      }],
    }, "messages_invalid"],
    ["tools are validated", {
      tools: [{ type: "function", function: { name: "not_allowed" } }],
    }, "tools_invalid"],
  ] as const
) {
  Deno.test(name, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.chat({ body });
      assertEquals(response.status, 400);
      const error = await response.json();
      assertEquals(error.code, "free_tier_bad_request");
      assertEquals(error.reason, reason);
      assertEquals(fixture.rpc("reserve_free_tier_request"), []);
    });
  });
}

Deno.test("catalog and chat use the same unchanged free-tier price filter", async () => {
  await withFixture(async (fixture) => {
    const response = await fixture.registrations[0](
      new Request(
        "https://edge.test/free-tier-proxy/models",
        { headers: { authorization: "Bearer fake-accepted-key" } },
      ),
    );
    assertEquals(
      (await response.json()).data.map((m: { id: string }) => m.id),
      ["fixture/cheap"],
    );
    const rejected = await fixture.chat({
      body: { model: "fixture/expensive" },
    });
    assertEquals(rejected.status, 403);
    assertEquals((await rejected.json()).reason, "model_unavailable");
    assertEquals(fixture.rpc("reserve_free_tier_request"), []);
  }, {
    models: [
      {
        id: "fixture/cheap",
        pricing: { prompt: "0.000001", completion: "0.0000035" },
      },
      {
        id: "fixture/expensive",
        pricing: { prompt: "0.000002", completion: "0.0000035" },
      },
    ],
  });
});
