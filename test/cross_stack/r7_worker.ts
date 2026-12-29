// SPDX-License-Identifier: MIT
// Observe the existing loopback fixture without changing product routing,
// bytes, decisions, clocks or retry behavior.
import hosted from '../../relay/test/cross-stack/hosted-worker';
export { GatewayRelay, GatewayDirectory, AbuseGuard, RelayAccount } from '../../relay/test/cross-stack/hosted-worker';

type Observation = { path: string; status: number; durationMs: number; records?: number; errorCode?: string; observationError?: string };
const observations: Observation[] = [];
let ordinal = 0;
const operations: Record<string, string> = {
  '/e2e/v7/add-auto/availability': 'availability',
  '/e2e/v7/add-auto/fetch': 'fetch',
  '/e2e/v7/add-auto/ticket/wait': 'ticket_wait',
  '/e2e/v7/add-auto/ticket/terminal': 'ticket_terminal',
  '/e2e/v7/add-auto/status': 'status',
  '/e2e/v7/add-auto/evidence': 'evidence',
};
export default {
  async fetch(request: Request, env: Env & { HARNESS_INSTANCE: string }): Promise<Response> {
    const path = new URL(request.url).pathname;
    if (path === '/__harness/r7-trace') return Response.json({ observations });
    const started = performance.now(), operation = operations[path], id = ++ordinal;
    if (operation) console.log(JSON.stringify({ code: 'r7_trace.http', operation, ordinal: id, phase: 'started' }));
    const response = await hosted.fetch(request, env);
    const durationMs = Math.max(0, Math.round(performance.now() - started));
    if (operation) console.log(JSON.stringify({ code: 'r7_trace.http', operation, ordinal: id,
      phase: 'returned', duration: durationMs, count: response.status }));
    if (path.startsWith('/e2e/v7/add-auto/') && response.status !== 101) {
      const observation: Observation = { path: path.slice('/e2e/v7/add-auto/'.length),
        status: response.status, durationMs };
      try {
      const body = await response.clone().json() as { records?: unknown[]; error?: string };
      if (Array.isArray(body.records)) observation.records = body.records.length;
      if (typeof body.error === 'string' && /^[a-z][a-z0-9_]{0,63}$/.test(body.error)) observation.errorCode = body.error;
      } catch (error) { observation.observationError = 'response_not_json'; }
      observations.push(observation);
      if (observations.length > 256) observations.shift();
    }
    return response;
  },
};
