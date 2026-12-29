// SPDX-License-Identifier: MIT
import { expect, it } from "vitest";
import cases from "../../test/fixtures/hermes_message_buttons_cases.json";
import { stripMessageButtons } from "../src/message-buttons";
import { parseCronDelivery } from "../src/cron-delivery";
import { notificationPreview } from "../src/notification-preview";
import { createDescriptorFrame, MAX_FRAME_BYTES } from "../src/protocol";
import { UNBOUNDCHAT_PLATFORM_HINT } from "../src/presentation-hint";
for (const entry of cases) {
  it(entry.name, () => {
    const body = parseCronDelivery(entry.content)?.body ?? entry.content;
    expect(stripMessageButtons(body)).toBe(entry.expected?.body ?? body);
  });
}
it("large messages scan quickly", () => {
  const body = "x".repeat(100000);
  const start = performance.now();
  expect(stripMessageButtons(`${body}\n\`\`\`buttons\n[{"text":"A","send":"a"}]\n\`\`\``)).toBe(body);
  expect(performance.now() - start).toBeLessThan(2000);
});
it("notifications strip buttons", () => {
  expect(notificationPreview("event", "Chat", {
    storageVersion: 1, fallbackText: cases[0]!.content,
    rich: { textFormat: "markdown", replyToMessageId: null, reactions: [] },
  })?.text).toBe("Story");
});
it("only rich profiles advertise the exact hint and every frame fits", () => {
  expect(UNBOUNDCHAT_PLATFORM_HINT.endsWith("\n")).toBe(false);
  expect(UNBOUNDCHAT_PLATFORM_HINT).toContain(String.raw`\( … \)`);
  for (const profile of ["base", "rich", "controls", "linked"] as const) {
    for (const media of [false, true]) {
      const frame = createDescriptorFrame(profile, media);
      if (profile === "base") expect(frame.descriptor).not.toHaveProperty("platform_hint");
      else expect(frame.descriptor).toHaveProperty("platform_hint", UNBOUNDCHAT_PLATFORM_HINT);
      expect(new TextEncoder().encode(JSON.stringify(frame)).byteLength).toBeLessThan(MAX_FRAME_BYTES);
    }
  }
});
