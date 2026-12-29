// SPDX-License-Identifier: MIT
import { expect, test } from "bun:test";
import { phoneTools, phoneTool } from "../../src/mcp/catalog";
import { validArguments } from "../../src/mcp/validation";

const now = 1700000000000;
const common = { operation_id: "1".repeat(32), phone_id: "2".repeat(32), conversation_id: null };
const page = { cursor: null, limit: 10 };
const timed = { title: "test", description: "", location: "", time_zone: "Europe/Zagreb", kind: "timed", start_ms: now, end_ms: now + 1000 };
const contact = { display_name: "test", phones: ["123"], emails: ["a@example.test"] };
const examples: Record<string, Record<string, unknown>> = {
  phone_capabilities: {}, phone_request_status: { request_id: "receipt" }, phone_request_cancel: { request_id: "receipt" },
  phone_location_get: { ...common, precision: "coarse", max_age_s: 0 },
  phone_geofence_set: { ...common, geofence_id: "home", lat_e7: 0, lon_e7: 0, radius_m: 100, transitions: ["enter", "exit"], expires_at_ms: now + 86400000 },
  phone_geofence_list: common,
  phone_geofence_remove: { ...common, geofence_id: "home", expected_revision: 1 },
  phone_calendar_list: common,
  phone_calendar_query: { ...common, ...page, calendar_ids: ["primary"], from_ms: now, to_ms: now + 1000 },
  phone_calendar_apply: { ...common, change: { action: "create", calendar_id: "primary", event: timed } },
  phone_contacts_search: { ...common, ...page, query: "ab" },
  phone_contacts_get: { ...common, contact_id: "contact" },
  phone_contacts_apply: { ...common, change: { action: "create", contact } },
  phone_notifications_subscribe: { ...common, packages: ["test.package"], include_body: false, expires_at_ms: now + 86400000 },
  phone_notifications_list: { ...common, ...page, subscription_id: "subscription" },
  phone_notifications_unsubscribe: { ...common, subscription_id: "subscription" },
  phone_events_poll: { ...common, ...page, subscription_id: "subscription" },
  phone_camera_capture: { ...common, facing: "world" },
  phone_photos_pick: { ...common, max_items: 10 },
  phone_files_pick: { ...common, mode: "open", mime_types: ["text/plain"], max_items: 10 },
  phone_files_list: { ...common, ...page, root_handle: "root" },
  phone_files_read: { ...common, handle: "file", expected_revision: 1, offset_bytes: 0, max_bytes: 65536 },
  phone_files_write: { ...common, handle: "file", expected_revision: 1, text: "text" },
  phone_files_delete: { ...common, handle: "file", expected_revision: 1 },
  desktop_request_help: { ...common, desktop_id: "desktop", reason: "login", expires_at_ms: now + 600000 },
};
test("all 25 catalog entries have closed 2020-12 inputs and reject missing/extra fields", () => {
  expect(phoneTools).toHaveLength(25);
  for (const tool of phoneTools) {
    const input = examples[tool.name]!;
    expect(tool.inputSchema.$schema).toBe("https://json-schema.org/draft/2020-12/schema");
    expect(tool.inputSchema.additionalProperties).toBe(false);
    expect(validArguments(tool, input, now)).toBe(true);
    expect(validArguments(tool, { ...input, extra: true }, now)).toBe(false);
    for (const key of Object.keys(input)) {
      const incomplete = { ...input }; delete incomplete[key];
      expect(validArguments(tool, incomplete, now)).toBe(false);
    }
  }
});
function valid(name: string, extra: Record<string, unknown>) {
  return validArguments(phoneTool(name)!, { ...examples[name], ...extra }, now);
}
test("calendar and contact changes are exact unions; time ranges, dates and zones are checked", () => {
  for (const [tool, target, data] of [["phone_calendar_apply", "event", timed], ["phone_contacts_apply", "contact", contact]] as const) {
    expect(valid(tool, { change: { action: "update", [`${target}_id`]: "id", expected_revision: 1, [target]: data } })).toBe(true);
    expect(valid(tool, { change: { action: "delete", [`${target}_id`]: "id", expected_revision: 1 } })).toBe(true);
    expect(valid(tool, { change: { action: "delete", [`${target}_id`]: "id", expected_revision: 1, [target]: data } })).toBe(false);
  }
  const event = (value: unknown) => valid("phone_calendar_apply", { change: { action: "create", calendar_id: "id", event: value } });
  expect(event({ ...timed, end_ms: now - 1 })).toBe(false);
  expect(event({ ...timed, time_zone: "MadeUp/Zone" })).toBe(false);
  const { start_ms, end_ms, ...allDayBase } = timed;
  const allDay = { ...allDayBase, kind: "all_day", start_date: "2026-10-20", end_date_exclusive: "2026-10-21" };
  expect(event(allDay)).toBe(true);
  expect(event({ ...allDay, start_date: "2026-02-30" })).toBe(false);
  expect(event({ ...allDay, start_ms })).toBe(false);
  expect(valid("phone_calendar_query", { to_ms: now })).toBe(false);
});
test("bounds reject excess UTF-8 bytes, overlong grants, duplicate filters and invalid numbers", () => {
  expect(valid("phone_files_write", { text: "x".repeat(32768) })).toBe(true);
  expect(valid("phone_files_write", { text: "é".repeat(16385) })).toBe(false);
  expect(valid("phone_files_read", { max_bytes: 65537 })).toBe(false);
  expect(valid("phone_files_read", { offset_bytes: Number.MAX_SAFE_INTEGER + 1 })).toBe(false);
  expect(valid("phone_geofence_set", { lat_e7: 900000001 })).toBe(false);
  expect(valid("phone_geofence_set", { transitions: ["enter", "enter"] })).toBe(false);
  expect(valid("phone_notifications_subscribe", { packages: ["a", "a"] })).toBe(false);
  expect(valid("phone_notifications_subscribe", { expires_at_ms: now + 86400001 })).toBe(false);
  expect(valid("phone_contacts_search", { query: "a" })).toBe(false);
  expect(valid("phone_contacts_search", { limit: 51 })).toBe(false);
  expect(valid("phone_location_get", { precision: "invented" })).toBe(false);
});
