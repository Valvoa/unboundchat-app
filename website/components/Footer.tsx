// SPDX-License-Identifier: MIT
import { SOURCE_CODE_URL } from '@/lib/facts';

const columns = [
  {
    title: 'Product',
    links: [
      { href: '/#agent', label: 'Agent' },
      { href: '/#connect', label: 'How it connects' },
      { href: '/connector/', label: 'Setup guide' },
      { href: '/#plans', label: 'Plans' },
      { href: '/#download', label: 'Download' },
    ],
  },
  {
    title: 'Trust',
    links: [
      { href: '/security/', label: 'Security' },
      { href: SOURCE_CODE_URL, label: 'Source code', external: true },
      { href: '/privacy/', label: 'Privacy Policy' },
      { href: '/terms/', label: 'Terms' },
    ],
  },
  {
    title: 'Help',
    links: [
      { href: '/support/', label: 'Support & FAQ' },
      { href: '/data-deletion/', label: 'Delete data' },
    ],
  },
];

export default function Footer() {
  return (
    <footer className="relative overflow-hidden border-t border-white/10 bg-[#04060b] px-6 pt-20">
      <div className="mx-auto grid max-w-[1280px] gap-12 lg:grid-cols-[1.4fr_repeat(3,1fr)]">
        <div>
          <div className="flex items-center gap-3">
            {/* eslint-disable-next-line @next/next/no-img-element */}
            <img src="/logo.svg" alt="" width={44} height={44} className="h-11 w-11" />
            <span className="text-lg font-semibold">UnboundChat</span>
          </div>
          <p className="mt-5 max-w-xs text-sm leading-relaxed text-white/50">
            A private app for your own AI agent.
          </p>
        </div>

        {columns.map((column) => (
          <nav key={column.title} aria-label={column.title}>
            <h2 className="eyebrow text-white/35">{column.title}</h2>
            <ul className="mt-5 space-y-3">
              {column.links.map((link) => (
                <li key={link.href}>
                  <a
                    href={link.href}
                    rel={link.external ? 'noreferrer' : undefined}
                    referrerPolicy={link.external ? 'no-referrer' : undefined}
                    className={`inline-flex min-h-11 items-center text-sm transition-colors hover:text-brand-cyan ${link.href === '/connector/' ? 'text-brand-cyan' : 'text-white/70'}`}
                  >
                    {link.label}
                  </a>
                </li>
              ))}
              {column.title === 'Help' && (
                <li>
                  {/* A hard navigation: the deletion page must load without the tracking pixel. */}
                  <a href="/account-deletion/" className="inline-flex min-h-11 items-center text-sm text-white/70 transition-colors hover:text-brand-cyan">
                    Delete account
                  </a>
                </li>
              )}
            </ul>
          </nav>
        ))}
      </div>

      <p
        aria-hidden="true"
        className="font-display outline-text pointer-events-none mt-10 -mb-[0.14em] select-none text-center text-[20vw] leading-none"
      >
        UnboundChat
      </p>
    </footer>
  );
}
