// SPDX-License-Identifier: MIT
import type { Schema, PhoneTool } from "./catalog";
import { record } from "../shared/errors";

/** Validates the closed 2020-12 vocabulary used by this catalog, without a new dependency. */
export function matches(schema: Schema, value: unknown, root = schema): boolean {
  if (schema.$ref) {
    const target = root.$defs?.[schema.$ref.slice("#/$defs/".length)];
    return !!target && matches(target, value, root);
  }
  if (schema.oneOf && schema.oneOf.filter(branch => matches(branch, value, root)).length !== 1) return false;
  if (Object.hasOwn(schema, "const") && value !== schema.const) return false;
  if (schema.enum && !schema.enum.includes(value)) return false;
  if (schema.type) {
    const types = Array.isArray(schema.type) ? schema.type : [schema.type];
    if (!types.some(type => type === "null" ? value === null : type === "object" ? record(value) :
      type === "array" ? Array.isArray(value) : type === "integer" ? Number.isSafeInteger(value) : typeof value === type)) return false;
  }
  if (typeof value === "string") {
    const length = [...value].length;
    if (schema.minLength !== undefined && length < schema.minLength || schema.maxLength !== undefined && length > schema.maxLength) return false;
    if (schema.pattern && !new RegExp(schema.pattern).test(value)) return false;
    if (schema.format === "uuid" && !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(value)) return false;
    if (schema.format === "date" && (!/^\d{4}-\d{2}-\d{2}$/.test(value) || !Number.isFinite(Date.parse(value)) || new Date(value).toISOString().slice(0, 10) !== value)) return false;
  }
  if (typeof value === "number" && (!Number.isFinite(value) || schema.minimum !== undefined && value < schema.minimum || schema.maximum !== undefined && value > schema.maximum)) return false;
  if (Array.isArray(value)) {
    if (schema.minItems !== undefined && value.length < schema.minItems || schema.maxItems !== undefined && value.length > schema.maxItems) return false;
    if (schema.uniqueItems && new Set(value.map(item => JSON.stringify(item))).size !== value.length) return false;
    if (schema.items && !value.every(item => matches(schema.items!, item, root))) return false;
  }
  if (record(value) && schema.properties) {
    if (schema.required?.some(key => !Object.hasOwn(value, key))) return false;
    if (schema.additionalProperties === false && Object.keys(value).some(key => !Object.hasOwn(schema.properties!, key))) return false;
    for (const [key, child] of Object.entries(schema.properties)) if (Object.hasOwn(value, key) && !matches(child, value[key], root)) return false;
  }
  return true;
}
export function validArguments(tool: PhoneTool, value: unknown, now: number): value is Record<string, unknown> {
  if (!matches(tool.inputSchema, value) || !record(value)) return false;
  if (tool.name === "phone_files_write" && Buffer.byteLength(value.text as string, "utf8") > 32768) return false;
  if (tool.name === "phone_calendar_query" && (value.to_ms as number) <= (value.from_ms as number)) return false;
  if (["phone_geofence_set", "phone_notifications_subscribe", "desktop_request_help"].includes(tool.name)) {
    const max = tool.name === "desktop_request_help" ? 600000 : 86400000;
    if ((value.expires_at_ms as number) <= now || (value.expires_at_ms as number) > now + max) return false;
  }
  const event = record(value.change) && record(value.change.event) ? value.change.event : null;
  if (event) {
    if (event.kind === "timed" && (event.end_ms as number) <= (event.start_ms as number)) return false;
    if (event.kind === "all_day" && (event.end_date_exclusive as string) <= (event.start_date as string)) return false;
    try { new Intl.DateTimeFormat("en", { timeZone: event.time_zone as string }); }
    catch (error) { return false; }
  }
  return true;
}
