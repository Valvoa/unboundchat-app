// SPDX-License-Identifier: MIT
// Pure §2.2 policy. The caller owns canonical/size-bounded HTTP decoding,
// protected mode persistence, retry scheduling and content-free diagnostics.
import { checkHttpBody } from './trusted-add-auto-adapter';
import { parseCode } from './trusted-add-code';
import { openRecord, type Body } from './trusted-add-auto';

export type DiscoveryResponse = { stage: 'availability' | 'fetch'; status: number; body: Body };
export type DiscoveryObservation = {
  kind: 'available' | 'ticket' | 'empty' | 'unsupported' | 'invalid_records' |
    'malformed' | 'refused' | 'transport_failure' | 'timeout' | 'conflict';
  code: string | null;
  ticket?: Body;
};

// Route-specific status validation: bare status 404 and generic unavailable
// from another operation are not evidence of an empty locator bucket.
const statuses: Record<string, number[]> = {
  not_found: [404], unavailable: [404], invalid_shape: [400], invalid_encoding: [400],
  unsupported_version: [400], clock_skew: [400], pair_expired: [400], forbidden: [403],
  unauthenticated: [401], idempotency_conflict: [409], pair_used: [409], locator_capacity: [409],
  request_in_flight: [409], quota_exceeded: [429], limit_exceeded: [400, 413],
  unknown_operation: [400], unsupported_operation: [400], temporarily_unavailable: [503],
  rate_limited: [429], invalid_envelope: [400],
};

export async function observeDiscovery(response: DiscoveryResponse, code: string, origin: string, now: number): Promise<DiscoveryObservation> {
  const parsed = await parseCode(code); // Syntax/checksum failure is local, before discovery.
  const malformed = { kind: 'malformed', code: 'invalid_shape' } as const;
  if (!['availability', 'fetch'].includes(response.stage)) return malformed;
  const { status, body, stage } = response;
  // Validate the entire response before inspecting candidates. An empty success
  // array or one malformed sibling cannot be filtered into an empty bucket.
  try {
    checkHttpBody(status === 200 ? stage === 'fetch' ? 'records' : 'availability' : 'error', body);
  } catch (error) {
    return { kind: 'malformed', code: error instanceof Error && error.message === 'limit_exceeded' ? 'limit_exceeded' : 'invalid_shape' };
  }
  if (status !== 200) {
    if (!statuses[body.error]?.includes(status)) return malformed;
    if (body.error === 'not_found' || ['unknown_operation', 'unsupported_operation'].includes(body.error)) {
      return { kind: 'unsupported', code: body.error };
    }
    if (stage === 'fetch' && body.error === 'unavailable') return { kind: 'empty', code: 'unavailable' };
    return { kind: 'refused', code: body.error };
  }
  if (stage === 'availability') return { kind: 'available', code: null };
  const tickets: Body[] = [];
  const ids = new Set<string>();
  for (const record of body.records) {
    if (ids.has(record.header.record_id)) return malformed;
    ids.add(record.header.record_id);
    // Scope mismatch is a candidate failure, never an empty response.
    if (record.header.locator !== parsed.locator) continue;
    try { tickets.push(await openRecord(code, record, origin, now)); }
    catch (error) {
      // Propagate the candidate failure as one fixed aggregate observation;
      // the owning adapter reports it without crypto exception prose or bytes.
      continue;
    }
  }
  if (tickets.length > 1) return { kind: 'conflict', code: 'protocol_conflict' };
  if (!tickets.length) return { kind: 'invalid_records', code: 'unavailable' };
  return { kind: 'ticket', code: null, ticket: tickets[0] };
}

export function discoveryAction(selected: 6 | 7 | null, observation: DiscoveryObservation, now: number, deadline: number) {
  if (![null, 6, 7].includes(selected) || !Number.isSafeInteger(now) || !Number.isSafeInteger(deadline) ||
    Object.is(now, -0) || Object.is(deadline, -0) || now < 0 || deadline < 0) throw Error('invalid_shape');
  // selected is read from the protected per-code journal, including after
  // restart and again at the fallback callback's serialized admission point.
  if (selected !== null) return { action: selected === 7 ? 'resume_r7' : 'resume_r6', code: 'upgrade_required' };
  if (now >= deadline) return { action: 'fail', code: 'pair_expired' };
  if (observation.kind === 'empty' || observation.kind === 'unsupported') return { action: 'may_discover_r6', code: observation.code };
  if (observation.kind === 'available' || observation.kind === 'ticket') return { action: 'continue_r7', code: null };
  if (observation.kind === 'conflict') return { action: 'fail', code: 'protocol_conflict' };
  // This reference chooses the permitted bounded retry. The owning caller may
  // instead fail/stop; scheduling never resets the original deadline or quotas.
  return { action: 'retry_r7', code: observation.code };
}
