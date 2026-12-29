// SPDX-License-Identifier: MIT
import { jsonError } from '@/lib/auth/admin-guard';
import { NextResponse } from 'next/server';

type ValidationResult<T> =
  | { ok: true; value: T }
  | { ok: false; response: NextResponse };

const UUID_RE =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

export async function readJsonObject(request: Request): Promise<ValidationResult<Record<string, unknown>>> {
  try {
    const body = await request.json();
    if (!body || typeof body !== 'object' || Array.isArray(body)) {
      return { ok: false, response: jsonError('INVALID_BODY', 400) };
    }
    return { ok: true, value: body as Record<string, unknown> };
  } catch {
    return { ok: false, response: jsonError('INVALID_BODY', 400) };
  }
}

export function validateEmail(value: unknown): ValidationResult<string> {
  if (typeof value !== 'string') {
    return { ok: false, response: jsonError('INVALID_EMAIL', 400) };
  }
  const email = value.trim().toLowerCase();
  if (email.length === 0 || email.length > 254 || !EMAIL_RE.test(email)) {
    return { ok: false, response: jsonError('INVALID_EMAIL', 400) };
  }
  return { ok: true, value: email };
}

export function validateUuid(value: unknown, error = 'INVALID_USER_ID'): ValidationResult<string> {
  if (typeof value !== 'string' || !UUID_RE.test(value.trim())) {
    return { ok: false, response: jsonError(error, 400) };
  }
  return { ok: true, value: value.trim() };
}

export function validateReason(value: unknown): ValidationResult<string> {
  if (value == null) {
    return { ok: true, value: 'promo' };
  }
  if (typeof value !== 'string') {
    return { ok: false, response: jsonError('INVALID_REASON', 400) };
  }
  const reason = value.trim();
  if (!/^[a-zA-Z0-9_. -]{1,64}$/.test(reason)) {
    return { ok: false, response: jsonError('INVALID_REASON', 400) };
  }
  return { ok: true, value: reason };
}

export function validateOptionalIsoDate(value: unknown): ValidationResult<string | null> {
  if (value == null || value === '') {
    return { ok: true, value: null };
  }
  if (typeof value !== 'string') {
    return { ok: false, response: jsonError('INVALID_EXPIRES_AT', 400) };
  }
  const parsed = new Date(value);
  if (Number.isNaN(parsed.getTime())) {
    return { ok: false, response: jsonError('INVALID_EXPIRES_AT', 400) };
  }
  return { ok: true, value: parsed.toISOString() };
}

export function getIntParam(
  searchParams: URLSearchParams,
  name: string,
  options: { defaultValue: number; min: number; max: number; error?: string }
): ValidationResult<number> {
  const raw = searchParams.get(name);
  if (raw == null || raw === '') {
    return { ok: true, value: options.defaultValue };
  }
  if (!/^\d+$/.test(raw)) {
    return { ok: false, response: jsonError(options.error ?? 'INVALID_QUERY', 400) };
  }
  const value = Number(raw);
  if (!Number.isSafeInteger(value) || value < options.min || value > options.max) {
    return { ok: false, response: jsonError(options.error ?? 'INVALID_QUERY', 400) };
  }
  return { ok: true, value };
}

export function validateOptionalUuidParam(
  searchParams: URLSearchParams,
  name: string,
  error = 'INVALID_USER_ID'
): ValidationResult<string | null> {
  const raw = searchParams.get(name);
  if (!raw) {
    return { ok: true, value: null };
  }
  const result = validateUuid(raw, error);
  return result.ok ? { ok: true, value: result.value } : result;
}
