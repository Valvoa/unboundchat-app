// SPDX-License-Identifier: MIT
import type { KeyCount } from '@/lib/api/shape';
import { formatNumber, formatRatio } from '@/lib/utils/format';
import { pct, tokenColor } from '@/components/viz/scale';

interface KeyCountTableProps {
  title: string;
  keyLabel: string;
  rows: KeyCount[];
  total?: number;
  emptyText?: string;
  color?: string;
}

// A labelled breakdown (plan, store, reason ...) as a ranked list: each row
// carries its count, its share of total, and a bar on the list's own scale.
export default function KeyCountTable({
  title,
  keyLabel,
  rows,
  total,
  emptyText = 'No data in this window',
  color = 'signal',
}: KeyCountTableProps) {
  const denominator = total ?? rows.reduce((sum, row) => sum + row.count, 0);
  const max = rows.reduce((m, row) => Math.max(m, row.count), 0);
  return (
    <div className="min-w-0">
      <table className="w-full text-sm">
        <caption className="mb-2 text-left text-xs font-semibold text-ink">{title}</caption>
        <thead className="sr-only">
          <tr>
            <th scope="col">{keyLabel}</th>
            <th scope="col">Count</th>
            <th scope="col">Share</th>
          </tr>
        </thead>
        <tbody>
          {rows.map((row) => (
            <tr key={row.key} className="group">
              <td className="relative py-1.5 pr-3">
                <span className="relative z-10 font-mono text-xs text-ink">{row.key}</span>
                <span
                  aria-hidden="true"
                  className="viz-mark absolute inset-y-1 left-0 z-0 rounded-sm"
                  style={{ width: `${pct(row.count, max)}%`, background: tokenColor(color, 0.12) }}
                />
              </td>
              <td className="num w-14 py-1.5 text-right font-semibold text-ink">{formatNumber(row.count)}</td>
              <td className="num w-16 py-1.5 text-right text-xs text-ink-3">{formatRatio(row.count, denominator)}</td>
            </tr>
          ))}
          {rows.length === 0 ? (
            <tr>
              <td colSpan={3} className="py-4 text-center text-xs text-ink-3">{emptyText}</td>
            </tr>
          ) : null}
        </tbody>
      </table>
    </div>
  );
}
