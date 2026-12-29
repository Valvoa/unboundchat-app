// SPDX-License-Identifier: MIT
import { assertEquals, assertNotEquals } from "@std/assert";
import { getClientHash } from "./client_hash.ts";

const SECRET = "synthetic-legacy-hash-salt";

function request(
  ip: string,
  userAgent: string,
  header = "cf-connecting-ip",
): Request {
  return new Request("https://example.test", {
    headers: {
      [header]: ip,
      "user-agent": userAgent,
    },
  });
}

Deno.test("client hash ignores user-agent rotation for the same IP", async () => {
  const first = await getClientHash(request("203.0.113.10", "agent-a"), SECRET);
  const second = await getClientHash(
    request("203.0.113.10", "completely-different-agent"),
    SECRET,
  );

  assertEquals(first, second);
});

Deno.test("client hash separates different IP addresses", async () => {
  const first = await getClientHash(request("203.0.113.10", "agent"), SECRET);
  const second = await getClientHash(request("203.0.113.11", "agent"), SECRET);

  assertNotEquals(first, second);
});

Deno.test("client hash remains salted by the dedicated secret", async () => {
  const req = request("203.0.113.10", "agent");
  const first = await getClientHash(req, SECRET);
  const second = await getClientHash(
    req,
    "different-synthetic-legacy-hash-salt",
  );

  assertNotEquals(first, second);
});

Deno.test("client hash preserves trusted IP header precedence", async () => {
  const req = new Request("https://example.test", {
    headers: {
      "cf-connecting-ip": "203.0.113.1",
      "x-forwarded-for": "203.0.113.2, 203.0.113.3",
      "x-real-ip": "203.0.113.4",
    },
  });

  assertEquals(
    await getClientHash(req, SECRET),
    await getClientHash(request("203.0.113.1", "ignored"), SECRET),
  );
});

Deno.test("the hash of a known secret and address stays the same", async () => {
  const req = request("203.0.113.10", "agent");
  // Independent fixed vector for the algorithm.
  assertEquals(
    await getClientHash(req, "example-hash-secret"),
    "931b61cdc28686bf9005e1d2bfd0eda670d2a33b74053e38ab30864f09eb89d6",
  );
});
