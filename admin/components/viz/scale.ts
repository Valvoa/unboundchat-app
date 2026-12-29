// SPDX-License-Identifier: MIT
// Small, dependency-free scale helpers shared by the hand-drawn charts.

// A "nice" upper bound and evenly spaced ticks from 0 (1, 2, 2.5, 5 x 10^n).
export function niceTicks(max: number, count = 4): number[] {
  if (!Number.isFinite(max) || max <= 0) return [0, 1];
  const raw = max / count;
  const power = 10 ** Math.floor(Math.log10(raw));
  const step = [1, 2, 2.5, 5, 10].map((m) => m * power).find((s) => s >= raw) ?? raw;
  const ticks: number[] = [];
  for (let value = 0; value <= max + step * 0.999; value += step) ticks.push(Number(value.toFixed(10)));
  if (ticks[ticks.length - 1] < max) ticks.push(Number((ticks[ticks.length - 1] + step).toFixed(10)));
  return ticks;
}

export function maxOf(values: (number | null | undefined)[]): number {
  return values.reduce<number>((max, value) => (typeof value === 'number' && value > max ? value : max), 0);
}

export function pct(value: number, max: number): number {
  if (max <= 0) return 0;
  return Math.max(0, Math.min(100, (value / max) * 100));
}

// Evenly spread label indexes (always the first and the last).
export function tickIndexes(length: number, wanted = 5): number[] {
  if (length <= 0) return [];
  if (length <= wanted) return Array.from({ length }, (_, i) => i);
  const step = (length - 1) / (wanted - 1);
  return Array.from(new Set(Array.from({ length: wanted }, (_, i) => Math.round(i * step))));
}

export function xPercent(index: number, length: number): number {
  return length <= 1 ? 50 : (index / (length - 1)) * 100;
}

// A CSS color for a categorical/semantic token name, e.g. 's1' or 'byok'.
export function tokenColor(name: string, alpha = 1): string {
  return alpha === 1 ? `rgb(var(--${name}))` : `rgb(var(--${name}) / ${alpha})`;
}

// Sequential single-hue ramp as opacity over the surface: near-zero recedes.
// Capped at 0.75 so ink text inside a cell keeps AA contrast in both themes.
export function rampAlpha(ratio: number): number {
  const clamped = Math.max(0, Math.min(1, ratio));
  return 0.1 + clamped * 0.65;
}
