// SPDX-License-Identifier: MIT
import type { ReactNode } from 'react';
import { maxOf, pct, tokenColor, xPercent } from '@/components/viz/scale';
import { formatNumber, formatRatio } from '@/lib/utils/format';

// Small, server-renderable marks. Each carries its numbers as text, so no
// value is ever reachable by color or hover alone.

export function Sparkline({
  values,
  color = 'signal',
  height = 40,
  area = true,
  label,
  fill = false,
}: {
  values: number[];
  color?: string;
  height?: number;
  area?: boolean;
  label: string;
  /** Grow to the parent's height (height becomes the minimum). */
  fill?: boolean;
}) {
  if (values.length === 0) return null;
  const max = maxOf(values) * 1.08 || 1;
  const points = values.map((value, i) => `${(xPercent(i, values.length) * 10).toFixed(1)},${(height - (value / max) * height).toFixed(1)}`);
  const last = values[values.length - 1];
  return (
    <div className={`relative ${fill ? 'h-full' : ''}`} style={fill ? { minHeight: height } : { height }} role="img" aria-label={label}>
      <svg className="viz-mark absolute inset-0 h-full w-full overflow-visible" viewBox={`0 0 1000 ${height}`} preserveAspectRatio="none" aria-hidden="true">
        {area ? <path d={`M${points.join('L')}L1000,${height}L0,${height}Z`} fill={tokenColor(color, 0.12)} /> : null}
        <path d={`M${points.join('L')}`} fill="none" stroke={tokenColor(color)} strokeWidth={2} strokeLinejoin="round" vectorEffect="non-scaling-stroke" />
      </svg>
      <span
        aria-hidden="true"
        className="absolute h-2 w-2 -translate-x-1/2 -translate-y-1/2 rounded-full ring-2 ring-surface"
        style={{ left: '100%', top: `${100 - (last / max) * 100}%`, background: tokenColor(color) }}
      />
    </div>
  );
}

// A 240° arc meter. The track is a lighter step of the fill's own hue.
export function ArcGauge({
  ratio,
  tone,
  children,
  label,
  size = 220,
}: {
  ratio: number;
  tone: string;
  children?: ReactNode;
  label: string;
  size?: number;
}) {
  const clamped = Math.max(0, Math.min(1, ratio));
  const radius = 84;
  const circumference = 2 * Math.PI * radius;
  const sweep = (240 / 360) * circumference;
  return (
    <div className="relative mx-auto" style={{ width: size, height: size * 0.82 }} role="img" aria-label={label}>
      <svg viewBox="0 0 200 170" className="viz-mark h-full w-full" aria-hidden="true">
        <g transform="rotate(150 100 100)">
          <circle cx="100" cy="100" r={radius} fill="none" stroke={tokenColor(tone, 0.16)} strokeWidth="12"
            strokeDasharray={`${sweep} ${circumference}`} strokeLinecap="round" />
          <circle cx="100" cy="100" r={radius} fill="none" stroke={tokenColor(tone)} strokeWidth="12"
            strokeDasharray={`${Math.max(0.001, clamped * sweep)} ${circumference}`} strokeLinecap="round"
            className="transition-[stroke-dasharray] duration-700" />
        </g>
        {[0.25, 0.5, 0.75].map((mark) => {
          const angle = ((150 + mark * 240) * Math.PI) / 180;
          const inner = radius - 12;
          const outer = radius - 7;
          return (
            <line key={mark} x1={100 + inner * Math.cos(angle)} y1={100 + inner * Math.sin(angle)}
              x2={100 + outer * Math.cos(angle)} y2={100 + outer * Math.sin(angle)}
              stroke="rgb(var(--ink-3))" strokeWidth="1.5" strokeLinecap="round" />
          );
        })}
      </svg>
      <div className="absolute inset-0 flex flex-col items-center justify-center pt-4 text-center">{children}</div>
    </div>
  );
}

export interface Share {
  key: string;
  label: string;
  value: number;
  color: string;
}

// One 100% bar split into segments (2px surface gaps), with a legend that
// carries every count and share. Segments under ~4% still get a sliver.
export function ShareBar({
  shares,
  total,
  height = 14,
  label,
  legend = true,
}: {
  shares: Share[];
  total?: number;
  height?: number;
  label: string;
  legend?: boolean;
}) {
  const sum = total ?? shares.reduce((acc, share) => acc + share.value, 0);
  return (
    <div>
      <div className="flex w-full gap-[2px] overflow-hidden rounded-full" style={{ height }} role="img"
        aria-label={`${label}: ${shares.map((s) => `${s.label} ${formatNumber(s.value)}`).join(', ')}`}>
        {sum === 0 ? <div className="h-full w-full bg-sunk" /> : shares.filter((s) => s.value > 0).map((share) => (
          <div key={share.key} className="viz-mark h-full first:rounded-l-full last:rounded-r-full"
            style={{ flexGrow: share.value, flexBasis: 0, minWidth: 4, background: tokenColor(share.color) }} />
        ))}
      </div>
      {legend ? (
        <ul className="mt-3 flex flex-wrap gap-x-5 gap-y-1.5 text-xs">
          {shares.map((share) => (
            <li key={share.key} className="inline-flex items-baseline gap-1.5">
              <span className="h-2 w-2 translate-y-[-1px] self-center rounded-sm" style={{ background: tokenColor(share.color) }} aria-hidden="true" />
              <span className="text-ink-2">{share.label}</span>
              <span className="num font-semibold text-ink">{formatNumber(share.value)}</span>
              <span className="num text-ink-3">{formatRatio(share.value, sum)}</span>
            </li>
          ))}
        </ul>
      ) : null}
    </div>
  );
}

// A thin horizontal meter; the track is the fill hue at low alpha.
export function Meter({ ratio, tone, label, height = 6 }: { ratio: number; tone: string; label: string; height?: number }) {
  return (
    <div className="w-full overflow-hidden rounded-full" style={{ height, background: tokenColor(tone, 0.16) }}
      role="meter" aria-label={label} aria-valuemin={0} aria-valuemax={100} aria-valuenow={Math.round(Math.max(0, Math.min(1, ratio)) * 100)}>
      <div className="viz-mark h-full rounded-full transition-[width] duration-700"
        style={{ width: `${Math.max(0, Math.min(1, ratio)) * 100}%`, minWidth: ratio > 0 ? 3 : 0, background: tokenColor(tone) }} />
    </div>
  );
}

// An inline bar for a table cell, proportional to the column's maximum.
export function InlineBar({ value, max, color = 'signal' }: { value: number; max: number; color?: string }) {
  return (
    <span className="inline-block h-1.5 w-full max-w-24 overflow-hidden rounded-full bg-sunk align-middle" aria-hidden="true">
      <span className="viz-mark block h-full rounded-full" style={{ width: `${pct(value, max)}%`, minWidth: value > 0 ? 2 : 0, background: tokenColor(color) }} />
    </span>
  );
}

// A full-circle progress ring for a single share.
export function Ring({ ratio, tone, size = 140, stroke = 12, label, children }: {
  ratio: number; tone: string; size?: number; stroke?: number; label: string; children?: ReactNode;
}) {
  const r = 50 - stroke / 2;
  const c = 2 * Math.PI * r;
  const clamped = Math.max(0, Math.min(1, ratio));
  return (
    <div className="relative shrink-0" style={{ width: size, height: size }} role="img" aria-label={label}>
      <svg viewBox="0 0 100 100" className="viz-mark h-full w-full -rotate-90" aria-hidden="true">
        <circle cx="50" cy="50" r={r} fill="none" stroke={tokenColor(tone, 0.16)} strokeWidth={stroke} />
        <circle cx="50" cy="50" r={r} fill="none" stroke={tokenColor(tone)} strokeWidth={stroke}
          strokeDasharray={`${Math.max(0.001, clamped * c)} ${c}`} strokeLinecap="round" />
      </svg>
      <div className="absolute inset-0 flex flex-col items-center justify-center text-center">{children}</div>
    </div>
  );
}
