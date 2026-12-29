// SPDX-License-Identifier: MIT
'use client';

import { ArrowDownToLine, Check, Copy, ExternalLink } from 'lucide-react';
import { useRef, useState, type KeyboardEvent, type ReactNode } from 'react';
import type { PlatformId } from '@/lib/platform';
import { useHydrated, usePlatform } from '@/lib/useBrowser';
import {
  LINUX_DOWNLOADS,
  type LinuxRelease,
  ANDROID_RELEASE,
  STORE_LINKS,
  formatMebibytes,
  linuxDownloadUrl,
  directDownloadUrl,
  linuxInstallCommand,
  linuxVerifyCommand,
} from '@/lib/releases';
import { trackRedditConversion } from './RedditPixel';
import Reveal from './Reveal';

export const DIRECT_BUILD_NOTE =
  "Files from this page don't add the safety instruction the app stores require. Your AI provider's own rules still apply.";

type DownloadPlatform = Extract<PlatformId, 'android' | 'windows' | 'linux'>;

const tabs: { id: DownloadPlatform; label: string }[] = [
  { id: 'android', label: 'Android' },
  { id: 'windows', label: 'Windows' },
  { id: 'linux', label: 'Linux' },
];

function openStore(url: string) {
  trackRedditConversion('Lead');
  setTimeout(() => {
    window.open(url, '_blank', 'noopener,noreferrer');
  }, 300);
}

function CopyLine({ label, command }: { label: string; command: string }) {
  const [copied, setCopied] = useState(false);
  const copy = async () => {
    try {
      await navigator.clipboard.writeText(command);
      setCopied(true);
      setTimeout(() => setCopied(false), 1800);
    } catch {
      setCopied(false);
    }
  };
  return (
    <div className="group">
      <p className="font-code text-[11px] text-white/35"># {label}</p>
      <div className="mt-1 flex items-start gap-3">
        <span className="font-code select-none text-brand-cyan">$</span>
        <code className="font-code min-w-0 flex-1 break-all text-[13px] leading-relaxed text-white/85">{command}</code>
        <button
          type="button"
          onClick={copy}
          aria-label={copied ? 'Copied' : `Copy: ${label}`}
          className="flex min-h-11 min-w-11 shrink-0 items-center justify-center rounded-md p-1.5 text-white/40 transition-colors hover:bg-white/10 hover:text-white"
        >
          {copied ? <Check className="h-4 w-4 text-brand-cyan" aria-hidden="true" /> : <Copy className="h-4 w-4" aria-hidden="true" />}
        </button>
      </div>
    </div>
  );
}

function Fact({ term, children }: { term: string; children: ReactNode }) {
  return (
    <div className="flex justify-between gap-4 border-b border-white/5 py-2.5 text-sm">
      <dt className="text-white/40">{term}</dt>
      <dd className="text-right text-white/80">{children}</dd>
    </div>
  );
}

function DirectBuildNote({ className = '' }: { className?: string }) {
  return <p className={`mt-5 max-w-lg text-sm leading-relaxed text-white/60 ${className}`.trim()}>{DIRECT_BUILD_NOTE}</p>;
}

function AndroidPanel() {
  const release = ANDROID_RELEASE;
  const released = new Date(`${release.releasedOn}T12:00:00Z`).toLocaleDateString('en-GB', { day: 'numeric', month: 'numeric', year: 'numeric', timeZone: 'UTC' });
  return (
    <div className="grid gap-7 lg:grid-cols-2">
      <div className="rounded-[28px] border border-white/10 bg-[#0a101c] p-6 lg:p-9">
        <h3 className="font-display text-[clamp(2.5rem,3.62vw,3.25rem)] leading-none">UnboundChat for Android</h3>
        <p className="mt-3.5 leading-relaxed text-white/60">From Google Play, or as a signed file straight from us.</p>
        <div className="mt-7 flex flex-wrap gap-3">
          <a href={STORE_LINKS.android} target="_blank" rel="noopener noreferrer" onClick={(event) => { event.preventDefault(); openStore(STORE_LINKS.android); }} className="inline-flex min-h-11 items-center rounded-full bg-brand-cyan px-7 py-3.5 font-semibold text-brand-ink">Get it on Google Play</a>
          {release.available && <a href={directDownloadUrl('android', release)} download onClick={() => trackRedditConversion('Lead')} className="inline-flex min-h-11 items-center rounded-full border border-white/20 px-5 py-3.5 font-semibold text-white/80">Download APK</a>}
        </div>
        {release.available && <DirectBuildNote />}
      </div>
      <dl className="min-w-0 rounded-[28px] border border-white/10 bg-[#0a101c] p-6 lg:p-9">
        <Fact term="Needs">Android 7.0 or later</Fact>
        <Fact term="Version">{release.version} (build {release.buildNumber})</Fact>
        <Fact term="Released">{released}</Fact>
        <Fact term="Size">{formatMebibytes(release.sizeBytes)}</Fact>
        <Fact term="SHA-256"><span className="font-code block break-all text-xs">{release.sha256}</span></Fact>
      </dl>
    </div>
  );
}

export function LinuxPackagePanel({ release, label }: { release: LinuxRelease; label: string }) {
  const released = new Date(`${release.releasedOn}T12:00:00Z`).toLocaleDateString('en-GB', {
    day: 'numeric',
    month: 'long',
    year: 'numeric',
    timeZone: 'UTC',
  });
  return (
    <div className="grid gap-7 lg:grid-cols-2">
      <div className="min-w-0 rounded-[28px] border border-white/10 bg-[#0a101c] p-6 lg:p-9">
        <h3 className="font-display text-[clamp(2.5rem,3.62vw,3.25rem)] leading-none">UnboundChat for Linux</h3>
        <p className="mt-4 leading-relaxed text-white/60">
          A native desktop app packaged for Linux. It ships its own sandboxed Chromium for the agent&apos;s
          browser and reads replies aloud offline with Speech Dispatcher and eSpeak NG.
        </p>
        {release.available && <a
          href={linuxDownloadUrl(release)}
          download
          onClick={() => trackRedditConversion('Lead')}
          className="mt-8 inline-flex items-center gap-3 rounded-full bg-brand-cyan py-3.5 pl-6 pr-7 font-semibold text-[#04060b] transition-transform hover:-translate-y-0.5"
        >
          <ArrowDownToLine className="h-5 w-5" aria-hidden="true" />
          {label} · {formatMebibytes(release.sizeBytes)}
        </a>}
        <dl className="mt-8">
          <Fact term="Version">
            {release.version} <span className="text-white/40">(build {release.buildNumber})</span>
          </Fact>
          <Fact term="Released">{released}</Fact>
          <Fact term="Needs">{release.minimumOs}, 64-bit x86</Fact>
          {release.installedSizeMiB !== undefined && <Fact term="Installed size">about {Math.round(release.installedSizeMiB)} MB</Fact>}
          <Fact term="App lock">PIN (no fingerprint unlock on Linux)</Fact>
        </dl>
      </div>

      <div className="flex flex-col overflow-hidden rounded-3xl border border-white/10 bg-[#05080f]">
        <div className="flex items-center gap-2 border-b border-white/5 px-5 py-3">
          <span className="h-2.5 w-2.5 rounded-full bg-[#ff5f57]/70" />
          <span className="h-2.5 w-2.5 rounded-full bg-[#febc2e]/70" />
          <span className="h-2.5 w-2.5 rounded-full bg-[#28c840]/70" />
          <span className="font-code ml-3 text-xs text-white/35">~/Downloads</span>
        </div>
        <div className="flex-1 space-y-6 p-6">
          <CopyLine label="1. check the file is the one we published" command={linuxVerifyCommand(release)} />
          <CopyLine label={release.fileName.endsWith('.AppImage') ? '2. make executable and run' : '2. install it, with its dependencies'} command={linuxInstallCommand(release)} />
          <div>
            <p className="font-code text-[11px] text-white/35"># 3. {release.fileName.endsWith('.AppImage') ? 'keep the file to launch UnboundChat again' : 'open UnboundChat from your app menu'}</p>
            <p className="font-code mt-1 text-[13px] text-brand-cyan">
              <span className="select-none">✓ </span>ready
            </p>
          </div>
        </div>
        <p className="border-t border-white/5 px-6 py-4 text-xs leading-relaxed text-white/40">
          To update, download the newer file in the same format and install it the same way. Your chats and settings stay where they are.
        </p>
      </div>
    </div>
  );
}

function StorePanel({
  title,
  body,
  requirement,
  button,
  url,
  note,
}: {
  title: string;
  body: string;
  requirement: string;
  button: string;
  url: string;
  note: string;
}) {
  return (
    <div className="grid items-stretch gap-7 lg:grid-cols-2">
      <div className="min-w-0 rounded-[28px] border border-white/10 bg-[#0a101c] p-6 lg:p-9">
        <h3 className="font-display text-[clamp(2.5rem,3.62vw,3.25rem)] leading-none">{title}</h3>
        <p className="mt-4 max-w-lg leading-relaxed text-white/60">{body}</p>
        <a
          href={url}
          target="_blank"
          rel="noopener noreferrer"
          onClick={(event) => {
            event.preventDefault();
            openStore(url);
          }}
          className="mt-8 inline-flex items-center gap-3 rounded-full bg-brand-cyan py-3.5 pl-7 pr-6 font-semibold text-[#04060b] transition-transform hover:-translate-y-0.5"
        >
          {button}
          <ExternalLink className="h-4 w-4" aria-hidden="true" />
        </a>
      </div>
      <dl className="rounded-[28px] border border-white/10 bg-[#0a101c] p-6 lg:p-9">
        <Fact term="Needs">{requirement}</Fact>
        <Fact term="Updates">{note}</Fact>
        <Fact term="Price">Free download, optional Pro</Fact>
      </dl>
    </div>
  );
}

export default function Download() {
  const detected = usePlatform();
  const enhanced = useHydrated();
  const [chosen, setActive] = useState<DownloadPlatform | null>(null);
  const supportedDetected = detected === 'android' || detected === 'windows' || detected === 'linux' ? detected : null;
  const active: DownloadPlatform = chosen ?? supportedDetected ?? 'android';
  const tabRefs = useRef<Record<string, HTMLButtonElement | null>>({});

  const onKeyDown = (event: KeyboardEvent<HTMLButtonElement>, index: number) => {
    const last = tabs.length - 1;
    const next =
      event.key === 'ArrowRight' ? (index === last ? 0 : index + 1)
      : event.key === 'ArrowLeft' ? (index === 0 ? last : index - 1)
      : event.key === 'Home' ? 0
      : event.key === 'End' ? last
      : null;
    if (next === null) return;
    event.preventDefault();
    setActive(tabs[next].id);
    tabRefs.current[tabs[next].id]?.focus();
  };

  return (
    <section id="download" className="relative overflow-hidden border-t border-white/[0.06] px-6 py-32">
      <div aria-hidden="true" className="pixel-field absolute inset-0 -z-10 opacity-60" />
      <div className="mx-auto max-w-[1280px]">
        <Reveal className="flex flex-wrap items-end justify-between gap-6">
          <h2 className="font-display text-[clamp(4rem,6.95vw,6.25rem)] leading-[0.95]">
            Pick your
            <br />
            <span className="gradient-text">ground.</span>
          </h2>
        </Reveal>

        <Reveal delay={0.1} className="mt-[50px]">
          {enhanced && <div role="tablist" aria-label="Platforms" className="flex flex-wrap gap-2.5">
            {tabs.map((tab, index) => {
              const selected = tab.id === active;
              return (
                <button
                  key={tab.id}
                  ref={(node) => {
                    tabRefs.current[tab.id] = node;
                  }}
                  role="tab"
                  type="button"
                  id={`tab-${tab.id}`}
                  aria-selected={selected}
                  aria-controls={`panel-${tab.id}`}
                  tabIndex={selected ? 0 : -1}
                  onClick={() => setActive(tab.id)}
                  onKeyDown={(event) => onKeyDown(event, index)}
                  className={`relative flex min-h-11 shrink-0 items-center gap-2.5 rounded-full border border-white/10 px-[22px] py-[11px] text-[15px] font-medium transition-colors ${
                    selected ? 'bg-white text-brand-ink' : 'text-white/45 hover:text-white/80'
                  }`}
                >
                  {tab.label}
                  {detected === tab.id && <span className="sr-only">(your device)</span>}
                </button>
              );
            })}
          </div>}

          {tabs.map((tab) => (
            <div
              key={tab.id}
              role={enhanced ? 'tabpanel' : undefined}
              id={`panel-${tab.id}`}
              aria-labelledby={enhanced ? `tab-${tab.id}` : undefined}
              hidden={enhanced && tab.id !== active}
              tabIndex={enhanced ? 0 : undefined}
              className="mt-[26px]"
            >
              {tab.id === 'linux' && (
                <>
                  <DirectBuildNote className="mb-6" />
                  {LINUX_DOWNLOADS.filter(({ release }) => release.available).map(({ release, label }) => <LinuxPackagePanel key={release.fileName} release={release} label={label} />)}
                </>
              )}
              {tab.id === 'windows' && (
                <StorePanel
                  title="UnboundChat for Windows"
                  body="A native Windows app from the Microsoft Store, with tray support, keyboard shortcuts, and Windows Hello for app lock."
                  requirement="Windows 10 or 11"
                  button="Get it from Microsoft Store"
                  url={STORE_LINKS.windows}
                  note="Automatic, through the Store"
                />
              )}
              {tab.id === 'android' && <AndroidPanel />}
            </div>
          ))}
        </Reveal>
        <p className="mt-[22px] text-[15px] text-white/45">iPhone, iPad and Mac come later.</p>
      </div>
    </section>
  );
}
