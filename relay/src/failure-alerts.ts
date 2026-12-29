// SPDX-License-Identifier: MIT
import { clientEvents, clientErrorCodes, scheduledJobEvents, scheduledJobCodes } from "./failure-alert-registry";
import type { OpsAlertEnvironment } from "./mailbox/guest-alerts";

export interface FailureAlertEnvironment extends OpsAlertEnvironment {
  SUPABASE_URL: string;
  /** Narrow bearer secret accepted only by the failure-alert Edge Function. */
  FAILURE_ALERT_DISPATCH_SECRET?: string;
}
type Metric = {
  source: string; event: string; error_code: string;
  rows_hour: number; devices_hour: number; rows_day: number; devices_day: number;
  previous_rows: number; first_seen: string; versions: string[]; platforms: string[];
};
type Item = { id: number; kind: "opened" | "recovered" | "digest" | "evaluator_stale" | "summary"; payload: { keys: Metric[]; legacy_uncoded?: Metric | null; open_incidents?: Metric[]; open_incident_count?: number; unknown_delivery_count?: number; alert_count?: number } };
function log(outcome: "started" | "ok" | "failed" | "unknown" | "unconfigured", errorType = "none", stage = "dispatch", alertId?: number) {
  console.log(JSON.stringify({ event: `ops.failure_alert.${outcome}`, error_code: `failure_alert_${outcome}`, errorType, stage, alert_id: alertId }));
}
const clientEventPattern = /^[a-z]{2,16}\.[a-z][a-z0-9_]{0,63}\.(?:failed|timedOut|timed_out)$/;
const clientCodePattern = /^[a-z][a-z0-9_]{0,63}$/;
function unregisteredEvent(event: string, code: string): string {
  const safeEvent = clientEvents.has(event) || clientEventPattern.test(event) ? event : "unknown";
  return `unregistered:${safeEvent}/${clientCodePattern.test(code) ? code : "unknown"}`;
}
function specificUnregistered(event: string, code: string): boolean {
  if (!event.startsWith("unregistered:")) return false;
  return event === unregisteredEvent(event.slice(13).split("/")[0]!, code);
}
function metric(value: unknown): value is Metric {
  if (typeof value !== "object" || value === null) return false;
  const row = value as Record<string, unknown>;
  const count = (key: string) => Number.isSafeInteger(row[key]) && (row[key] as number) >= 0;
  const tokens = (key: string, pattern: RegExp, max: number) => Array.isArray(row[key]) && row[key].length <= max && row[key].every((v: unknown) => typeof v === "string" && pattern.test(v));
  if (row.source === "scheduled_job" &&
    (!scheduledJobEvents.has(String(row.event)) || !scheduledJobCodes.has(String(row.error_code)))) return false;
  return (row.source === "client" || row.source === "proxy" || row.source === "scheduled_job") && typeof row.event === "string" && ((row.source === "scheduled_job" && scheduledJobEvents.has(row.event)) || row.event === "legacy_uncoded" || specificUnregistered(row.event, String(row.error_code)) || clientEvents.has(row.event) || /^(?:unregistered|[a-z]{2,16}\.[a-z][a-z0-9_]{0,63}\.(?:failed|timedOut|timed_out))$/.test(row.event))
    && typeof row.error_code === "string" && /^[a-z][a-z0-9_]{0,70}$/.test(row.error_code)
    && ["rows_hour", "devices_hour", "rows_day", "devices_day", "previous_rows"].every(count)
    && typeof row.first_seen === "string" && row.first_seen.length <= 40 && Number.isFinite(Date.parse(row.first_seen))
    && tokens("versions", /^(?:unknown|[0-9]{1,4}\.[0-9]{1,4}\.[0-9]{1,4}(?:\+[0-9]{1,8})?)$/, 20)
    && tokens("platforms", /^(?:android|windows|linux|ios|macos|unknown)$/, 6);
}
function readItem(value: unknown): Item | null {
  if (value === null) return null;
  if (typeof value !== "object") throw new Error("invalid_alert");
  const row = value as Record<string, unknown>;
  const payload = row.payload as Item["payload"] | undefined;
  if (!Number.isSafeInteger(row.id) || (row.id as number) <= 0 || !["opened", "recovered", "digest", "evaluator_stale", "summary"].includes(String(row.kind))
    || !payload || !Array.isArray(payload.keys) || payload.keys.length > 10 || !payload.keys.every(metric)
    || (payload.open_incidents !== undefined && (!Array.isArray(payload.open_incidents) || payload.open_incidents.length > 50 || !payload.open_incidents.every(metric)))) throw new Error("invalid_alert");
  if (payload.legacy_uncoded !== undefined && payload.legacy_uncoded !== null
    && (row.kind !== "digest" || !metric(payload.legacy_uncoded) || payload.legacy_uncoded.source !== "client"
      || payload.legacy_uncoded.event !== "legacy_uncoded" || payload.legacy_uncoded.error_code !== "legacy_uncoded")) throw new Error("invalid_alert");
  if ([...payload.keys, ...(payload.open_incidents ?? [])].some(m => m.event === "legacy_uncoded" || m.error_code === "legacy_uncoded")) throw new Error("invalid_alert");
  if (payload.open_incident_count !== undefined && (!Number.isSafeInteger(payload.open_incident_count) || payload.open_incident_count < 0)) throw new Error("invalid_alert");
  if (payload.unknown_delivery_count !== undefined && (!Number.isSafeInteger(payload.unknown_delivery_count) || payload.unknown_delivery_count < 0)) throw new Error("invalid_alert");
  if (payload.alert_count !== undefined && (!Number.isSafeInteger(payload.alert_count) || payload.alert_count < 0)) throw new Error("invalid_alert");
  const project = (row: Metric): Metric => {
    const registered = row.source === "client"
      ? clientEvents.has(row.event) && clientErrorCodes.has(row.error_code)
      : row.source === "scheduled_job"
        ? scheduledJobEvents.has(row.event) && scheduledJobCodes.has(row.error_code)
      : /^proxy\.(?:chat|naming|admission|status|models|other)\.(?:failed|timedOut)$/.test(row.event)
        && /^(?:admission_invalid|admission_nonce_invalid|body_too_large|body_invalid|model_invalid|messages_invalid|tools_invalid|tool_choice_invalid|plugins_invalid|web_search_options_invalid|provider_preferences_invalid|input_limit|model_unavailable|upstream_invalid_request|upstream_timeout|upstream_failed|upstream_http_error|service_disabled|global_limit|stream_terminal|stream_incomplete|stream_timeout|stream_failed|http_[1-5][0-9]{2})_[0-5]xx$/.test(row.error_code);
    if (row.source === "client" && !registered) {
      return { ...row, event: specificUnregistered(row.event, row.error_code) ? row.event : unregisteredEvent(row.event, row.error_code),
        error_code: clientCodePattern.test(row.error_code) ? row.error_code : "unknown" };
    }
    return registered ? row : { ...row, event: "unregistered", error_code: "unregistered" };
  };
  return { ...(value as Item), payload: { ...payload, keys: payload.keys.map(project),
    ...(payload.open_incidents ? {open_incidents: payload.open_incidents.map(project)} : {}) } };
}
async function rpc(env: FailureAlertEnvironment, name: string, body: Record<string, unknown>): Promise<unknown> {
  const response = await fetch(new URL(`/functions/v1/failure-alert-dispatch/${name}`, env.SUPABASE_URL), {
    method: "POST", redirect: "manual", signal: AbortSignal.timeout(10000),
    headers: { authorization: `Bearer ${env.FAILURE_ALERT_DISPATCH_SECRET}`, "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  if (!response.ok) { await response.body?.cancel(); throw new Error("alert_rpc_failed"); }
  // Bound the trusted RPC response too, so a backend regression cannot exhaust
  // the Worker or cause arbitrary data to be forwarded into email.
  if (!response.body) throw new Error("alert_rpc_empty");
  const reader = response.body.getReader(), chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { value, done } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > 262144) { await reader.cancel(); throw new Error("alert_rpc_oversize"); }
    chunks.push(value);
  }
  const bytes = new Uint8Array(size); let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
  const text = new TextDecoder().decode(bytes);
  return text ? JSON.parse(text) : null;
}
function line(row: Metric): string {
  if (row.source === "scheduled_job") {
    return `${row.event} / ${row.error_code}: ${row.rows_hour > 0 ? "unhealthy" : "healthy"}; monitor installed ${new Date(row.first_seen).toLocaleString("hr-HR", { timeZone: "Europe/Zagreb", hour12: false })} (Zagreb time).`;
  }
  // Construct from an allowlist, never serialize the database payload wholesale.
  return `${row.event.startsWith("unregistered:") ? row.event : `${row.event} / ${row.error_code}`}: ${row.rows_day} rows, ${row.devices_day} devices (24h); ${row.rows_hour} rows, ${row.devices_hour} devices (1h); previous day ${row.previous_rows}, change ${row.rows_day - row.previous_rows >= 0 ? "+" : ""}${row.rows_day - row.previous_rows}; versions ${row.versions.join(", ") || "unknown"}; platforms ${row.platforms.join(", ") || "unknown"}; first seen ${new Date(row.first_seen).toLocaleString("hr-HR", { timeZone: "Europe/Zagreb", hour12: false })} (Zagreb time).`;
}
async function send(env: FailureAlertEnvironment, item: Item): Promise<void> {
  const text = [
    `UnboundChat failures: ${item.kind}`,
    ...(item.payload.alert_count !== undefined && (item.kind === "summary" || item.payload.alert_count > item.payload.keys.length)
      ? [`${item.payload.alert_count - (item.kind === "summary" ? 0 : item.payload.keys.length)} more alerts — see admin`] : []),
    ...item.payload.keys.map(line),
    ...(item.kind === "digest" && item.payload.legacy_uncoded
      ? [`legacy_uncoded: ${item.payload.legacy_uncoded.rows_day} rows, ${item.payload.legacy_uncoded.devices_day} devices (24h); versions ${item.payload.legacy_uncoded.versions.join(", ") || "unknown"}.`] : []),
    ...(item.payload.open_incidents ? [`Open incidents: ${item.payload.open_incident_count ?? item.payload.open_incidents.length} (up to 50 listed; dashboard has all).`, ...item.payload.open_incidents.map(line)] : []),
    ...(item.payload.unknown_delivery_count !== undefined ? [`Email attempts requiring review: ${item.payload.unknown_delivery_count}.`] : []),
    // Whoever runs this relay can add links to their own dashboard here,
    // for example to its crash and log pages.
  ].join("\n\n");
  // No timeout retry: SendEmail cannot cancel or deduplicate an ambiguous send.
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    await Promise.race([
      env.OPS_ALERT_EMAIL!.send({ from: { email: "alerts@unboundchat.net", name: "UnboundChat alerts" }, to: env.OPS_ALERT_TO!, subject: `UnboundChat failures: ${item.kind}`, text }),
      new Promise<never>((_resolve, reject) => { timer = setTimeout(() => reject(new Error("email_timeout")), 10000); }),
    ]);
  } finally { if (timer !== undefined) clearTimeout(timer); }
}

export async function deliverFailureAlerts(env: FailureAlertEnvironment): Promise<void> {
  if (!env.OPS_ALERT_EMAIL || !env.OPS_ALERT_TO?.trim() || new TextEncoder().encode(env.FAILURE_ALERT_DISPATCH_SECRET ?? "").byteLength < 32) {
    log("unconfigured", "ConfigurationError"); return;
  }
  log("started");
  let stage = "claim", unknownDelivery = false;
  try {
    // Bounded batch; backlog is durable and the next scheduled run continues it.
    for (let i = 0; i < 10; i++) {
      stage = "claim";
      const claimed = await rpc(env, "claim", {});
      stage = "validate";
      const item = readItem(claimed);
      if (item === null) break;
      let sent = false;
      stage = "send";
      try { await send(env, item); sent = true; }
      catch (error) { unknownDelivery = true; log("unknown", error instanceof TypeError ? "TypeError" : "Error", stage, item.id); }
      stage = "ack";
      await rpc(env, "finish", { id: item.id, sent });
      if (sent) log("ok", "none", "ack", item.id);
    }
    log(unknownDelivery ? "unknown" : "ok");
  } catch (error) {
    log("failed", error instanceof TypeError ? "TypeError" : "Error", stage);
    // Let Workers' cron failure signal report a failed pull/ack as well.
    throw new Error("failure_alert_dispatch_failed");
  }
}
