// SPDX-License-Identifier: MIT
import type { AbuseRouteFamily } from "./crypto";

declare global { interface Env { RELAY_FALLBACK_PROXY_IPS?: string; } }

/** TLS passthrough collapses clients onto the proxy's address. Keep a bounded
 * fleet budget there; account/gateway limits still apply after authentication.
 * Never trust forwarded headers or allow a proxy to lift service/operator caps.
 */
export function fallbackProxyPreAuthLimit(
  env: Env, scope: AbuseRouteFamily, subject: string | null, limit: number,
): number {
  if (subject === null || !["app_auth", "gateway_auth", "enroll"].includes(scope)) return limit;
  const proxies = (env.RELAY_FALLBACK_PROXY_IPS ?? "").split(",").map((ip) => ip.trim()).filter(Boolean);
  return proxies.includes(subject) ? limit * 100 : limit;
}
