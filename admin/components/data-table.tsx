// SPDX-License-Identifier: MIT
'use client';

import { useState, useMemo } from 'react';
import Link from 'next/link';
import { Search, ChevronUp, ChevronDown, ChevronsUpDown } from 'lucide-react';

export interface Column<T> {
  key: string;
  header: string;
  render?: (row: T) => React.ReactNode;
  sortable?: boolean;
  sortValue?: (row: T) => string | number;
}

// eslint-disable-next-line @typescript-eslint/no-explicit-any
interface DataTableProps<T extends Record<string, any>> {
  data: T[];
  columns: Column<T>[];
  searchKeys?: string[];
  searchPlaceholder?: string;
  pageSize?: number;
  /** Client-side paging. Turn off when the server already returns one page. */
  paginate?: boolean;
  /** Client-side sorting. Turn off for server-paged data (a page sort misleads). */
  sortable?: boolean;
  /** Renders the first cell as a real link to the row's detail page. */
  rowHref?: (row: T) => string;
  getRowKey?: (row: T, index: number) => string;
  caption?: string;
  emptyText?: string;
}

// eslint-disable-next-line @typescript-eslint/no-explicit-any
export default function DataTable<T extends Record<string, any>>({
  data,
  columns,
  searchKeys = [],
  searchPlaceholder = 'Search...',
  pageSize = 20,
  paginate = true,
  sortable = true,
  rowHref,
  getRowKey,
  caption,
  emptyText = 'No data found',
}: DataTableProps<T>) {
  const [search, setSearch] = useState('');
  const [sortKey, setSortKey] = useState<string | null>(null);
  const [sortDir, setSortDir] = useState<'asc' | 'desc'>('asc');
  const [storedPage, setPage] = useState(0);

  const filtered = useMemo(() => {
    if (!search || searchKeys.length === 0) return data;
    const q = search.toLowerCase();
    return data.filter((row) =>
      searchKeys.some((key) => {
        const val = row[key];
        return val != null && String(val).toLowerCase().includes(q);
      })
    );
  }, [data, search, searchKeys]);

  const sorted = useMemo(() => {
    if (!sortKey) return filtered;
    const col = columns.find((c) => c.key === sortKey);
    return [...filtered].sort((a, b) => {
      const aVal = col?.sortValue
        ? col.sortValue(a)
        : (a[sortKey] as string | number) ?? '';
      const bVal = col?.sortValue
        ? col.sortValue(b)
        : (b[sortKey] as string | number) ?? '';
      if (aVal < bVal) return sortDir === 'asc' ? -1 : 1;
      if (aVal > bVal) return sortDir === 'asc' ? 1 : -1;
      return 0;
    });
  }, [filtered, sortKey, sortDir, columns]);

  const effectivePageSize = paginate ? pageSize : Math.max(sorted.length, 1);
  const totalPages = Math.ceil(sorted.length / effectivePageSize);
  const page = Math.max(0, Math.min(storedPage, Math.max(0, totalPages - 1)));
  if (storedPage !== page) setPage(page);
  const paged = sorted.slice(page * effectivePageSize, (page + 1) * effectivePageSize);

  function handleSort(key: string) {
    if (sortKey === key) {
      setSortDir((d) => (d === 'asc' ? 'desc' : 'asc'));
    } else {
      setSortKey(key);
      setSortDir('asc');
    }
    setPage(0);
  }

  function isSortable(col: Column<T>): boolean {
    return sortable && col.sortable !== false;
  }

  function ariaSort(col: Column<T>): 'ascending' | 'descending' | 'none' | undefined {
    if (!isSortable(col)) return undefined;
    if (sortKey !== col.key) return 'none';
    return sortDir === 'asc' ? 'ascending' : 'descending';
  }

  return (
    <div>
      {searchKeys.length > 0 && (
        <div className="relative mb-4">
          <Search className="absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-ink-3" aria-hidden="true" />
          <input
            type="search"
            aria-label={searchPlaceholder}
            placeholder={searchPlaceholder}
            value={search}
            onChange={(e) => {
              setSearch(e.target.value);
              setPage(0);
            }}
            className="field w-full max-w-md pl-9"
          />
        </div>
      )}

      <div className="card relative overflow-x-auto">
        <table className="ledger">
          {caption ? <caption className="sr-only">{caption}</caption> : null}
          <thead>
            <tr>
              {columns.map((col) => (
                <th key={col.key} scope="col" aria-sort={ariaSort(col)}>
                  {isSortable(col) ? (
                    <button
                      type="button"
                      onClick={() => handleSort(col.key)}
                      className="-mx-1 inline-flex items-center gap-1 rounded px-1 py-1 uppercase hover:text-ink"
                    >
                      {col.header}
                      {sortKey !== col.key ? (
                        <ChevronsUpDown className="w-3 h-3 opacity-40" aria-hidden="true" />
                      ) : sortDir === 'asc' ? (
                        <ChevronUp className="w-3 h-3" aria-hidden="true" />
                      ) : (
                        <ChevronDown className="w-3 h-3" aria-hidden="true" />
                      )}
                    </button>
                  ) : (
                    col.header
                  )}
                </th>
              ))}
            </tr>
          </thead>
          <tbody>
            {paged.length === 0 ? (
              <tr>
                <td colSpan={columns.length} className="py-10 text-center text-sm text-ink-3">
                  {emptyText}
                </td>
              </tr>
            ) : (
              paged.map((row, i) => (
                <tr key={getRowKey ? getRowKey(row, i) : i}>
                  {columns.map((col, columnIndex) => {
                    const content = col.render
                      ? col.render(row)
                      : (row[col.key] as React.ReactNode) ?? '—';
                    return (
                      <td key={col.key}>
                        {rowHref && columnIndex === 0 ? (
                          <Link
                            href={rowHref(row)}
                            className="link"
                          >
                            {content}
                          </Link>
                        ) : (
                          content
                        )}
                      </td>
                    );
                  })}
                </tr>
              ))
            )}
          </tbody>
        </table>
      </div>

      {paginate && totalPages > 1 && (
        <div className="mt-4 flex flex-wrap items-center justify-between gap-3 text-sm text-ink-2">
          <span className="num">
            Showing {page * effectivePageSize + 1}–
            {Math.min((page + 1) * effectivePageSize, sorted.length)} of {sorted.length}
          </span>
          <div className="flex gap-2">
            <button
              type="button"
              onClick={() => setPage((p) => Math.max(0, p - 1))}
              disabled={page === 0}
              className="btn-quiet min-h-9 px-3"
            >
              Previous
            </button>
            <button
              type="button"
              onClick={() => setPage((p) => Math.min(totalPages - 1, p + 1))}
              disabled={page >= totalPages - 1}
              className="btn-quiet min-h-9 px-3"
            >
              Next
            </button>
          </div>
        </div>
      )}
    </div>
  );
}
