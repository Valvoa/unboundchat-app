// SPDX-License-Identifier: MIT
'use client';

import { useId, useState, type KeyboardEvent } from 'react';
import { niceTicks, pct, tickIndexes, tokenColor } from '@/components/viz/scale';

export interface Column {
  label: string;
  tick?: string;
  value: number;
  /** Token name for this column's fill (default: the chart color). */
  tone?: string;
  /** Extra tooltip lines. */
  details?: { label: string; value: string }[];
  /** An optional second measure drawn as a dot on the same axis. */
  marker?: number | null;
}

interface ColumnChartProps {
  columns: Column[];
  color?: string;
  markerColor?: string;
  markerLabel?: string;
  height?: number;
  format?: (value: number) => string;
  axisFormat?: (value: number) => string;
  /** A ceiling the columns reach toward (e.g. a daily cap). */
  ceiling?: { value: number; label: string };
  label: string;
  valueLabel: string;
  highlightLast?: boolean;
}

// Columns grow from one baseline, 4px rounded at the data end, capped at 24px
// wide with a surface gap between neighbours. A ceiling line turns a series
// into a headroom story ("how close did each day come to the cap?").
export default function ColumnChart({
  columns,
  color = 'signal',
  markerColor = 'ink-2',
  markerLabel,
  height = 200,
  format = (v) => v.toLocaleString('en-US'),
  axisFormat,
  ceiling,
  label,
  valueLabel,
  highlightLast = false,
}: ColumnChartProps) {
  const [storedCursor, setCursor] = useState<number | null>(null);
  const tableId = useId();
  const n = columns.length;
  const cursor = storedCursor !== null && storedCursor >= 0 && storedCursor < n ? storedCursor : null;
  // Validate before every read, including the first render of a shorter window.
  if (storedCursor !== cursor) setCursor(cursor);
  const dataMax = Math.max(
    ...columns.map((c) => Math.max(c.value, c.marker ?? 0)),
    ceiling?.value ?? 0,
    0
  );
  const scale = niceTicks(dataMax * 1.04);
  const max = scale[scale.length - 1];
  const axis = axisFormat ?? format;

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
    return <p className="py-10 text-center text-sm text-ink-3">No days in this window.</p>;
  }

  const active = cursor === null ? null : columns[cursor];
  return (
    <figure className="m-0">
      <div className="relative flex">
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
          className="relative flex-1 rounded-sm outline-offset-4"
          style={{ height }}
          tabIndex={0}
          role="group"
          aria-label={`${label}. Use arrow keys to read values.`}
          aria-describedby={tableId}
          onPointerLeave={() => setCursor(null)}
          onFocus={() => setCursor(n - 1)}
          onBlur={() => setCursor(null)}
          onKeyDown={onKeyDown}
        >
          {scale.map((tick) => (
            <div
              key={tick}
              aria-hidden="true"
              className={`absolute inset-x-0 h-px ${tick === 0 ? 'bg-line-strong' : 'bg-line/60'}`}
              style={{ top: `${100 - pct(tick, max)}%` }}
            />
          ))}
          <div className="absolute inset-0 flex items-end gap-[2px]">
            {columns.map((column, i) => {
              const dim = cursor !== null && cursor !== i;
              const emphasis = highlightLast && i === n - 1;
              return (
                <div
                  key={`${column.label}-${i}`}
                  className="relative flex h-full flex-1 items-end justify-center"
                  onPointerEnter={() => setCursor(i)}
                >
                  <div
                    aria-hidden="true"
                    className="viz-mark w-full max-w-6 rounded-t transition-opacity duration-150"
                    style={{
                      height: `${pct(column.value, max)}%`,
                      minHeight: column.value > 0 ? 2 : 0,
                      background: tokenColor(column.tone ?? color, emphasis || cursor === i ? 1 : 0.78),
                      opacity: dim ? 0.45 : 1,
                    }}
                  />
                  {column.marker !== undefined && column.marker !== null ? (
                    <span
                      aria-hidden="true"
                      className="absolute h-2 w-2 -translate-y-1/2 rounded-full ring-2 ring-surface"
                      style={{ bottom: `calc(${pct(column.marker, max)}% - 4px)`, background: tokenColor(markerColor) }}
                    />
                  ) : null}
                </div>
              );
            })}
          </div>
          {ceiling ? (
            <div
              aria-hidden="true"
              className="pointer-events-none absolute inset-x-0 border-t border-crit/70"
              style={{ top: `${100 - pct(ceiling.value, max)}%` }}
            >
              <span className="absolute -top-5 right-0 rounded bg-surface/90 px-1 text-[11px] font-medium text-crit-ink">
                {ceiling.label}
              </span>
            </div>
          ) : null}
          {active !== null && cursor !== null ? (
            <div
              role="status"
              className="pointer-events-none absolute top-0 z-10 min-w-40 rounded-lg border border-line bg-raised px-3 py-2 text-xs shadow-pop"
              style={(cursor + 0.5) / n > 0.6
                ? { right: `calc(${100 - ((cursor + 0.5) / n) * 100}% + 14px)` }
                : { left: `calc(${((cursor + 0.5) / n) * 100}% + 14px)` }}
            >
              <p className="mb-1 font-medium text-ink">{active.label}</p>
              <p className="flex justify-between gap-4 text-ink-2">
                <span>{valueLabel}</span>
                <span className="num font-medium text-ink">{format(active.value)}</span>
              </p>
              {active.marker !== undefined && active.marker !== null && markerLabel ? (
                <p className="flex justify-between gap-4 text-ink-2">
                  <span>{markerLabel}</span>
                  <span className="num font-medium text-ink">{format(active.marker)}</span>
                </p>
              ) : null}
              {active.details?.map((detail) => (
                <p key={detail.label} className="flex justify-between gap-4 text-ink-2">
                  <span>{detail.label}</span>
                  <span className="num font-medium text-ink">{detail.value}</span>
                </p>
              ))}
            </div>
          ) : null}
        </div>
      </div>
      <div className="relative ml-11 mt-2 h-4" aria-hidden="true">
        {tickIndexes(n, 6).map((i) => (
          <span
            key={i}
            className="num absolute -translate-x-1/2 whitespace-nowrap text-[11px] text-ink-3"
            style={{ left: `${((i + 0.5) / n) * 100}%` }}
          >
            {columns[i].tick ?? columns[i].label}
          </span>
        ))}
      </div>
      {markerLabel ? (
        <figcaption className="ml-11 mt-3 flex flex-wrap gap-x-4 text-xs text-ink-2">
          <span className="inline-flex items-center gap-1.5">
            <span className="h-2.5 w-2.5 rounded-sm" style={{ background: tokenColor(color) }} aria-hidden="true" />
            {valueLabel}
          </span>
          <span className="inline-flex items-center gap-1.5">
            <span className="h-2 w-2 rounded-full" style={{ background: tokenColor(markerColor) }} aria-hidden="true" />
            {markerLabel}
          </span>
        </figcaption>
      ) : null}
      <div id={tableId} className="sr-only">
      <table>
        <caption>{label}</caption>
        <thead>
          <tr>
            <th scope="col">Day</th>
            <th scope="col">{valueLabel}</th>
            {markerLabel ? <th scope="col">{markerLabel}</th> : null}
          </tr>
        </thead>
        <tbody>
          {columns.map((column, i) => (
            <tr key={`${column.label}-${i}`}>
              <th scope="row">{column.label}</th>
              <td>{format(column.value)}</td>
              {markerLabel ? <td>{column.marker === null || column.marker === undefined ? '—' : format(column.marker)}</td> : null}
            </tr>
          ))}
        </tbody>
      </table>
      </div>
    </figure>
  );
}
