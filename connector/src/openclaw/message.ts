// SPDX-License-Identifier: MIT
import { check, object, OpenClawError, text } from "./protocol";

/** Pinned 2026.10.5 display blocks. Never show model reasoning or tool inputs. */
export function displayBlocks(message: unknown): Record<string, unknown>[] {
  if (!object(message)) return [];
  const content = Array.isArray(message.openclawDisplayContent) ? message.openclawDisplayContent : message.content;
  return Array.isArray(content) ? content.filter(object) : [];
}
export function displayText(message: unknown): string {
  if (typeof message === "string") return message;
  if (!object(message)) return "";
  if (!Array.isArray(message.openclawDisplayContent) && typeof message.content === "string") return message.content;
  return displayBlocks(message).filter(b => b.type === "text" && typeof b.text === "string").map(b => b.text).join("");
}
export const isMediaBlock = (block: Record<string, unknown>) => ["image", "input_image", "audio", "video", "attachment"].includes(String(block.type));

export function inlineBytes(data: unknown): Uint8Array {
  check(typeof data === "string" && data.length <= 28 * 1024 * 1024 && /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(data), "openclaw_invalid_artifact");
  const bytes = Buffer.from(data, "base64");
  check(bytes.length > 0 && bytes.length <= 20 * 1024 * 1024, "openclaw_attachment_too_large");
  return bytes;
}

/** A ticket is private data. URL errors must never include its value. */
export function mediaUrl(value: unknown, gatewayUrl: string): string {
  check(text(value), "openclaw_unsafe_artifact_url");
  const gateway = new URL(gatewayUrl);
  gateway.protocol = gateway.protocol === "wss:" ? "https:" : "http:";
  const prefix = gateway.pathname.replace(/\/$/, "");
  let url: URL;
  try {
    if (value.startsWith("/")) {
      check(value.startsWith("/api/") && !value.includes("\\"), "openclaw_unsafe_artifact_url");
      url = new URL(`${gateway.origin}${prefix}${value}`);
      check(url.pathname.startsWith(`${prefix}/api/`), "openclaw_unsafe_artifact_url");
    } else url = new URL(value);
  } catch (error) { throw new OpenClawError("openclaw_unsafe_artifact_url"); }
  check(!url.username && !url.password && !url.hash && (url.protocol === "https:" || gateway.protocol === "http:" && url.origin === gateway.origin), "openclaw_unsafe_artifact_url");
  return url.href;
}
