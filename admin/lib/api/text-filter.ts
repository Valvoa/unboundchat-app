// SPDX-License-Identifier: MIT
// Optional exact-match text filter from a query string: trimmed input, short,
// and free of control characters. Empty means "no filter".
export function readTextFilter(
  value: string | null,
  maxLength = 64
): { ok: true; value: string | null } | { ok: false } {
  if (value === null || value === '') return { ok: true, value: null };
  if (value !== value.trim() || value.length > maxLength || /[\u0000-\u001f\u007f]/.test(value)) {
    return { ok: false };
  }
  return { ok: true, value };
}
