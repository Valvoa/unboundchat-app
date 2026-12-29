// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import { renderToStaticMarkup } from 'react-dom/server';
import Home from './page';
import Connect from '../components/Connect';
import Download, { DIRECT_BUILD_NOTE, LinuxPackagePanel } from '../components/Download';
import Faq from '../components/Faq';
import GetStarted from '../components/GetStarted';
import OwnKey from '../components/OwnKey';
import { ANDROID_RELEASE, LINUX_RELEASE, LINUX_DOWNLOADS, directDownloadUrl, linuxDownloadUrl, formatMebibytes } from '../lib/releases';
import { CONNECTOR_VERSION } from '../lib/connectorRelease';
import { OPENROUTER_MODELS, BUILT_IN_PERSONAS } from '../lib/facts';

const render = renderToStaticMarkup;
const panelHtml = (html: string, id: string) => html.split('id="panel-').find((part) => part.startsWith(`${id}"`)) ?? '';
const countOf = (html: string, text: string) => html.split(render(<>{text}</>)).length - 1;

describe('approved agent-first home', () => {
  test('keeps section order, a single h1, skip link and decorative mocks', () => {
    const html = render(<Home />);
    expect(html).toContain('>Fedora (not working yet; a fix is on the way), 64-bit x86</dd>');
    expect(html).toContain('>Ubuntu 24.04 LTS or newer (not working on Fedora yet; other distributions not verified), 64-bit x86</dd>');
    expect(html.match(/<h1\b/g)).toHaveLength(1);
    expect(html).toContain('href="#main"');
    expect(html).toContain('<main id="main"');
    const ids = [...html.matchAll(/<section[^>]* id="([^"]+)"/g)].map((match) => match[1]);
    expect(ids).toEqual(['top', 'connect', 'agent', 'start', 'privacy', 'chat', 'plans', 'download', 'faq']);
    expect(html).not.toContain('class="note"');
    expect(html).not.toContain('class="tag');
    expect(html).not.toContain('useTypewriter');
    expect(html).not.toMatch(/<button[^>]*>[^<]*(?:Approve|Decline)/);
  });

  test('Connect starts Encrypted with one panel and real pressed controls', () => {
    const html = render(<Connect />);
    expect(html).toContain('aria-pressed="true"');
    expect(html).toContain('aria-pressed="false"');
    expect(html).toContain('aria-label="Encrypted mode"');
    expect(html.match(/id="connection-panel"/g)).toHaveLength(1);
    expect(html).toContain('Unbound Connector');
    expect(html).not.toContain('Simple mode · Hermes only');
  });

  test('Download has only Android, Windows and Linux, with release-driven identities', () => {
    const html = render(<Download />);
    expect([...html.matchAll(/id="panel-([^"]+)"/g)].map((m) => m[1])).toEqual(['android', 'windows', 'linux']);
    expect(html).toContain('iPhone, iPad and Mac come later.');
    expect(html).not.toContain('panel-ios');
    expect(html).not.toContain('panel-macos');
    expect(html).toContain(directDownloadUrl('android', ANDROID_RELEASE));
    expect(html).toContain(linuxDownloadUrl());
    const androidPanel = html.match(/<div[^>]*id="panel-android"[\s\S]*?<\/dl>/)?.[0] ?? '';
    expect(androidPanel).toContain(`>${ANDROID_RELEASE.sha256}<`);
    expect(androidPanel).toContain('Android 7.0 or later');
    for (const release of [ANDROID_RELEASE, LINUX_RELEASE]) {
      expect(html).toContain(release.version);
      expect(html).toContain(String(release.buildNumber));
      expect(html).toContain(release.sha256);
      expect(html).toContain(formatMebibytes(release.sizeBytes));
    }
  });

  test('direct builds say the store safety instruction is not added; the Windows store panel does not', () => {
    const html = render(<Download />);
    const note = render(<>{DIRECT_BUILD_NOTE}</>);
    expect(countOf(panelHtml(html, 'android'), DIRECT_BUILD_NOTE)).toBe(1);
    expect(panelHtml(html, 'android')).toContain(note);
    expect(countOf(panelHtml(html, 'linux'), DIRECT_BUILD_NOTE)).toBe(1);
    expect(panelHtml(html, 'windows')).not.toBe('');
    expect(panelHtml(html, 'windows')).not.toContain(note);
    expect(countOf(html, DIRECT_BUILD_NOTE)).toBe(2);
  });

  test('every download is exposed in baseline HTML without script-dependent tabs', () => {
    const html = render(<Download />);
    expect(html).not.toContain('role="tab"');
    expect(html).not.toContain('role="tablist"');
    for (const platform of ['Android', 'Windows', 'Linux']) {
      expect(html).toContain(`UnboundChat for ${platform}`);
      const panel = html.match(new RegExp(`<div[^>]*id="panel-${platform.toLowerCase()}"[^>]*>`))?.[0] ?? '';
      expect(panel).not.toBe('');
      expect(panel).not.toContain('hidden');
    }
  });

  test('all Linux formats reuse the Debian download and information order', () => {
    for (const { release, label } of LINUX_DOWNLOADS) {
      const published = { ...release, available: true, sizeBytes: 123456789, sha256: 'a'.repeat(64) };
      const html = render(<LinuxPackagePanel release={published} label={label} />);
      expect(html).toContain(linuxDownloadUrl(published));
      expect(html).toContain(label);
      expect(html).toContain(formatMebibytes(published.sizeBytes));
      expect(html).toContain(published.sha256);
      const download = html.indexOf('download=""');
      const version = html.indexOf('>Version<');
      const released = html.indexOf('>Released<');
      const needs = html.indexOf('>Needs<');
      expect(version).toBeGreaterThan(download);
      expect(released).toBeGreaterThan(version);
      expect(needs).toBeGreaterThan(released);
    }
    const home = render(<Download />);
    for (const { release } of LINUX_DOWNLOADS.filter(({ release }) => !release.available)) {
      expect(home).not.toContain(linuxDownloadUrl(release));
    }
  });

  test('setup example is identical to the versioned setup guide example', () => {
    const home = render(<GetStarted />);
    const guide = readFileSync(new URL('./connector/page.tsx', import.meta.url), 'utf8');
    const example = 'curl -fsSL https://unboundchat.net/connector/install.sh | sh -s --';
    expect(home).toContain(example);
    expect(guide).toContain(example);
    expect(home).toContain(`--version ${CONNECTOR_VERSION} --user --pair`);
    expect(guide).toContain('--version {CONNECTOR_VERSION} --user --pair');
    expect(home).toContain('&#x27;YOUR-ONE-TIME-CODE&#x27;');
    expect(home).toContain('href="/connector/"');
  });

  test('own-key counts and export presentation match the approved copy', () => {
    const html = render(<OwnKey />);
    expect(html).toContain(`${OPENROUTER_MODELS} models, one key`);
    expect(html).toContain(`${BUILT_IN_PERSONAS.length} personas`);
    expect(html).toContain('Export: PDF, Markdown, JSON, text');
  });

  test('FAQ contains exactly the eight approved questions, closed by default', () => {
    const html = render(<Faq />);
    expect(html.match(/<details\b/g)).toHaveLength(8);
    expect(html).not.toContain('<details open');
    const questions = [
      'What do I need to start?',
      'Encrypted or Simple: what&#x27;s the difference?',
      'Can you read my messages?',
      'Do I need an account?',
      'Is it free?',
      'Can I still chat with my own API key?',
      'Why does the store version add a safety instruction?',
      'Which devices does it run on?',
    ];
    let previous = -1;
    for (const question of questions) {
      const index = html.indexOf(question);
      expect(index).toBeGreaterThan(previous);
      previous = index;
    }
    expect(html).toContain(render(<>{'App store rules require apps that generate AI content to guard against prohibited content. So the versions from Google Play and the Microsoft Store put a short, fixed instruction before each request, asking the model not to produce what those rules prohibit. It is sent as part of your request, to the same AI provider that answers it; no separate moderation service receives it. The APK and Linux packages from this page don\'t add it.'}</>));
    expect(html).toContain('Simple mode needs nothing installed and works with Hermes only');
    expect(html).toContain('free trial messages go through our server');
    expect(html).toContain('Ubuntu 24.04 LTS and newer on 64-bit x86');
    expect(html).toContain('Other distributions are not verified yet');
  });

  test('home discloses optional encrypted API key sync', () => {
    const html = render(<Home />);
    expect(html).not.toContain('They are not uploaded to us.');
    expect(html).toContain('protected storage');
    expect(html).toContain('Optional sync uploads encrypted copies of API keys');
  });

  test('home drops retired claims', () => {
    const html = render(<Home />);
    const claims = [['app store', 'review'], ['in', 'review'], ['talk to', 'any ai'], ['keep every', 'word']].map((words) => words.join(' '));
    for (const claim of claims) expect(html.toLowerCase()).not.toContain(claim);
  });
});
