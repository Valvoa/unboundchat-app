// SPDX-License-Identifier: MIT
/** @type {import('tailwindcss').Config} */

// Every color is a CSS variable defined per theme in app/globals.css, so the
// light and dark themes are each chosen, not flipped. Markup never uses dark:.
const token = (name) => `rgb(var(--${name}) / <alpha-value>)`;

module.exports = {
  content: [
    './app/**/*.{js,ts,jsx,tsx,mdx}',
    './components/**/*.{js,ts,jsx,tsx,mdx}',
    './lib/**/*.{js,ts,jsx,tsx,mdx}',
  ],
  theme: {
    extend: {
      colors: {
        paper: token('paper'),
        surface: token('surface'),
        sunk: token('sunk'),
        raised: token('raised'),
        ink: token('ink'),
        'ink-2': token('ink-2'),
        'ink-3': token('ink-3'),
        line: token('line'),
        'line-strong': token('line-strong'),
        signal: token('signal'),
        action: token('action'),
        'signal-ink': token('signal-ink'),
        cyan: token('cyan'),
        byok: token('byok'),
        'byok-ink': token('byok-ink'),
        ok: token('ok'),
        'ok-ink': token('ok-ink'),
        warn: token('warn'),
        'warn-ink': token('warn-ink'),
        crit: token('crit'),
        'crit-ink': token('crit-ink'),
        s1: token('s1'),
        s2: token('s2'),
        s3: token('s3'),
        s4: token('s4'),
        s5: token('s5'),
        // Legacy names kept for untouched markup (confirm dialog, MFA).
        primary: token('signal'),
        accent: token('cyan'),
      },
      fontFamily: {
        sans: ['var(--font-sans)', 'system-ui', 'sans-serif'],
        display: ['var(--font-display)', 'Georgia', 'serif'],
        mono: ['var(--font-mono)', 'ui-monospace', 'monospace'],
      },
      fontSize: {
        micro: ['0.6875rem', { lineHeight: '1rem', letterSpacing: '0.04em' }],
      },
      borderRadius: {
        card: '14px',
      },
      boxShadow: {
        lift: '0 1px 0 rgb(var(--shadow) / 0.04), 0 8px 24px -12px rgb(var(--shadow) / 0.18)',
        pop: '0 12px 40px -12px rgb(var(--shadow) / 0.35)',
      },
      keyframes: {
        rise: { from: { opacity: '0', transform: 'translateY(6px)' }, to: { opacity: '1', transform: 'none' } },
        shimmer: { from: { backgroundPosition: '200% 0' }, to: { backgroundPosition: '-200% 0' } },
        sweep: { from: { transform: 'translateX(-100%)' }, to: { transform: 'translateX(250%)' } },
        breathe: { '0%, 100%': { opacity: '1' }, '50%': { opacity: '0.35' } },
      },
      animation: {
        rise: 'rise 420ms cubic-bezier(0.2, 0.7, 0.2, 1) both',
        shimmer: 'shimmer 1.6s linear infinite',
        sweep: 'sweep 1.1s cubic-bezier(0.4, 0, 0.2, 1) infinite',
        breathe: 'breathe 2.4s ease-in-out infinite',
      },
    },
  },
  plugins: [],
};
