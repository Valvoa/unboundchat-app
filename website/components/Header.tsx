// SPDX-License-Identifier: MIT
'use client';

import { Menu, X } from 'lucide-react';
import { useEffect, useState } from 'react';
import { useScrolledPast } from '@/lib/useBrowser';

const links = [
  { href: '#agent', label: 'Agent' },
  { href: '#connect', label: 'How it connects' },
  { href: '#privacy', label: 'Privacy' },
  { href: '#plans', label: 'Plans' },
  { href: '/connector/', label: 'Setup guide' },
  { href: '/support/', label: 'Support' },
];

export default function Header() {
  const [isMenuOpen, setIsMenuOpen] = useState(false);
  const scrolled = useScrolledPast(24);

  useEffect(() => {
    if (!isMenuOpen) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.key === 'Escape') setIsMenuOpen(false);
    };
    // The menu only exists below the lg breakpoint; widening the window closes it.
    const desktop = window.matchMedia('(min-width: 1024px)');
    const onBreakpoint = () => {
      if (desktop.matches) setIsMenuOpen(false);
    };
    // Keep focus and assistive tech inside the menu while it covers the page.
    const covered = [document.getElementById('main'), document.querySelector('body > footer')];
    covered.forEach((node) => node?.setAttribute('inert', ''));
    document.body.style.overflow = 'hidden';
    window.addEventListener('keydown', onKey);
    desktop.addEventListener('change', onBreakpoint);
    return () => {
      covered.forEach((node) => node?.removeAttribute('inert'));
      document.body.style.overflow = '';
      window.removeEventListener('keydown', onKey);
      desktop.removeEventListener('change', onBreakpoint);
    };
  }, [isMenuOpen]);

  return (
    <header className="relative z-50 flex h-[84px] justify-center border-b border-white/[0.06] px-6">
      <div
        className={`flex w-full max-w-[1280px] items-center justify-between gap-6 border px-0 py-2 transition-all duration-500 ${
          scrolled
            ? 'border-white/10 bg-[#04060b]/75 shadow-[0_10px_40px_rgba(0,0,0,0.45)] backdrop-blur-xl'
            : 'border-transparent bg-transparent'
        }`}
      >
        <a href="#top" className="flex min-h-11 items-center gap-2.5" aria-label="UnboundChat home">
          {/* eslint-disable-next-line @next/next/no-img-element */}
          <img src="/logo.svg" alt="" width={34} height={34} className="h-[34px] w-[34px]" />
          <span className="text-lg font-semibold tracking-tight text-white">UnboundChat</span>
        </a>

        <nav aria-label="Main" className="hidden items-center gap-1 lg:flex">
          {links.map((link) => (
            <a
              key={link.href}
              href={link.href}
              className={`inline-flex min-h-11 items-center rounded-full px-3.5 py-2 text-[15px] transition-colors hover:bg-white/5 hover:text-white ${link.href === '/connector/' ? 'text-brand-cyan' : 'text-white/65'}`}
            >
              {link.label}
            </a>
          ))}
        </nav>

        <div className="flex items-center gap-2">
          <a
            href="#download"
            className="hidden min-h-11 items-center gap-2 rounded-full bg-brand-cyan px-4 py-2 text-sm font-semibold text-[#04060b] transition-transform hover:-translate-y-0.5 sm:inline-flex"
          >
            Download
          </a>
          <button
            type="button"
            className="rounded-full p-2.5 text-white lg:hidden"
            aria-expanded={isMenuOpen}
            aria-controls="mobile-menu"
            aria-label={isMenuOpen ? 'Close menu' : 'Open menu'}
            onClick={() => setIsMenuOpen((open) => !open)}
          >
            {isMenuOpen ? <X className="h-6 w-6" aria-hidden="true" /> : <Menu className="h-6 w-6" aria-hidden="true" />}
          </button>
        </div>
      </div>

      {isMenuOpen && (
        <nav
          id="mobile-menu"
          aria-label="Mobile"
          className="fixed inset-x-0 bottom-0 top-[84px] z-40 flex flex-col justify-between overflow-y-auto bg-[#04060b]/95 px-8 pb-10 pt-8 backdrop-blur-2xl lg:hidden"
        >
          <ol className="space-y-1">
            {[...links, { href: '#download', label: 'Download' }].map((link, index) => (
              <li key={link.href}>
                <a
                  href={link.href}
                  onClick={() => setIsMenuOpen(false)}
                  className="group flex items-baseline gap-4 border-b border-white/10 py-4"
                >
                  <span className="font-code text-xs text-brand-cyan">0{index + 1}</span>
                  <span className={`font-display text-[clamp(2rem,8vw,3rem)] transition-colors group-hover:text-brand-cyan ${link.href === '/connector/' ? 'text-brand-cyan' : 'text-white'}`}>
                    {link.label}
                  </span>
                </a>
              </li>
            ))}
          </ol>
          <p className="mt-10 text-sm text-white/40">A private app for your own AI agent.</p>
        </nav>
      )}
    </header>
  );
}
