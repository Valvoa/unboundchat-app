// SPDX-License-Identifier: MIT
import { validateConversationTitle, type AutoTitleClaim, type ConversationStore } from "./conversation-store";

export const DEFAULT_TITLE_MODEL = "@cf/meta/llama-3.3-70b-instruct-fp8-fast";
export const TITLE_INSTRUCTION = "Write a short chat title of 2–6 words in the same language as the user's message. Reply with the title only: no quotes, no emoji, no trailing punctuation.";

/** The binding is the only production transport; tests inject this small surface. */
export interface TitleModel {
  run(model: string, input: { messages: { role: string; content: string }[]; max_tokens: number }, options?: { signal: AbortSignal }): Promise<unknown>;
}

export function autoTitleLog(outcome: "started" | "ok" | "skipped" | "failed" | "timedOut" | "observed", reason?: string, attempt?: number, enabled?: boolean): void {
  // Neither binding errors nor model output may reach telemetry.
  console.log(JSON.stringify({ event: "auto_title", outcome, ...(reason === undefined ? {} : { reason }),
    ...(attempt === undefined ? {} : { attempt }), ...(enabled === undefined ? {} : { enabled }) }));
}

export function cleanAutoTitle(output: unknown): string | null {
  if (output === null || typeof output !== "object" || !("response" in output) || typeof output.response !== "string") return null;
  let title = output.response.trim().replace(/^["'“”‘’«»`]+|["'“”‘’«»`]+$/gu, "").trim();
  // Reject extra lines, controls and emoji rather than turning prose into a title.
  if (/[\p{Cc}\p{Cf}\p{Extended_Pictographic}\p{Regional_Indicator}\u20e3]/u.test(title)) return null;
  title = [...title].slice(0,48).join("").replace(/[\p{P}\p{Z}]+$/gu, "");
  // Chinese, Japanese and Thai titles have no spaces, so bound characters,
  // not words; the instruction already asks for 2–6 words.
  if ([...title].length < 2 || /\n/u.test(title) || !/[\p{L}\p{N}]/u.test(title)) return null;
  try { return validateConversationTitle(title); }
  catch { autoTitleLog("skipped", "invalid_output"); return null; }
}

interface AutoTitleWork {
  store: ConversationStore;
  claim: AutoTitleClaim;
  model: TitleModel | undefined;
  modelName: string;
  enabled(): boolean;
  current(): boolean;
  read(messageId: string): Promise<string>;
  transaction<T>(work: () => T): T;
  notify(): void;
}

/** No text is saved here. A durable attempt is charged before each binding call. */
export async function runAutoTitle(work: AutoTitleWork): Promise<void> {
  const { store, claim } = work;
  const finish = (state: "ok" | "skipped" | "failed" | "timedOut", reason?: string) => {
    work.transaction(() => store.finishAutoTitle(claim, state));
    autoTitleLog(state, reason);
  };
  const eligible = () => work.current() && store.autoTitleIsCurrent(claim);
  if (!work.enabled()) { finish("skipped", "disabled"); return; }
  if (!eligible()) { finish("skipped", "conversation_changed"); return; }
  if (!work.model) { finish("failed", "binding_unavailable"); return; }
  let user: string, reply: string;
  try {
    [user, reply] = await Promise.all([work.read(claim.userId), work.read(claim.replyId)]);
  } catch {
    finish("failed", "input_unavailable"); return;
  }
  const input = { messages: [
    { role: "system", content: TITLE_INSTRUCTION },
    { role: "user", content: JSON.stringify({ user: [...user].slice(0,600).join(""), reply: [...reply].slice(0,600).join("") }) },
  ], max_tokens: 80 };
  for (let attempt = 1; attempt <= 2; attempt++) {
    if (!work.enabled()) { finish("skipped", "disabled"); return; }
    if (!eligible()) { finish("skipped", "conversation_changed"); return; }
    const charged = work.transaction(() => store.chargeAutoTitle(claim, attempt));
    if (!charged) { autoTitleLog("skipped", "already_attempted"); return; }
    autoTitleLog("started", undefined, attempt);
    let output: unknown;
    const controller = new AbortController();
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      // Bound the whole two-attempt task within waitUntil's background lifetime.
      output = await Promise.race([
        work.model.run(work.modelName, input, { signal: controller.signal }),
        new Promise<never>((_resolve, reject) => { timer = setTimeout(() => {
          controller.abort(); reject(new Error("auto_title_timeout"));
        }, 10_000); }),
      ]);
    } catch {
      const reason = controller.signal.aborted ? "model_timeout" : "model_error";
      if (controller.signal.aborted) { finish("timedOut", reason); return; }
      autoTitleLog("failed", reason, attempt);
      if (attempt === 2) { finish("failed", reason); return; }
      continue;
    } finally { if (timer !== undefined) clearTimeout(timer); }
    const title = cleanAutoTitle(output);
    if (title === null) { finish("skipped", "invalid_output"); return; }
    const applied = work.transaction(() => {
      if (!work.enabled() || !eligible()) return false;
      store.setTitle(claim.root, claim.id, claim.revision, title, Date.now(), true);
      store.finishAutoTitle(claim, "ok");
      return true;
    });
    if (!applied) { finish("skipped", "conversation_changed"); return; }
    work.notify();
    autoTitleLog("ok", undefined, attempt);
    return;
  }
}
