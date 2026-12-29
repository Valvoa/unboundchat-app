// SPDX-License-Identifier: MIT
import { readBoundedJson, RequestBodyError } from "../_shared/request_body.ts";

export const MAX_FREE_TIER_BODY_BYTES = 2 * 1024 * 1024;
export const MAX_AGGREGATE_ATTACHMENT_CHARS = 1_500_000;

export type AttachmentBudget = { used: number };

export async function readFreeTierBody(request: Request): Promise<unknown> {
  return await readBoundedJson(request, MAX_FREE_TIER_BODY_BYTES);
}

export function freeTierBodyErrorStatus(error: unknown): 400 | 413 {
  return error instanceof RequestBodyError && error.code === "REQUEST_TOO_LARGE"
    ? 413
    : 400;
}

export function consumeAttachmentBudget(
  value: string,
  budget: AttachmentBudget,
): boolean {
  if (budget.used + value.length > MAX_AGGREGATE_ATTACHMENT_CHARS) {
    return false;
  }
  budget.used += value.length;
  return true;
}

/** Counts the exact sanitized protocol, excluding separately capped byte payloads. */
export function isWithinAggregateInputBudget(
  request: Record<string, unknown>,
  maximumCharacters: number,
  maximumSystemCharacters = 0,
): boolean {
  const messages: Record<string, unknown>[] =
    (request.messages as Record<string, unknown>[]).map(
      (message) => ({
        ...message,
        ...(Array.isArray(message.content)
          ? {
            content: message.content.map((part: Record<string, unknown>) => {
              switch (part.type) {
                case "image_url":
                  return {
                    ...part,
                    image_url: { ...part.image_url as object, url: "" },
                  };
                case "file":
                  return {
                    ...part,
                    file: { ...part.file as object, file_data: "" },
                  };
                case "input_audio":
                  return {
                    ...part,
                    input_audio: { ...part.input_audio as object, data: "" },
                  };
                default:
                  return part;
              }
            }),
          }
          : {}),
      }),
    );
  // System instructions include the app's visual-answer catalog. Keep that
  // bounded independently so it cannot consume the conversation/tool budget.
  const system = maximumSystemCharacters > 0
    ? messages.filter((message) => message.role === "system")
    : [];
  if (
    system.length && JSON.stringify(system).length > maximumSystemCharacters
  ) {
    return false;
  }
  return JSON.stringify({
    messages: maximumSystemCharacters > 0
      ? messages.filter((message) => message.role !== "system")
      : messages,
    tools: request.tools,
    tool_choice: request.tool_choice,
    plugins: request.plugins,
    web_search_options: request.web_search_options,
  }).length <= maximumCharacters;
}
