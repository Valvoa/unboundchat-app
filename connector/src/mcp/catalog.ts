// SPDX-License-Identifier: MIT
export type Schema = {
  $schema?: string; $ref?: string; $defs?: Record<string, Schema>;
  type?: string | string[]; properties?: Record<string, Schema>; required?: string[];
  additionalProperties?: boolean; oneOf?: Schema[]; const?: unknown; enum?: unknown[];
  minimum?: number; maximum?: number; minLength?: number; maxLength?: number;
  pattern?: string; format?: string; items?: Schema; minItems?: number;
  maxItems?: number; uniqueItems?: boolean;
};
const object = (properties: Record<string, Schema>): Schema => ({ type: "object", properties,
  required: Object.keys(properties), additionalProperties: false });
const integer = (minimum: number, maximum?: number): Schema => ({ type: "integer", minimum,
  ...(maximum === undefined ? {} : { maximum }) });
const string = (maxLength: number, minLength?: number): Schema => ({ type: "string", maxLength,
  ...(minLength === undefined ? {} : { minLength }) });
const choices = (...values: string[]): Schema => ({ enum: values });
const array = (items: Schema, maxItems: number, minItems?: number, uniqueItems?: boolean): Schema => ({
  type: "array", items, maxItems, ...(minItems === undefined ? {} : { minItems }),
  ...(uniqueItems === undefined ? {} : { uniqueItems }),
});
const ID = string(200, 1), Text = string(256), Time = integer(0, Number.MAX_SAFE_INTEGER);
const Revision = integer(1), Cursor: Schema = { type: ["string", "null"], maxLength: 512 };
const Limit = integer(1, 50);
const common = {
  operation_id: { type: "string", pattern: "^[0-9a-f]{32}$" },
  phone_id: { type: "string", pattern: "^[0-9a-f]{32}$" },
  conversation_id: { type: ["string", "null"], format: "uuid" },
} satisfies Record<string, Schema>;
const eventBase = { title: Text, description: string(2000), location: Text, time_zone: string(64) };
const date: Schema = { type: "string", format: "date" };
const Event: Schema = { oneOf: [
  object({ ...eventBase, kind: { const: "timed" }, start_ms: Time, end_ms: Time }),
  object({ ...eventBase, kind: { const: "all_day" }, start_date: date, end_date_exclusive: date }),
] };
const Contact = object({ display_name: Text, phones: array(string(40), 5), emails: array(string(254), 5) });
const defs = {
  CalendarChange: { oneOf: [
    object({ action: { const: "create" }, calendar_id: ID, event: Event }),
    object({ action: { const: "update" }, event_id: ID, expected_revision: Revision, event: Event }),
    object({ action: { const: "delete" }, event_id: ID, expected_revision: Revision }),
  ] },
  ContactChange: { oneOf: [
    object({ action: { const: "create" }, contact: Contact }),
    object({ action: { const: "update" }, contact_id: ID, expected_revision: Revision, contact: Contact }),
    object({ action: { const: "delete" }, contact_id: ID, expected_revision: Revision }),
  ] },
} satisfies Record<string, Schema>;
export interface PhoneTool {
  name: string;
  description: string;
  inputSchema: Schema;
  annotations: { readOnlyHint: boolean; destructiveHint: boolean; idempotentHint: boolean; openWorldHint: boolean };
}
function tool(name: string, description: string, properties: Record<string, Schema>, readOnly = false, control = false): PhoneTool {
  const inputSchema = object(control ? properties : { ...common, ...properties });
  inputSchema.$schema = "https://json-schema.org/draft/2020-12/schema";
  if (name === "phone_calendar_apply") inputSchema.$defs = { CalendarChange: defs.CalendarChange };
  if (name === "phone_contacts_apply") inputSchema.$defs = { ContactChange: defs.ContactChange };
  return { name, description, inputSchema, annotations: { readOnlyHint: readOnly,
    destructiveHint: !readOnly, idempotentHint: true, openWorldHint: true } };
}
export const phoneTools: readonly PhoneTool[] = [
  tool("phone_capabilities", "List enabled phone tools and current availability. Phone grants are checked on the phone.", {}, true, true),
  tool("phone_request_status", "Read this binding's saved phone receipt.", { request_id: ID }, true, true),
  tool("phone_request_cancel", "Cancel a queued request; execution may already be too late to stop.", { request_id: ID }, false, true),
  tool("phone_location_get", "Ask the phone for its location at the requested precision and age.", { precision: choices("coarse", "fine"), max_age_s: integer(0, 300) }, true),
  tool("phone_geofence_set", "Ask the phone to monitor a place, after local approval.", { geofence_id: ID, lat_e7: integer(-900000000, 900000000), lon_e7: integer(-1800000000, 1800000000), radius_m: integer(100, 100000), transitions: array(choices("enter", "exit"), 2, 1, true), expires_at_ms: Time }),
  tool("phone_geofence_list", "List this binding's granted geofences.", {}, true),
  tool("phone_geofence_remove", "Remove a granted geofence at its expected revision.", { geofence_id: ID, expected_revision: Revision }),
  tool("phone_calendar_list", "List calendars granted by the phone.", {}, true),
  tool("phone_calendar_query", "Read a bounded page of granted calendar events.", { calendar_ids: array(ID, 10, 1, true), from_ms: Time, to_ms: Time, cursor: Cursor, limit: Limit }, true),
  tool("phone_calendar_apply", "Ask the phone to approve and apply an exact calendar change.", { change: { $ref: "#/$defs/CalendarChange" } }),
  tool("phone_contacts_search", "Search granted contact fields with bounded results.", { query: string(128, 2), cursor: Cursor, limit: Limit }, true),
  tool("phone_contacts_get", "Read a granted contact and its revision.", { contact_id: ID }, true),
  tool("phone_contacts_apply", "Ask the phone to approve and apply an exact contact change.", { change: { $ref: "#/$defs/ContactChange" } }),
  tool("phone_notifications_subscribe", "Request an expiring notification subscription for selected apps.", { packages: array(ID, 10, 1, true), include_body: { type: "boolean" }, expires_at_ms: Time }),
  tool("phone_notifications_list", "Read an allowed notification page.", { subscription_id: ID, cursor: Cursor, limit: Limit }, true),
  tool("phone_notifications_unsubscribe", "Stop this binding's notification subscription.", { subscription_id: ID }),
  tool("phone_events_poll", "Read a bounded page of geofence or listener events.", { subscription_id: ID, cursor: Cursor, limit: Limit }, true),
  tool("phone_camera_capture", "Ask the user to take and approve a photo. Returns an encrypted media reference.", { facing: choices("user", "world") }),
  tool("phone_photos_pick", "Ask the user to select photos. No whole-library access.", { max_items: integer(1, 10) }),
  tool("phone_files_pick", "Ask the user for scoped file handles through the system picker.", { mode: choices("open", "save", "tree"), mime_types: array(ID, 10, 1), max_items: integer(1, 10) }),
  tool("phone_files_list", "List entries under a granted root handle.", { root_handle: ID, cursor: Cursor, limit: Limit }, true),
  tool("phone_files_read", "Read at most 64 KiB from a granted file revision.", { handle: ID, expected_revision: Revision, offset_bytes: Time, max_bytes: integer(1, 65536) }, true),
  tool("phone_files_write", "Ask the phone to approve a UTF-8 text overwrite, at most 32 KiB.", { handle: ID, expected_revision: Revision, text: string(32768) }),
  tool("phone_files_delete", "Ask the phone for biometric approval to delete a granted file revision.", { handle: ID, expected_revision: Revision }),
  tool("desktop_request_help", "Ask the user for desktop help. This grants no viewing or control rights.", { desktop_id: ID, reason: choices("login", "captcha", "two_factor", "other"), expires_at_ms: Time }),
];
export const phoneTool = (name: string) => phoneTools.find(tool => tool.name === name);
