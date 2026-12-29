// SPDX-License-Identifier: MIT
import { classifyOutboundNotification, stockAnswerText } from "../../../relay/src/notify-classifier";
import { parseCronDelivery } from "../../../relay/src/cron-delivery";
import { stripMessageButtons } from "../../../relay/src/message-buttons";
import { uiBlocksToPreviewText, visiblePreviewText } from "../../../relay/src/ui-block-text";
import type { DurableEvent } from "../../../relay/src/conversation-protocol";
import type { OutboundDelivery } from "./app-transport";
/** notification-preview.ts's payload type graph reaches Workerd. Use its same
 * pure text helpers and 160 UTF-16-unit bound, without hosted payload types.
 */
export function processContent(action: Record<string, unknown>, event: DurableEvent): OutboundDelivery {
  const content = typeof action.content === "string" ? action.content : event.content;
  const cron = parseCronDelivery(content), displayText = stripMessageButtons(cron?.body ?? content);
  const notify_class = classifyOutboundNotification(action);
  const answer = action.op === "prompt" ? content : stockAnswerText(content);
  const text = answer === null ? null : visiblePreviewText(uiBlocksToPreviewText(answer, event.conversation.title ?? "UnboundChat"), true);
  let preview = "";
  for (const c of text ?? "") {
    if (preview.length + c.length > 160)
      break;
    preview += c;
  }
  return {
    event, notify_class, preview: notify_class === "silent" || !preview ? null : preview, displayText, cron: cron === null ? null : { jobId: cron.jobId }
  };
}
