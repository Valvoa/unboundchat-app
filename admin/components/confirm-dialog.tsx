// SPDX-License-Identifier: MIT
'use client';

import { useEffect, useId, useRef } from 'react';
import type { KeyboardEvent, ReactNode } from 'react';
import { AlertTriangle } from 'lucide-react';

interface ConfirmDialogProps {
  open: boolean;
  title: string;
  message: string;
  children?: ReactNode;
  confirmLabel?: string;
  destructive?: boolean;
  busy?: boolean;
  confirmDisabled?: boolean;
  error?: ReactNode;
  onConfirm: () => void;
  onCancel: () => void;
}

const FOCUSABLE_SELECTOR = [
  'a[href]',
  'button:not([disabled])',
  'input:not([disabled])',
  'select:not([disabled])',
  'textarea:not([disabled])',
  '[tabindex]:not([tabindex="-1"])',
].join(',');

function focusableElements(dialog: HTMLDialogElement): HTMLElement[] {
  return Array.from(
    dialog.querySelectorAll<HTMLElement>(FOCUSABLE_SELECTOR)
  ).filter((element) => element.getClientRects().length > 0);
}

function trapDialogFocus(event: KeyboardEvent<HTMLDialogElement>): void {
  if (event.key !== 'Tab') return;

  const dialog = event.currentTarget;
  const elements = focusableElements(dialog);
  if (elements.length === 0) {
    event.preventDefault();
    dialog.focus();
    return;
  }

  const first = elements[0];
  const last = elements[elements.length - 1];
  if (event.shiftKey && document.activeElement === first) {
    event.preventDefault();
    last.focus();
  } else if (!event.shiftKey && document.activeElement === last) {
    event.preventDefault();
    first.focus();
  }
}

export default function ConfirmDialog({
  open,
  title,
  message,
  children,
  confirmLabel = 'Confirm',
  destructive = false,
  busy = false,
  confirmDisabled = false,
  error,
  onConfirm,
  onCancel,
}: ConfirmDialogProps) {
  const dialogRef = useRef<HTMLDialogElement>(null);
  const titleId = useId();

  useEffect(() => {
    if (!open) return;

    const dialog = dialogRef.current;
    const returnFocus =
      document.activeElement instanceof HTMLElement
        ? document.activeElement
        : null;
    if (dialog && !dialog.open) {
      dialog.showModal();
    }

    return () => {
      if (dialog?.open) dialog.close();
      returnFocus?.focus();
    };
  }, [open]);

  useEffect(() => {
    if (!open) return;

    const dialog = dialogRef.current;
    if (!dialog) return;
    if (busy) {
      dialog.focus();
    } else if (document.activeElement === dialog) {
      focusableElements(dialog)[0]?.focus();
    }
  }, [busy, open]);

  return (
    <dialog
      ref={dialogRef}
      tabIndex={-1}
      onKeyDown={trapDialogFocus}
      aria-labelledby={titleId}
      aria-busy={busy}
      onCancel={(event) => {
        event.preventDefault();
        if (!busy) onCancel();
      }}
      className="m-auto w-full max-w-md border-0 bg-transparent p-0 text-left backdrop:bg-black/50 backdrop:backdrop-blur-[2px]"
    >
      <div className="w-full max-w-md rounded-card border border-line bg-raised p-6 text-ink shadow-pop">
        <div className="flex items-start gap-3 mb-4">
          <div className={`rounded-lg p-2 ${destructive ? 'bg-crit/10' : 'bg-warn/10'}`}>
            <AlertTriangle className={`h-5 w-5 ${destructive ? 'text-crit-ink' : 'text-warn-ink'}`} aria-hidden="true" />
          </div>
          <div>
            <h3 id={titleId} className="font-display text-2xl leading-tight text-ink">{title}</h3>
            <p className="mt-1 text-sm leading-relaxed text-ink-2">{message}</p>
          </div>
        </div>
        {children && <div className="mb-4">{children}</div>}
        {error && <div className="mb-4">{error}</div>}
        <div className="flex justify-end gap-3">
          <button
            type="button"
            onClick={onCancel}
            disabled={busy}
            className="btn-quiet min-h-11 px-4"
          >
            Cancel
          </button>
          <button
            type="button"
            onClick={onConfirm}
            disabled={busy || confirmDisabled}
            aria-busy={busy}
            className={`btn min-h-11 px-4 text-white ${
              destructive
                ? 'bg-[#b42323] hover:bg-[#9c1c1c]'
                : 'bg-action hover:bg-action/90'
            }`}
          >
            {confirmLabel}
          </button>
        </div>
      </div>
    </dialog>
  );
}
