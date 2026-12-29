// SPDX-License-Identifier: MIT
import { isConversationAction, isV3Contract } from "../../../relay/src/conversation-protocol";
/** E2E rev 2 changes only the two media identities, not the action shape. */
export function isSecureAction(value: any): boolean {
  if (value?.type === "answer_prompt" && Object.hasOwn(value, "answerText")) {
    const { answerText, ...base } = value;
    return typeof answerText === "string" && answerText.length > 0 && answerText.length <= 16384 &&
      [...answerText].every(c => c.codePointAt(0)! < 0xd800 || c.codePointAt(0)! > 0xdfff) && isConversationAction(base);
  }
  if (value?.type !== "send_media") return isConversationAction(value);
  if (!/^[0-9a-f]{32}$/.test(value.mediaId) || !/^[0-9a-f]{32}$/.test(value.mediaActionId)) return false;
  return isConversationAction({ ...value, mediaId: "00000000-0000-4000-8000-000000000001", mediaActionId: "00000000-0000-4000-8000-000000000002" });
}

/** Normalize only a validation copy. The core verifies the original file ID,
 * event, digest and recipient in its ordinary atomic acknowledgement. */
export function isSecureAck(value: any): boolean {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  if (value.mediaDispositions === undefined) return isV3Contract("AckRequest", value);
  if (!Array.isArray(value.mediaDispositions) || !value.mediaDispositions.every((entry: any) => entry && typeof entry === "object" && !Array.isArray(entry) && typeof entry.mediaId === "string" && /^[0-9a-f]{32}$/.test(entry.mediaId))) return false;
  return isV3Contract("AckRequest", { ...value, mediaDispositions: value.mediaDispositions.map((entry: any) => ({ ...entry, mediaId: "00000000-0000-4000-8000-000000000001" })) });
}
