// SPDX-License-Identifier: MIT
interface BadgeProps {
  children: React.ReactNode;
  variant?: 'green' | 'yellow' | 'red' | 'blue' | 'gray' | 'violet';
}

const VARIANTS: Record<NonNullable<BadgeProps['variant']>, string> = {
  green: 'border-ok/30 bg-ok/10 text-ok-ink',
  yellow: 'border-warn/35 bg-warn/10 text-warn-ink',
  red: 'border-crit/30 bg-crit/10 text-crit-ink',
  blue: 'border-signal/30 bg-signal/10 text-signal-ink',
  violet: 'border-byok/30 bg-byok/10 text-byok-ink',
  gray: 'border-line-strong bg-sunk text-ink-2',
};

export default function Badge({ children, variant = 'gray' }: BadgeProps) {
  return (
    <span className={`inline-flex items-center whitespace-nowrap rounded-full border px-2 py-0.5 text-xs font-medium ${VARIANTS[variant]}`}>
      {children}
    </span>
  );
}
