// SPDX-License-Identifier: MIT
import type { DeliveryStore } from '../core/store';
import type { PhoneRequestEvent } from '../mcp/transport';

/** Read only desktop requests. Ordinary phone paging marks work delivered, so
 * using that API here could consume another tool's request without showing it.
 */
export function desktopHelpRequests(core: DeliveryStore, binding: string, phone: string): PhoneRequestEvent[] {
  if (!/^[0-9a-f]{32}$/.test(phone)) throw Error('wrong_phone');
  if (!core.db.query("SELECT 1 FROM phone_mcp_tools WHERE binding_id=? AND name='desktop_request_help' AND enabled=1").get(binding)) return [];
  return core.db.query<{ event: string }, [string, string, number]>(`SELECT event FROM phone_requests
    WHERE binding_id=? AND phone_id=? AND tool='desktop_request_help'
    AND json_extract(event,'$.expires_at_ms')>?
    AND json_extract(receipt,'$.state') NOT IN ('succeeded','denied','cancelled','expired','outcome_unknown')
    ORDER BY sequence DESC LIMIT 50`).all(binding, phone, Date.now()).reverse().map(row => JSON.parse(row.event) as PhoneRequestEvent);
}
