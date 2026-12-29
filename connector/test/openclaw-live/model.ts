// SPDX-License-Identifier: MIT
/** Deterministic model responses; execution, authorization, history, media and
 * cancellation remain the pinned real Gateway's responsibility. */
export async function offlineModel(body: any): Promise<Record<string, unknown>> {
  const input = JSON.stringify(body.messages.at(-1)?.content);
  const reply = (content: string) => ({ role: "assistant", content });
  if (JSON.stringify(body.messages).includes("P8_CRON_OK")) return reply("P8_CRON_OK");
  const marker = /P8_(RECONNECT|HISTORY)_OK/.exec(input)?.[0];
  if (marker) return reply(marker);
  if (input.includes("numbered list from 1 to 20000")) {
    await Bun.sleep(3000);
    return reply("1\n2\n3");
  }
  const requested = /exact command: ([^\\]+)\\nDo not change/.exec(input)?.[1];
  if (body.messages.at(-1)?.role === "user" && body.tools?.some((t: any) => t.function?.name === "exec") && requested) return {
    role: "assistant", content: null,
    tool_calls: [{ index: 0, id: "live_exec", type: "function", function: { name: "exec", arguments: JSON.stringify({ command: requested, host: "gateway", ask: "always", awaitResults: true }) } }],
  };
  if (body.messages.at(-1)?.role === "tool") return reply("MEDIA:/home/node/workspace/proof.png");
  if (!body.tools?.length) return reply("Live test");
  throw Error("live_model_fixture_unmatched");
}
