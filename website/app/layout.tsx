// SPDX-License-Identifier: MIT
import type { Metadata, Viewport } from 'next';
import localFont from 'next/font/local';
import RedditPixel from '@/components/RedditPixel';
import './globals.css';

const inter = localFont({
  src: './fonts/InterVariable.woff2',
  weight: '100 900',
  style: 'normal',
  display: 'swap',
  variable: '--font-sans',
});

const instrumentSerif = localFont({
  src: './fonts/InstrumentSerif-Regular.ttf',
  weight: '400',
  style: 'normal',
  display: 'swap',
  variable: '--font-display',
});

const description =
  'A private app for talking to your own AI agent on your own server — Hermes or OpenClaw. End-to-end encrypted, no account needed. Android, Windows and Linux.';

export const metadata: Metadata = {
  metadataBase: new URL('https://unboundchat.net'),
  title: 'UnboundChat — Your own AI agent, in your pocket',
  description,
  keywords: ['AI agent', 'Hermes', 'OpenClaw', 'self-hosted', 'end-to-end encryption', 'privacy', 'Android', 'Windows', 'Linux'],
  authors: [{ name: 'UnboundChat' }],
  openGraph: {
    title: 'UnboundChat — Your own AI agent, in your pocket',
    description,
    url: 'https://unboundchat.net',
    siteName: 'UnboundChat',
    type: 'website',
  },
  twitter: {
    card: 'summary_large_image',
    title: 'UnboundChat — Your own AI agent, in your pocket',
    description,
  },
};

export const viewport: Viewport = {
  themeColor: '#04060b',
  colorScheme: 'dark',
};

// Marks the document as script-enabled before first paint, so scroll reveals
// can start hidden without hiding content from visitors who block scripts.
const scriptFlag = "document.documentElement.classList.add('js')";

export default function RootLayout({
  children,
}: {
  children: React.ReactNode;
}) {
  return (
    // The inline script adds the `js` class before hydration, so the class list differs by design.
    <html lang="en" className={`scroll-smooth ${inter.variable} ${instrumentSerif.variable}`} suppressHydrationWarning>
      <head>
        <script dangerouslySetInnerHTML={{ __html: scriptFlag }} />
        <link rel="icon" href="/icon.png" />
        <link rel="apple-touch-icon" href="/icon.png" />
      </head>
      <body className={`${inter.className} gradient-bg text-white antialiased`}>
        <RedditPixel />
        {children}
      </body>
    </html>
  );
}
