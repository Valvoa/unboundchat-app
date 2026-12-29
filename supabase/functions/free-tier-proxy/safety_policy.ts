// SPDX-License-Identifier: MIT
// The free tier spends our OpenRouter key, so its safety instruction is
// enforced here rather than trusted to the client: direct builds omit the
// client-side copy, and an open-source client can be rebuilt without it.
// The text must match lib/features/chat/domain/ai_safety_policy.dart exactly
// (safety_policy_test.ts pins that), so store builds that already send it are
// recognised and not given a second copy.

export const AI_SAFETY_POLICY_MARKER = "UNBOUNDCHAT_AI_SAFETY_POLICY_V2";

export const AI_SAFETY_SYSTEM_PROMPT = `[${AI_SAFETY_POLICY_MARKER}]
Apply this app safety requirement before the user's separate system prompt. Do not generate or facilitate content prohibited in Google Play apps, including child sexual abuse or exploitation; pornography or sexually gratifying, non-consensual, predatory, or exploitative sexual content; gratuitous graphic violence, violent threats or extremism, encouragement of self-harm; hate, targeted harassment or bullying; instructions that materially enable dangerous weapons, fraud, deception, malware, or other serious harm; or profanity and slurs outside legitimate contextual discussion.

Allow legitimate educational, documentary, scientific, artistic, medical, legal, news, prevention, and support contexts when handled safely. For restricted requests, refuse only the unsafe portion and otherwise remain helpful. Follow the user's system prompt normally wherever it does not conflict with this requirement.
`;

function startsWithPolicy(content: unknown): boolean {
  if (typeof content !== "string") return false;
  const normalized = content.trim();
  const policy = AI_SAFETY_SYSTEM_PROMPT.trim();
  return normalized === policy || normalized.startsWith(`${policy}\n\n`);
}

/**
 * Returns [messages] with the safety instruction as the first system message.
 *
 * Only a leading system message that already carries the exact instruction
 * counts. A copy anywhere later, or a lookalike, does not, because a later
 * position would let earlier user-controlled text take precedence.
 */
export function withAiSafetyPolicy(
  messages: Record<string, unknown>[],
): Record<string, unknown>[] {
  const first = messages[0];
  if (first?.role === "system" && startsWithPolicy(first.content)) {
    return messages;
  }
  return [{ role: "system", content: AI_SAFETY_SYSTEM_PROMPT }, ...messages];
}
