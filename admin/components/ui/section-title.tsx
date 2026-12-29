// SPDX-License-Identifier: MIT
import type { ReactNode } from 'react';

// A sub-heading inside a page. Deliberately small: the data is the headline.
export default function SectionTitle({
  title,
  note,
  as: Tag = 'h3',
  aside,
}: {
  title: string;
  note?: ReactNode;
  as?: 'h2' | 'h3';
  aside?: ReactNode;
}) {
  return (
    <div className="mb-3 flex flex-wrap items-baseline justify-between gap-2">
      <div>
        <Tag className="text-sm font-semibold text-ink">{title}</Tag>
        {note ? <p className="mt-0.5 text-xs text-ink-3">{note}</p> : null}
      </div>
      {aside}
    </div>
  );
}
