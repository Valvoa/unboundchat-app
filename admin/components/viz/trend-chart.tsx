// SPDX-License-Identifier: MIT
'use client';

import { useId, useState, type KeyboardEvent, type PointerEvent } from 'react';
import { maxOf, niceTicks, pct, tickIndexes, tokenColor, xPercent } from '@/components/viz/scale';

export interface TrendSeries {
  key: string;
  label: string;
  /** Token name: s1..s5, signal, byok, crit, ink-3 ... */
  color: string;
  values: (number | null)[];
  area?: boolean;
}

interface TrendChartProps {
  /** Full labels per point (tooltip, table). */
  labels: string[];
  /** Short labels for the x axis. */
  ticks?: string[];
  series: TrendSeries[];
  height?: number;
  format?: (value: number) => string;
  axisFormat?: (value: number) => string;
  yMax?: number;
  reference?: { value: number; label: string };
  label: string;
  endLabels?: boolean;
}

const VIEW_W = 1000;

function pathFor(values: (number | null)[], max: number, height: number): string {
  let d = '';
  let pen = false;
  values.forEach((value, i) => {
    if (value === null) {
      pen = false;
      return;
    }
    const x = (xPercent(i, values.length) / 100) * VIEW_W;
    const y = height - (pct(value, max) / 100) * height;
    d += `${pen ? 'L' : 'M'}${x.toFixed(1)},${y.toFixed(1)}`;
    pen = true;
  });
  return d;
}

// A line/area chart that scales to its container without measuring it: marks
// are drawn in a stretched viewBox with non-scaling strokes, and every piece
// of text is HTML placed by percentage. Hover and arrow keys share one cursor.
export default function TrendChart({
  labels,
  ticks,
  series,
  height = 220,
  format = (v) => v.toLocaleString('en-US'),
  axisFormat,
  yMax,
  reference,
  label,
  endLabels = false,
}: TrendChartProps) {
  const [storedCursor, setCursor] = useState<number | null>(null);
  const tableId = useId();
  const n = labels.length;
  const cursor = storedCursor !== null && storedCursor >= 0 && storedCursor < n ? storedCursor : null;
  if (storedCursor !== cursor) setCursor(cursor);
  const dataMax = Math.max(maxOf(series.flatMap((s) => s.values)), reference?.value ?? 0);
  const scale = niceTicks(yMax ?? dataMax * 1.05);
  const max = scale[scale.length - 1];
  const axis = axisFormat ?? format;

  function onPointerMove(event: PointerEvent<HTMLDivElement>) {
    const rect = event.currentTarget.getBoundingClientRect();
    const ratio = (event.clientX - rect.left) / rect.width;
    setCursor(Math.max(0, Math.min(n - 1, Math.round(ratio * (n - 1)))));
  }

  function onKeyDown(event: KeyboardEvent<HTMLDivElement>) {
    const current = cursor ?? n - 1;
    const next = event.key === 'ArrowLeft' ? current - 1
      : event.key === 'ArrowRight' ? current + 1
      : event.key === 'Home' ? 0
      : event.key === 'End' ? n - 1 : null;
    if (next === null) return;
    event.preventDefault();
    setCursor(Math.max(0, Math.min(n - 1, next)));
  }

  if (n === 0) {
    return <p className="py-10 text-center text-sm text-ink-3">No points in this window.</p>;
  }

  const last = n - 1;
  return (
    <figure className="m-0">
      <div className={`relative flex ${endLabels ? 'pr-20' : 'pr-1'}`}>
        <div className="relative w-11 shrink-0" style={{ height }} aria-hidden="true">
          {scale.map((tick) => (
            <span
              key={tick}
              className="num absolute right-2 -translate-y-1/2 text-[11px] text-ink-3"
              style={{ top: `${100 - pct(tick, max)}%` }}
            >
              {axis(tick)}
            </span>
          ))}
        </div>
        <div
          className="relative flex-1 cursor-crosshair touch-pan-y rounded-sm outline-offset-4"
          style={{ height }}
          tabIndex={0}
          role="group"
          aria-label={`${label}. Use arrow keys to read values.`}
          aria-describedby={tableId}
          onPointerMove={onPointerMove}
          onPointerLeave={() => setCursor(null)}
          onFocus={() => setCursor(last)}
          onBlur={() => setCursor(null)}
          onKeyDown={onKeyDown}
        >
          {scale.map((tick) => (
            <div
              key={tick}
              aria-hidden="true"
              className={`absolute inset-x-0 h-px ${tick === 0 ? 'bg-line-strong' : 'bg-line/70'}`}
              style={{ top: `${100 - pct(tick, max)}%` }}
            />
          ))}
          <svg
            className="viz-mark absolute inset-0 h-full w-full overflow-visible"
            viewBox={`0 0 ${VIEW_W} ${height}`}
            preserveAspectRatio="none"
            aria-hidden="true"
          >
            {series.map((s) => {
              const line = pathFor(s.values, max, height);
              if (!line) return null;
              const firstIndex = s.values.findIndex((v) => v !== null);
              const lastIndex = s.values.length - 1 - [...s.values].reverse().findIndex((v) => v !== null);
              const area = s.area
                ? `${line}L${((xPercent(lastIndex, n) / 100) * VIEW_W).toFixed(1)},${height}L${((xPercent(firstIndex, n) / 100) * VIEW_W).toFixed(1)},${height}Z`
                : null;
              return (
                <g key={s.key}>
                  {area ? <path d={area} fill={tokenColor(s.color, 0.1)} /> : null}
                  <path
                    d={line}
                    fill="none"
                    stroke={tokenColor(s.color)}
                    strokeWidth={2}
                    strokeLinejoin="round"
                    strokeLinecap="round"
                    vectorEffect="non-scaling-stroke"
                  />
                </g>
              );
            })}
          </svg>
          {reference ? (
            <div
              aria-hidden="true"
              className="pointer-events-none absolute inset-x-0 border-t border-crit/70"
              style={{ top: `${100 - pct(reference.value, max)}%` }}
            >
              <span className="absolute -top-5 right-0 rounded bg-surface/90 px-1 text-[11px] font-medium text-crit-ink">
                {reference.label}
              </span>
            </div>
          ) : null}
          {series.map((s) => {
            const value = s.values[last];
            if (value === null || value === undefined) return null;
            return (
              <span
                key={s.key}
                aria-hidden="true"
                className="absolute h-2.5 w-2.5 -translate-x-1/2 -translate-y-1/2 rounded-full ring-2 ring-surface"
                style={{ left: '100%', top: `${100 - pct(value, max)}%`, background: tokenColor(s.color) }}
              />
            );
          })}
          {endLabels ? series.map((s) => {
            const value = s.values[last];
            if (value === null || value === undefined) return null;
            return (
              <span
                key={s.key}
                aria-hidden="true"
                className="absolute left-full ml-3 -translate-y-1/2 whitespace-nowrap text-xs"
                style={{ top: `${100 - pct(value, max)}%` }}
              >
                <span className="num font-semibold text-ink">{format(value)}</span>{' '}
                <span className="text-ink-3">{s.label}</span>
              </span>
            );
          }) : null}
          {cursor !== null ? (
            <>
              <div
                aria-hidden="true"
                className="pointer-events-none absolute inset-y-0 w-px bg-ink/30"
                style={{ left: `${xPercent(cursor, n)}%` }}
              />
              {series.map((s) => {
                const value = s.values[cursor];
                if (value === null || value === undefined) return null;
                return (
                  <span
                    key={s.key}
                    aria-hidden="true"
                    className="pointer-events-none absolute h-2.5 w-2.5 -translate-x-1/2 -translate-y-1/2 rounded-full ring-2 ring-surface"
                    style={{ left: `${xPercent(cursor, n)}%`, top: `${100 - pct(value, max)}%`, background: tokenColor(s.color) }}
                  />
                );
              })}
              <div
                role="status"
                className="pointer-events-none absolute top-0 z-10 min-w-36 rounded-lg border border-line bg-raised px-3 py-2 text-xs shadow-pop"
                style={xPercent(cursor, n) > 60
                  ? { right: `calc(${100 - xPercent(cursor, n)}% + 12px)` }
                  : { left: `calc(${xPercent(cursor, n)}% + 12px)` }}
              >
                <p className="mb-1 font-medium text-ink">{labels[cursor]}</p>
                {series.map((s) => (
                  <p key={s.key} className="flex items-center justify-between gap-4 text-ink-2">
                    <span className="flex items-center gap-1.5">
                      <span className="h-0.5 w-3 rounded-full" style={{ background: tokenColor(s.color) }} />
                      {s.label}
                    </span>
                    <span className="num font-medium text-ink">
                      {s.values[cursor] === null || s.values[cursor] === undefined ? '—' : format(s.values[cursor] as number)}
                    </span>
                  </p>
                ))}
              </div>
            </>
          ) : null}
        </div>
      </div>
      <div className={`relative ml-11 mt-2 h-4 ${endLabels ? 'mr-20' : 'mr-1'}`} aria-hidden="true">
        {tickIndexes(n, 6).map((i) => (
          <span
            key={i}
            className="num absolute whitespace-nowrap text-[11px] text-ink-3"
            style={{
              left: `${xPercent(i, n)}%`,
              transform: i === 0 ? 'none' : i === last ? 'translateX(-100%)' : 'translateX(-50%)',
            }}
          >
            {(ticks ?? labels)[i]}
          </span>
        ))}
      </div>
      {series.length > 1 ? (
        <figcaption className="ml-11 mt-3 flex flex-wrap gap-x-4 gap-y-1 text-xs text-ink-2">
          {series.map((s) => (
            <span key={s.key} className="inline-flex items-center gap-1.5">
              <span className="h-0.5 w-4 rounded-full" style={{ background: tokenColor(s.color) }} aria-hidden="true" />
              {s.label}
            </span>
          ))}
        </figcaption>
      ) : null}
      <div id={tableId} className="sr-only">
      <table>
        <caption>{label}</caption>
        <thead>
          <tr>
            <th scope="col">Point</th>
            {series.map((s) => <th key={s.key} scope="col">{s.label}</th>)}
          </tr>
        </thead>
        <tbody>
          {labels.map((row, i) => (
            <tr key={`${row}-${i}`}>
              <th scope="row">{row}</th>
              {series.map((s) => (
                <td key={s.key}>{s.values[i] === null || s.values[i] === undefined ? '—' : format(s.values[i] as number)}</td>
              ))}
            </tr>
          ))}
        </tbody>
      </table>
      </div>
    </figure>
  );
}
