// SPDX-License-Identifier: MIT
import { expect, it } from "vitest";
import { uiBlocksToPreviewText } from "../src/ui-block-text";
import { notificationPreview } from "../src/notification-preview";

it.each(["arrays", "objects"])("summarizes deeply nested %s without crashing the notification preview", shape => {
  const open = shape === "arrays" ? "[" : '{"child":';
  const close = shape === "arrays" ? "]" : "}";
  // Object nesting uses a smaller depth to stay under the existing size bound.
  const depth = shape === "arrays" ? 10000 : 6000;
  const source = `{"type":"tree","items":${open.repeat(depth)}"Nested answer"${close.repeat(depth)}}`;
  expect(source.length).toBeLessThan(65536);
  const content = `\`\`\`ui\n${source}\n\`\`\``;
  const payload = { storageVersion: 1 as const, fallbackText: content,
    rich: { textFormat: "markdown" as const, replyToMessageId: null, reactions: [] } };
  expect(notificationPreview("event", "Agent chat", payload)?.text).toBe("Nested answer");
  expect(payload.fallbackText).toBe(content);
});

it("keeps depth-first field order and skips metadata, empty text and non-text leaves", () => {
  const content = '```ui\n{"type":"tree","id":"hidden","items":[null,1,false,"  ",{"url":"hidden","child":[" First answer ","Second answer"]}],"later":"Later answer"}\n```';
  expect(uiBlocksToPreviewText(content, "Fallback")).toBe("First answer");
});

it("uses the existing fallback for deeply nested empty content", () => {
  const content = `\`\`\`ui\n{"type":"tree","items":${"[".repeat(10000)}null${"]".repeat(10000)}}\n\`\`\``;
  expect(uiBlocksToPreviewText(content, "Agent chat")).toBe("Agent chat");
});
