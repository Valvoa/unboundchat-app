// SPDX-License-Identifier: MIT
import type { Metadata, Viewport } from 'next';
import { cookies } from 'next/headers';
import { connection } from 'next/server';
import localFont from 'next/font/local';
import { THEME_COOKIE, readThemePreference } from '@/lib/theme';
import './globals.css';

const sans = localFont({
  src: './fonts/InterVariable.woff2',
  weight: '100 900',
  variable: '--font-sans',
  display: 'swap',
});
const display = localFont({
  src: [
    { path: './fonts/InstrumentSerif-Regular.ttf', weight: '400', style: 'normal' },
    { path: './fonts/InstrumentSerif-Italic.ttf', weight: '400', style: 'italic' },
  ],
  variable: '--font-display',
  display: 'swap',
});
const mono = localFont({
  src: './fonts/JetBrainsMono-Variable.ttf',
  weight: '100 800',
  variable: '--font-mono',
  display: 'swap',
});

export const metadata: Metadata = {
  title: 'UnboundChat Console',
  description: 'Owner console for UnboundChat',
  icons: { icon: '/brand/logo.svg' },
};

export const viewport: Viewport = {
  themeColor: [
    { media: '(prefers-color-scheme: light)', color: '#f4f2ec' },
    { media: '(prefers-color-scheme: dark)', color: '#090c11' },
  ],
};

export default async function RootLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  await connection();
  // The theme preference lives in a cookie so the server renders the right
  // theme on the first paint without an inline script. "system" leaves the
  // attribute off and CSS follows prefers-color-scheme.
  const preference = readThemePreference((await cookies()).get(THEME_COOKIE)?.value);
  return (
    <html
      lang="en"
      data-theme={preference === 'system' ? undefined : preference}
      className={`${sans.variable} ${display.variable} ${mono.variable}`}
    >
      <body>{children}</body>
    </html>
  );
}
