// SPDX-License-Identifier: MIT
import type { StoredRichPayloadV1, StoredMediaKind } from "./app-event-projector";
import { stockAnswerText } from "./notify-classifier";
import { uiBlocksToPreviewText, visiblePreviewText } from "./ui-block-text";

export interface NotificationPreview {
  eventId: string;
  class: "final" | "needs_input";
  title: string;
  sender: string;
  text: string | null;
  mediaKind: StoredMediaKind | null;
}

// Bound UTF-16 too: Android and Dart use code-unit lengths. Never split a pair.
function bounded(value: string, limit: number): string {
  let result = "";
  for (const character of value) {
    if (result.length + character.length > limit) break;
    result += character;
  }
  return result;
}
export function notificationPreview(eventId: string, title: string, payload: StoredRichPayloadV1): NotificationPreview | null {
  // Typed attention requests win before any text heuristic.
  const kind = "contentKind" in payload ? payload.contentKind : "text";
  const body = "prompt" in payload ? payload.prompt.body
    : kind === "media" ? "" : stockAnswerText(payload.fallbackText);
  if (body === null) return null;
  const markdown = kind === "prompt" || payload.rich?.textFormat === "markdown";
  const text = visiblePreviewText(uiBlocksToPreviewText(body, title), markdown);
  if (kind !== "media" && !text) return null;
  return {
    eventId,
    class: kind === "prompt" ? "needs_input" : "final",
    title: bounded(visiblePreviewText(title, false), 80),
    sender: "Hermes",
    text: kind === "media" ? null : bounded(text, 160),
    mediaKind: "media" in payload ? payload.media.kind : null,
  };
}
