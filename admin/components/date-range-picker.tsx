// SPDX-License-Identifier: MIT
'use client';

const presets = [
  { label: '7d', days: 7 },
  { label: '14d', days: 14 },
  { label: '30d', days: 30 },
  { label: '90d', days: 90 },
];

interface DateRangePickerProps {
  value: number;
  onChange: (days: number) => void;
  label?: string;
}

// Every preset means N whole UTC calendar dates including today (UTC).
export default function DateRangePicker({
  value,
  onChange,
  label = 'Date range (UTC days)',
}: DateRangePickerProps) {
  return (
    <div className="flex flex-col gap-1">
      <span className="kicker" aria-hidden="true">Window · UTC</span>
      <div className="inline-flex rounded-lg border border-line-strong bg-raised p-0.5" role="group" aria-label={label}>
        {presets.map((p) => (
          <button
            key={p.days}
            type="button"
            aria-pressed={value === p.days}
            onClick={() => onChange(p.days)}
            className={`num min-h-9 min-w-11 rounded-md px-2.5 text-xs font-semibold transition-colors ${
              value === p.days
                ? 'bg-ink text-paper'
                : 'text-ink-2 hover:bg-sunk hover:text-ink'
            }`}
          >
            {p.label}
          </button>
        ))}
      </div>
    </div>
  );
}
