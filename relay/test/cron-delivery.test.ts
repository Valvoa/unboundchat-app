// SPDX-License-Identifier: MIT
import { expect, it } from "vitest";
import cases from "../../test/fixtures/hermes_cron_delivery_cases.json";
import { parseCronDelivery } from "../src/cron-delivery";
import { notificationPreview } from "../src/notification-preview";

for (const entry of cases) {
  it(entry.name, () => {
    expect(parseCronDelivery(entry.content)).toEqual(entry.expected);
  });
}
it("200000 characters and hostile near-matches stay fast", () => {
  const body = "x".repeat(200000);
  const start = performance.now();
  expect(parseCronDelivery(`Cronjob Response: Daily\n(job_id: abc)\n-------------\n\n${body}`)?.body).toBe(body);
  expect(parseCronDelivery(`Cronjob Response: ${body}`)).toBeNull();
  expect(performance.now() - start).toBeLessThan(2000);
});
it("cron answers notify, cron progress and lifecycle stay silent", () => {
  function preview(body: string) {
    return notificationPreview("event", "Chat", {
      storageVersion: 1,
      fallbackText: `Cronjob Response: Daily\n(job_id: abc)\n-------------\n\n${body}\n\nTo stop or manage this job, send me a new message (e.g. "stop reminder Daily").`,
      rich: { textFormat: "plain", replyToMessageId: null, reactions: [] },
    });
  }
  expect(preview("Hello")?.text).toBe("Hello");
  expect(preview("💻 terminal()")).toBeNull();
  expect(preview("✅ Approved once")).toBeNull();
});
