// SPDX-License-Identifier: MIT
'use client';

interface FilterInputProps {
  label: string;
  value: string;
  onChange: (value: string) => void;
  maxLength?: number;
  width?: string;
  placeholder?: string;
}

// A labelled text filter. Pages debounce the value before querying.
export default function FilterInput({ label, value, onChange, maxLength = 64, width = 'w-36', placeholder }: FilterInputProps) {
  return (
    <label className="flex flex-col gap-1">
      <span className="kicker">{label}</span>
      <input
        type="text"
        value={value}
        maxLength={maxLength}
        placeholder={placeholder}
        spellCheck={false}
        onChange={(event) => onChange(event.target.value)}
        className={`field font-mono text-xs ${width}`}
      />
    </label>
  );
}
