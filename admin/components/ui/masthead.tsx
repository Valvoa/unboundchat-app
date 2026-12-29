// SPDX-License-Identifier: MIT
import type { ReactNode } from 'react';

interface MastheadProps {
  /** Section of the console, e.g. "Money". */
  section: string;
  title: string;
  /** One sentence that answers "so what?" for this page. */
  lede?: ReactNode;
  actions?: ReactNode;
  children?: ReactNode;
}

// The editorial page head shared by every page: kicker, serif title, lede.
// Everything below it is free to take whatever form its data needs.
export default function Masthead({ section, title, lede, actions, children }: MastheadProps) {
  return (
    <header className="mb-8 animate-rise">
      <div className="flex flex-wrap items-end justify-between gap-x-6 gap-y-4">
        <div className="min-w-0 max-w-3xl">
          <p className="kicker flex items-center gap-2">
            <span className="inline-block h-px w-6 bg-ink-3/60" aria-hidden="true" />
            {section}
          </p>
          <h1 className="mt-2 font-display text-[2.6rem] leading-[1.02] tracking-[-0.01em] text-ink sm:text-[3.25rem]">
            {title}
          </h1>
          {lede ? <p className="mt-3 max-w-2xl text-[15px] leading-relaxed text-ink-2">{lede}</p> : null}
        </div>
        {actions ? <div className="flex flex-wrap items-end gap-3">{actions}</div> : null}
      </div>
      {children}
    </header>
  );
}
