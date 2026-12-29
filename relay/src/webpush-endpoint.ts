// SPDX-License-Identifier: MIT
import { isIP } from "node:net";
import { resolve4, resolve6 } from "node:dns/promises";
import { decodeBase64url } from "./webpush-crypto";

interface WebPushTarget { endpoint: string; p256dh: string; auth: string }
/** Reject non-global literals, including mapped/encoded IPv4 and special-use IPv6. */
export function publicPushAddress(address: string): boolean {
  if (isIP(address) === 4) {
    const [a = 0, b = 0, c = 0] = address.split(".").map(Number);
    return a !== 0 && a !== 10 && a !== 127 && a < 224 &&
      !(a === 100 && b >= 64 && b <= 127) && !(a === 169 && b === 254) &&
      !(a === 172 && b >= 16 && b <= 31) && !(a === 192 && (b === 168 || b === 0 || b === 2)) &&
      !(a === 198 && (b === 18 || b === 19 || b === 51 && c === 100)) &&
      !(a === 203 && b === 0 && c === 113);
  }
  if (isIP(address) !== 6) return false;
  const normalized = new URL(`https://[${address}]/`).hostname.slice(1, -1).toLowerCase();
  // Only global unicast; excludes mapped IPv4, ULA, NAT64, link/site local,
  // loopback, multicast, discard, documentation, Teredo and 6to4 relays.
  const first = parseInt(normalized.split(":")[0]!, 16);
  const second = parseInt(normalized.split(":")[1] || "0", 16);
  const special2001 = first === 0x2001 && (second <= 0x01ff || second === 0x0db8);
  return first >= 0x2000 && first <= 0x3fff && !special2001 &&
    !normalized.startsWith("2002:") && !normalized.startsWith("3fff:");
}
export function validatePushEndpoint(value: unknown): URL {
  if (typeof value !== "string" || value.length === 0 || value.length > 4096 ||
      /[\s\\\x00-\x1f\x7f]/.test(value)) throw new Error("invalid_push_endpoint");
  let url: URL;
  try { url = new URL(value); } catch (error) { throw new Error("invalid_push_endpoint", { cause: error }); }
  const authority = /^[a-z]+:\/\/([^/?#]*)/i.exec(value)?.[1] ?? "";
  if (authority.includes("@") || url.href.length > 4096) throw new Error("invalid_push_endpoint");
  const host = url.hostname.replace(/^\[|\]$/g, "").toLowerCase();
  if (url.protocol !== "https:" || url.username || url.password || url.hash || url.port && url.port !== "443" ||
      !host || host.endsWith(".") || /(^|\.)(localhost|local|internal|home|lan|test|invalid|example)$/.test(host) ||
      host === "metadata.google.internal" || (isIP(host) ? !publicPushAddress(host) : !host.includes("."))) {
    throw new Error("invalid_push_endpoint");
  }
  return url;
}
export function parseWebPushTarget(value: string): WebPushTarget {
  if (value.length > 8192) throw new Error("invalid_push_token");
  const raw: unknown = JSON.parse(value);
  if (!raw || typeof raw !== "object" || Array.isArray(raw) || Object.keys(raw).sort().join(",") !== "auth,endpoint,p256dh") throw new Error("invalid_push_token");
  const target = raw as WebPushTarget;
  if (typeof target.p256dh !== "string" || typeof target.auth !== "string") throw new Error("invalid_push_token");
  validatePushEndpoint(target.endpoint);
  if (decodeBase64url(target.p256dh, 65)[0] !== 4) throw new Error("invalid_push_token");
  decodeBase64url(target.auth, 16);
  return target;
}
export type PushAddressResolver = (hostname: string) => Promise<string[]>;
export const resolvePushAddresses: PushAddressResolver = async hostname => {
  if (isIP(hostname)) return [hostname];
  const results = await Promise.allSettled([resolve4(hostname), resolve6(hostname)]);
  const addresses: string[] = [];
  for (const result of results) {
    if (result.status === "fulfilled") addresses.push(...result.value);
    else if (!["ENODATA", "ENOTFOUND"].includes(String(Reflect.get(result.reason, "code")))) throw result.reason;
  }
  if (!addresses.length || addresses.length > 32 || addresses.some(ip => !publicPushAddress(ip))) throw new Error("push_dns_refused");
  return addresses;
};
