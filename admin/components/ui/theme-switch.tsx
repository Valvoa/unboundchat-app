// SPDX-License-Identifier: MIT
'use client';

import { useState, type KeyboardEvent } from 'react';
import { Monitor, Moon, Sun } from 'lucide-react';
import { THEME_PREFERENCES, type ThemePreference, applyThemePreference } from '@/lib/theme';

const OPTIONS: Record<ThemePreference, { label: string; Icon: typeof Sun }> = {
  system: { label: 'Match system', Icon: Monitor },
  light: { label: 'Light', Icon: Sun },
  dark: { label: 'Dark', Icon: Moon },
};

// A three-way radio group (system / light / dark). Arrow keys move within it.
export default function ThemeSwitch({ initial, vertical = false }: { initial: ThemePreference; vertical?: boolean }) {
  const [preference, setPreference] = useState<ThemePreference>(initial);

  function choose(next: ThemePreference) {
    setPreference(next);
    applyThemePreference(next);
  }

  function onKeyDown(event: KeyboardEvent<HTMLDivElement>) {
    const delta = event.key === 'ArrowRight' || event.key === 'ArrowDown' ? 1
      : event.key === 'ArrowLeft' || event.key === 'ArrowUp' ? -1 : 0;
    if (!delta) return;
    event.preventDefault();
    const index = THEME_PREFERENCES.indexOf(preference);
    const next = THEME_PREFERENCES[(index + delta + THEME_PREFERENCES.length) % THEME_PREFERENCES.length];
    choose(next);
    event.currentTarget.querySelector<HTMLButtonElement>(`[data-theme-option="${next}"]`)?.focus();
  }

  return (
    <div
      role="radiogroup"
      aria-label="Color theme"
      onKeyDown={onKeyDown}
      aria-orientation={vertical ? 'vertical' : 'horizontal'}
      className={`inline-flex max-w-full flex-wrap rounded-lg border border-line bg-surface p-0.5 ${vertical ? 'md:flex-col' : ''}`}
    >
      {THEME_PREFERENCES.map((option) => {
        const { label, Icon } = OPTIONS[option];
        const checked = preference === option;
        return (
          <button
            key={option}
            type="button"
            role="radio"
            aria-checked={checked}
            aria-label={label}
            title={label}
            tabIndex={checked ? 0 : -1}
            data-theme-option={option}
            onClick={() => choose(option)}
            className={`inline-flex h-11 w-11 items-center md:h-8 md:w-9 justify-center rounded-md transition-colors ${
              checked ? 'bg-ink text-paper' : 'text-ink-3 hover:bg-sunk hover:text-ink'
            }`}
          >
            <Icon className="h-4 w-4" aria-hidden="true" />
          </button>
        );
      })}
    </div>
  );
}
