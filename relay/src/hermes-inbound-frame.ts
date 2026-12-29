// SPDX-License-Identifier: MIT
import type {
  StoredInboundPayloadV1,
  StoredMediaInboundPayloadV2,
} from "./app-event-projector";
import type { HermesChannelSourceRoute } from "./hermes-channel-routing";

/** Root source is shared so stock derives the same session for every action. */
export function hermesInboundFrame(input: {
  route: HermesChannelSourceRoute;
  channelName: string;
  chatTopic: string | null;
  ownerId: string;
  messageId: string;
  payload: StoredInboundPayloadV1 | { stop: true };
  bufferId?: string;
  mediaUrl?: string;
}) {
  const payload = input.payload;
  const stop = "stop" in payload;
  const contentKind = !stop && "contentKind" in payload
    ? payload.contentKind
    : "text";
  const response = contentKind === "prompt_response";
  const media = isMediaPayload(payload) ? payload : null;
  const rich = !stop && !response && "rich" in payload ? payload.rich : null;
  if (media !== null && input.mediaUrl === undefined) {
    throw new Error("media_source_unavailable");
  }
  const messageType = media === null
    ? stop || response ? "command" : "text"
    : media.media.kind === "image"
        ? "photo"
        : media.media.kind;
  return {
    type: "inbound",
    event: {
      text: stop ? "/stop" : payload.fallbackText,
      message_type: messageType,
      message_id: input.messageId,
      source: {
        platform: "relay",
        chat_id: input.route.chatId,
        chat_type: input.route.chatType,
        chat_name: input.channelName,
        user_id: input.ownerId,
        user_name: "Owner",
        message_id: input.messageId,
        thread_id: input.route.threadId,
        chat_topic: input.route.threadId === null ? null : input.chatTopic || null,
      },
      ...(response && !stop && "promptResponse" in payload
        ? { prompt_response: payload.promptResponse }
        : {}),
      ...(media === null ? {} : {
        media_urls: [input.mediaUrl!],
        media: [{
          url: input.mediaUrl!,
          mime: media.media.mime,
          filename: media.media.filename,
          size: media.media.size,
        }],
      }),
      ...(rich == null ? {} : {
        reply_to_message_id: rich.replyToMessageId,
        reply_to: { text: rich.replyTo.text, author: rich.replyTo.author, is_own: rich.replyTo.isOwn },
      }),
    },
    ...(input.bufferId === undefined ? {} : { bufferId: input.bufferId }),
  };
}

function isMediaPayload(
  value: StoredInboundPayloadV1 | { stop: true },
): value is StoredMediaInboundPayloadV2 {
  return !("stop" in value) && "contentKind" in value &&
    value.contentKind === "media";
}
