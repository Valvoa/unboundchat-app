// SPDX-License-Identifier: MIT
'use client';

import { useCallback, useEffect, useRef, useState } from 'react';
import Link from 'next/link';
import { useModalDrawer } from '@/lib/hooks/use-modal-drawer';
import { usePathname, useRouter } from 'next/navigation';
import { createBrowserSupabase } from '@/lib/supabase/client';
import ThemeSwitch from '@/components/ui/theme-switch';
import { type ThemePreference, rememberRail } from '@/lib/theme';
import {
  Activity,
  BarChart3,
  Bug,
  ClipboardList,
  CreditCard,
  Filter,
  Gauge,
  Gift,
  HeartPulse,
  LifeBuoy,
  LogOut,
  Menu,
  PanelLeftClose,
  PanelLeftOpen,
  ScrollText,
  Users,
  Wallet,
  X,
} from 'lucide-react';

interface NavItem {
  href: string;
  label: string;
  icon: typeof Gauge;
}

export const NAV_GROUPS: { label: string; items: NavItem[] }[] = [
  { label: 'Pulse', items: [{ href: '/dashboard', label: 'Overview', icon: Gauge }] },
  {
    label: 'People',
    items: [
      { href: '/dashboard/users', label: 'Users', icon: Users },
      { href: '/dashboard/activity', label: 'Activity & retention', icon: Activity },
      { href: '/dashboard/funnel', label: 'Funnel', icon: Filter },
    ],
  },
  {
    label: 'Money',
    items: [
      { href: '/dashboard/subscriptions', label: 'Subscriptions', icon: CreditCard },
      { href: '/dashboard/costs', label: 'Costs', icon: Wallet },
      { href: '/dashboard/promo', label: 'Promo', icon: Gift },
    ],
  },
  { label: 'Product', items: [{ href: '/dashboard/features', label: 'Features', icon: BarChart3 }] },
  {
    label: 'Reliability',
    items: [
      { href: '/dashboard/crashes', label: 'Crashes & errors', icon: Bug },
      { href: '/dashboard/logs', label: 'Logs', icon: ScrollText },
      { href: '/dashboard/health', label: 'Sync & telemetry', icon: HeartPulse },
    ],
  },
  {
    label: 'Care',
    items: [
      { href: '/dashboard/support', label: 'Support', icon: LifeBuoy },
      { href: '/dashboard/operations', label: 'Operations', icon: ClipboardList },
    ],
  },
];

function isActive(pathname: string, href: string): boolean {
  return href === '/dashboard' ? pathname === '/dashboard' : pathname.startsWith(href);
}

function Brand({ compact = false }: { compact?: boolean }) {
  return (
    <Link href="/dashboard" aria-label={compact ? 'Unbound owner console, overview' : undefined} className="group flex min-h-11 min-w-0 max-w-full flex-wrap items-center gap-2.5 rounded-lg md:min-h-0 md:flex-nowrap">
      {/* The real product mark; transparent, no plate. */}
      {/* eslint-disable-next-line @next/next/no-img-element */}
      <img src="/brand/logo.svg" alt="" width={34} height={34} className="h-[34px] w-[34px]" />
      <span className={`flex flex-col leading-none ${compact ? 'md:hidden' : ''}`}>
        <span className="font-display text-[1.45rem] leading-none text-ink">Unbound</span>
        <span className="mt-1 font-mono text-[10px] uppercase tracking-[0.18em] text-ink-3">Owner console</span>
      </span>
    </Link>
  );
}

export default function Sidebar({ theme, railCollapsed = false }: { theme: ThemePreference; railCollapsed?: boolean }) {
  const pathname = usePathname();
  // Desktop only: the rail collapses to icons. The phone drawer always shows labels.
  const [collapsed, setCollapsed] = useState(railCollapsed);
  const c = (whenCollapsed: string, otherwise = '') => (collapsed ? whenCollapsed : otherwise);

  function toggleRail() {
    setCollapsed((value) => {
      rememberRail(!value);
      return !value;
    });
  }

  const router = useRouter();
  const [open, setOpen] = useState(false);
  const [signOutError, setSignOutError] = useState(false);
  const drawerRef = useRef<HTMLElement>(null);
  const toggleRef = useRef<HTMLButtonElement>(null);

  const backdropRef = useRef<HTMLButtonElement>(null);
  const [desktop, setDesktop] = useState(false);
  const closeDrawer = useCallback(() => setOpen(false), []);
  useEffect(() => {
    const media = window.matchMedia('(min-width: 768px)');
    const update = () => {
      setDesktop(media.matches);
      if (media.matches) setOpen(false);
    };
    update();
    media.addEventListener('change', update);
    return () => media.removeEventListener('change', update);
  }, []);
  const modal = open && !desktop;
  useModalDrawer(modal, drawerRef, toggleRef, backdropRef, closeDrawer);

  async function handleSignOut() {
    setSignOutError(false);
    try {
      const supabase = createBrowserSupabase();
      const { error } = await supabase.auth.signOut();
      if (error) {
        setSignOutError(true);
        return;
      }
      router.push('/login');
      router.refresh();
    } catch {
      setSignOutError(true);
    }
  }

  const current = NAV_GROUPS.flatMap((group) => group.items).find((item) => isActive(pathname, item.href));

  return (
    <>
      <div className="sticky top-0 z-30 flex items-center justify-between border-b border-line bg-paper/85 px-4 py-2.5 backdrop-blur-md md:hidden">
        <Brand />
        <div className="flex items-center gap-2">
          {current ? <span className="hidden text-xs text-ink-3 min-[420px]:inline">{current.label}</span> : null}
          <button
            ref={toggleRef}
            type="button"
            aria-expanded={open}
            aria-controls="admin-sidebar"
            onClick={() => setOpen((value) => !value)}
            className="inline-flex min-h-11 min-w-11 items-center justify-center rounded-lg border border-line bg-surface text-ink"
          >
            {open ? <X className="h-5 w-5" aria-hidden="true" /> : <Menu className="h-5 w-5" aria-hidden="true" />}
            <span className="sr-only">{open ? 'Close navigation' : 'Open navigation'}</span>
          </button>
        </div>
      </div>
      {modal ? (
        <button
          ref={backdropRef}
          type="button"
          tabIndex={-1}
          aria-hidden="true"
          onClick={() => setOpen(false)}
          className="fixed inset-0 z-30 bg-black/40 backdrop-blur-[1px] md:hidden"
        />
      ) : null}
      {/* The rail's tint spans the full page height; the rail itself sticks. */}
      <div className={`md:shrink-0 md:border-r md:border-line md:bg-sunk/50 md:transition-[width] md:duration-200 ${c('md:w-[76px]', 'md:w-[260px]')}`}>
      <aside
        id="admin-sidebar"
        ref={drawerRef}
        tabIndex={-1}
        role={modal ? 'dialog' : undefined}
        aria-modal={modal ? true : undefined}
        aria-label={modal ? 'Admin navigation' : undefined}
        data-collapsed={collapsed ? 'true' : 'false'}
        className={`fixed bottom-0 left-0 top-0 z-40 w-[260px] flex-col border-r border-line bg-paper md:sticky md:z-auto md:flex md:h-screen md:w-full md:shrink-0 md:border-r-0 md:bg-transparent ${open ? 'flex animate-rise shadow-pop' : 'hidden'}`}
      >
        <div className={`flex flex-wrap items-start justify-between gap-2 pb-2 pt-5 md:flex-nowrap md:gap-0 ${c('px-5 md:flex-col md:items-center md:gap-3 md:px-2', 'px-5')}`}>
          <Brand compact={collapsed} />
          <button
            type="button"
            onClick={toggleRail}
            aria-expanded={!collapsed}
            aria-controls="admin-sidebar"
            title={collapsed ? 'Expand navigation' : 'Collapse navigation'}
            className="hidden min-h-9 min-w-9 items-center justify-center rounded-lg text-ink-3 hover:bg-surface hover:text-ink md:inline-flex"
          >
            {collapsed ? <PanelLeftOpen className="h-4 w-4" aria-hidden="true" /> : <PanelLeftClose className="h-4 w-4" aria-hidden="true" />}
            <span className="sr-only">{collapsed ? 'Expand navigation' : 'Collapse navigation'}</span>
          </button>
          <button
            type="button"
            onClick={() => setOpen(false)}
            className="inline-flex min-h-11 min-w-11 items-center justify-center rounded-lg text-ink-3 hover:text-ink md:hidden"
          >
            <X className="h-4 w-4" aria-hidden="true" />
            <span className="sr-only">Close navigation</span>
          </button>
        </div>

        <nav aria-label="Admin sections" className={`flex-1 overflow-y-auto pb-4 ${c('px-3 md:px-2', 'px-3')}`}>
          {NAV_GROUPS.map((group, groupIndex) => (
            <div key={group.label} className={`mt-3 first:mt-1 ${c('md:mt-2 md:border-t md:border-line md:pt-2 md:first:border-t-0 md:first:pt-0')}`}>
              <p className={`kicker mb-1 flex items-center gap-2 px-2.5 ${c('md:hidden')}`} aria-hidden="true">
                <span className="text-ink-3/70">{String(groupIndex + 1).padStart(2, '0')}</span>
                {group.label}
              </p>
              <ul className="space-y-0.5">
                {group.items.map((item) => {
                  const active = isActive(pathname, item.href);
                  return (
                    <li key={item.href}>
                      <Link
                        href={item.href}
                        aria-current={active ? 'page' : undefined}
                        title={collapsed ? item.label : undefined}
                        onClick={() => setOpen(false)}
                        className={`relative flex min-h-11 items-center md:min-h-9 gap-3 rounded-lg px-2.5 text-[13.5px] transition-colors ${c('md:min-h-10 md:justify-center md:px-0')} ${
                          active
                            ? 'bg-surface font-medium text-ink shadow-lift'
                            : 'text-ink-2 hover:bg-surface/60 hover:text-ink'
                        }`}
                      >
                        {active ? <span className={`absolute -left-3 top-2 bottom-2 w-[3px] rounded-r bg-signal ${c('md:-left-2')}`} aria-hidden="true" /> : null}
                        <item.icon className={`h-4 w-4 shrink-0 ${active ? 'text-signal-ink' : 'text-ink-3'}`} aria-hidden="true" />
                        <span className={c('md:sr-only')}>{item.label}</span>
                      </Link>
                    </li>
                  );
                })}
              </ul>
            </div>
          ))}
        </nav>

        <div className={`space-y-2 border-t border-line py-3 ${c('px-4 md:px-2', 'px-4')}`}>
          <div className={`flex flex-wrap items-center justify-between gap-2 md:flex-nowrap ${c('md:justify-center')}`}>
            <span className={`kicker ${c('md:sr-only')}`}>Theme</span>
            <ThemeSwitch initial={theme} vertical={collapsed} />
          </div>
          {signOutError ? (
            <p role="alert" className="text-xs text-crit-ink">
              Sign-out failed. Try again.
            </p>
          ) : null}
          <button
            type="button"
            onClick={handleSignOut}
            title={collapsed ? 'Sign out' : undefined}
            className={`flex min-h-11 w-full items-center md:min-h-9 gap-3 rounded-lg px-2.5 text-[13.5px] text-ink-2 transition-colors hover:bg-crit/10 hover:text-crit-ink ${c('md:justify-center md:px-0')}`}
          >
            <LogOut className="h-4 w-4 shrink-0" aria-hidden="true" />
            <span className={c('md:sr-only')}>Sign out</span>
          </button>
        </div>
      </aside>
      </div>
    </>
  );
}
