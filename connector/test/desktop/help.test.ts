// SPDX-License-Identifier: MIT
import { expect, test } from 'bun:test';
import { DesktopHelpTransport } from '../../src/desktop/help';
import type { PhoneRequestEvent } from '../../src/mcp/transport';
test('desktop help uses encrypted request port and attention-only wake hint', () => {
  const hints: unknown[] = [], confidential: PhoneRequestEvent[] = [], other: PhoneRequestEvent[] = [];
  const transport = new DesktopHelpTransport({ publish: (event, hint) => { confidential.push(event); hints.push(hint); } }, { attachPhone() {}, publishPhone: event => { other.push(event); } });
  const event: PhoneRequestEvent = { type: 'phone_request', version: 1, sequence: 1, binding_id: 'gw-test', request_id: 'opaque', idempotency_key: 'operation', payload_hash: '00'.repeat(32), tool: 'desktop_request_help', phone_id: '11'.repeat(16), conversation_id: null, context_verified: false, arguments: { desktop_id: 'private-desktop', reason: 'two_factor', expires_at_ms: 1800000600000 }, created_at_ms: 1800000000000, expires_at_ms: 1800000600000, execution_budget_ms: 30000 };
  transport.publishPhone(event);
  expect(confidential).toEqual([event]); expect(hints).toEqual([{ notify_class: 'attention' }]); expect(other).toHaveLength(0);
  transport.publishPhone({ ...event, tool: 'phone_capabilities' }); expect(other).toHaveLength(1);
});
