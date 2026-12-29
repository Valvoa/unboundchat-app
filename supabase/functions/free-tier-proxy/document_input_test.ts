// SPDX-License-Identifier: MIT
import { assert, assertEquals } from "@std/assert";
import { withFixture } from "./index_test_harness.ts";

// Encoded PDFs can expand too: submitted byte counts do not bound model input.
for (
  const fileData of [
    "https://documents.test/private-medical-condition.pdf",
    "https://documents.test/download?id=private-medical-condition",
    "data:application/pdf;base64,JVBERi0xLjQK",
    "data:application/octet-stream;base64,JVBERi0xLjQK",
  ]
) {
  Deno.test(`document expansion is refused before dispatch: ${fileData.split(":")[0]}`, async () => {
    await withFixture(async (fixture) => {
      const response = await fixture.chat({
        body: {
          messages: [{
            role: "user",
            content: [{
              type: "file",
              file: { filename: "document.pdf", file_data: fileData },
            }],
          }],
        },
      });
      // Drain admitted streams as well, so the red run finishes settlement.
      const body = await response.text();
      if (response.status === 200) await fixture.waitSettlement();
      assertEquals(response.status, 400);
      assertEquals(JSON.parse(body).reason, "messages_invalid");
      assertEquals(JSON.parse(body).reason_detail, "content_part_type");
      assertEquals(fixture.rpc("reserve_free_tier_request"), []);
      assertEquals(fixture.calls.includes("models"), false);
      assertEquals(fixture.calls.includes("completion"), false);
      await fixture.waitFor(() => fixture.outcomes.length === 1, "counter");
      assertEquals(fixture.outcomes[0].p_detail, "content_part_type");
      assert(
        fixture.logs.some((args) =>
          String(args[0]).includes('"event":"proxy.response.failed"')
        ),
      );
      assert(
        !JSON.stringify(fixture.logs).includes("private-medical-condition"),
      );
      assert(!JSON.stringify(fixture.outcomes).includes(fileData));
    });
  });
}
