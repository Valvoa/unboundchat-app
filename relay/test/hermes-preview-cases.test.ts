// SPDX-License-Identifier: MIT
import { expect, it } from "vitest";
import cases from "../../test/fixtures/hermes_preview_cases.json";
import { notificationPreview } from "../src/notification-preview";
import type { StoredRichPayloadV1 } from "../src/app-event-projector";

for (const entry of cases) {
  it(`shared preview: ${entry.name}`, () => {
    const payload: StoredRichPayloadV1 = entry.kind === "prompt"
      ? { storageVersion: 1, contentKind: "prompt", fallbackText: entry.content,
        prompt: { version: 1, body: entry.content, promptId: "a1b2c3.1234abcd",
          kind: "approval", options: [{ id: "once", label: "Allow Once", style: "primary" },
            { id: "deny", label: "Deny", style: "danger" }], state: "open", ownerEvidence: "matching",
          selectedOptionId: null } }
      : entry.kind === "media"
        ? { storageVersion: 2, contentKind: "media", fallbackText: entry.content,
          caption: entry.content,
          rich: { textFormat: "plain", replyToMessageId: null, reactions: [] },
          media: { kind: "image", mediaId: "11111111-1111-4111-8111-111111111111", mime: "image/png",
            filename: "fixture.png", size: 1, sha256: "a".repeat(64) } }
        : { storageVersion: 1, fallbackText: entry.content,
          rich: { textFormat: "markdown", replyToMessageId: null, reactions: [] } };
    const result = notificationPreview("event", "Agent chat", payload);
    expect(result?.class ?? "silent").toBe(entry.expectedClass);
    expect(result?.text ?? null).toBe(entry.expectedText);
  });
}

it("title uses at most 80 UTF-16 units", () => {
  expect(notificationPreview("event", "😀".repeat(100), {
    storageVersion: 1, fallbackText: "Answer",
    rich: { textFormat: "plain", replyToMessageId: null, reactions: [] },
  })?.title).toBe("😀".repeat(40));
});

it("keeps original prose until bounded normalization", () => {
  expect(notificationPreview("event", "Chat", {
    storageVersion: 1, fallbackText: " ".repeat(1024) + "outside the normalization budget",
    rich: { textFormat: "markdown", replyToMessageId: null, reactions: [] },
  })).toBeNull();
});
