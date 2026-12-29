// SPDX-License-Identifier: MIT
// Skeletons echo the shape of what is coming (figures, a chart's baseline,
// ledger rows), so the layout does not jump when data lands.

export function StatCardSkeleton() {
  return (
    <div className="space-y-3 py-2" aria-hidden="true">
      <div className="skeleton h-3 w-20" />
      <div className="skeleton h-8 w-28" />
      <div className="skeleton h-3 w-16" />
    </div>
  );
}

export function FigureRowSkeleton({ count = 4 }: { count?: number }) {
  return (
    <div className="grid grid-cols-2 gap-6 md:grid-cols-4" aria-hidden="true">
      {Array.from({ length: count }).map((_, i) => <StatCardSkeleton key={i} />)}
    </div>
  );
}

export function TableSkeleton({ rows = 5, cols = 4 }: { rows?: number; cols?: number }) {
  return (
    <div className="card overflow-hidden" aria-hidden="true">
      <div className="flex gap-4 border-b border-line px-4 py-3">
        {Array.from({ length: cols }).map((_, j) => <div key={j} className="skeleton h-2.5 flex-1 opacity-60" />)}
      </div>
      {Array.from({ length: rows }).map((_, i) => (
        <div key={i} className="flex gap-4 border-b border-line/60 px-4 py-3.5 last:border-0">
          {Array.from({ length: cols }).map((_, j) => (
            <div key={j} className="skeleton h-3.5 flex-1" style={{ opacity: 1 - i * (0.6 / rows) }} />
          ))}
        </div>
      ))}
    </div>
  );
}

export function ChartSkeleton({ height = 220 }: { height?: number }) {
  const bars = [38, 52, 45, 61, 48, 70, 57, 66, 50, 74, 63, 80, 58, 69];
  return (
    <div className="card p-5" aria-hidden="true">
      <div className="skeleton mb-5 h-3 w-40" />
      <div className="flex items-end gap-1.5 border-b border-line-strong" style={{ height }}>
        {bars.map((h, i) => <div key={i} className="skeleton flex-1 rounded-b-none" style={{ height: `${h}%` }} />)}
      </div>
    </div>
  );
}
