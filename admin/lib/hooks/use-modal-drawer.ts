// SPDX-License-Identifier: MIT
'use client';

import { useLayoutEffect, type RefObject } from 'react';

function isolateBackground(drawer: HTMLElement, backdrop: HTMLElement | null): () => void {
  const isolated = new Map<HTMLElement, boolean>();
  for (let node: HTMLElement | null = drawer; node?.parentElement; node = node.parentElement) {
    for (const sibling of node.parentElement.children) {
      if (sibling instanceof HTMLElement && sibling !== node && sibling !== backdrop) {
        isolated.set(sibling, sibling.inert);
        sibling.inert = true;
      }
    }
    if (node.parentElement === document.body) break;
  }
  return () => { for (const [node, wasInert] of isolated) node.inert = wasInert; };
}

/** Owns isolation and focus for the mobile drawer, from open through cleanup. */
export function useModalDrawer(
  active: boolean,
  drawerRef: RefObject<HTMLElement | null>,
  triggerRef: RefObject<HTMLElement | null>,
  backdropRef: RefObject<HTMLElement | null>,
  close: () => void,
) {
  useLayoutEffect(() => {
    const candidate = drawerRef.current;
    if (!active || !candidate) return;
    const drawer: HTMLElement = candidate;
    const restoreBackground = isolateBackground(drawer, backdropRef.current);
    const trigger = triggerRef.current;
    const overflow = document.body.style.overflow;
    document.body.style.overflow = 'hidden';
    const focusable = () => Array.from(drawer.querySelectorAll<HTMLElement>(
      'a[href], button, input, select, textarea, [tabindex]',
    )).filter(node => node.tabIndex >= 0 && !node.matches(':disabled')
      && !node.closest('[inert]') && node.getClientRects().length > 0);
    const focusFirst = () => {
      const current = drawer.querySelector<HTMLElement>('a[aria-current="page"]');
      (current && current.getClientRects().length ? current : focusable()[0] ?? drawer).focus();
    };
    function onKey(event: KeyboardEvent) {
      if (event.key === 'Escape') {
        event.preventDefault();
        close();
      } else if (event.key === 'Tab') {
        const nodes = focusable();
        const first = nodes[0] ?? drawer;
        const last = nodes[nodes.length - 1] ?? drawer;
        if (event.shiftKey && (document.activeElement === first || !drawer.contains(document.activeElement))) {
          event.preventDefault(); last.focus();
        } else if (!event.shiftKey && (document.activeElement === last || !drawer.contains(document.activeElement))) {
          event.preventDefault(); first.focus();
        }
      }
    }
    function onFocus(event: FocusEvent) {
      if (event.target instanceof Node && !drawer.contains(event.target)) focusFirst();
    }
    document.addEventListener('keydown', onKey);
    document.addEventListener('focusin', onFocus);
    focusFirst();
    return () => {
      document.removeEventListener('keydown', onKey);
      document.removeEventListener('focusin', onFocus);
      restoreBackground();
      document.body.style.overflow = overflow;
      const fallback = document.querySelector<HTMLElement>('main');
      if (trigger?.isConnected && trigger.getClientRects().length) trigger.focus();
      else if (drawer.isConnected && drawer.getClientRects().length) focusFirst();
      else fallback?.focus();
    };
  }, [active, drawerRef, triggerRef, backdropRef, close]);
}
