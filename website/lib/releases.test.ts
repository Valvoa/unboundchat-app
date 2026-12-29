// SPDX-License-Identifier: MIT
import { describe, expect, test } from 'bun:test';
import { readFileSync } from 'node:fs';
import {
  LINUX_RELEASE,
  ANDROID_RELEASE,
  PUBLIC_RELEASE_CHANNELS,
  RELEASE_HOST,
  linuxDownloadUrl,
  linuxInstallCommand,
  linuxVerifyCommand,
  directDownloadUrl,
} from './releases';

describe('Linux release metadata', () => {
  test('points at the release bucket over HTTPS with a URL-safe object name', () => {
    const url = new URL(linuxDownloadUrl());
    expect(url.origin).toBe(RELEASE_HOST);
    expect(url.pathname).toBe(`/v${LINUX_RELEASE.version}/linux/${LINUX_RELEASE.fileName}`);
    expect(LINUX_RELEASE.fileName).toMatch(/^[A-Za-z0-9._+-]+\.deb$/);
    expect(LINUX_RELEASE.fileName).toContain(LINUX_RELEASE.version);
    expect(LINUX_RELEASE.fileName).toContain(LINUX_RELEASE.architecture);
  });

  test('publishes a well-formed checksum and size', () => {
    expect(LINUX_RELEASE.sha256).toMatch(/^[0-9a-f]{64}$/);
    expect(LINUX_RELEASE.sizeBytes).toBeGreaterThan(50 * 1024 * 1024);
    expect(LINUX_RELEASE.buildNumber).toBeGreaterThan(0);
  });

  test('install and verify commands name the exact file', () => {
    expect(linuxInstallCommand()).toBe(`sudo apt install ./${LINUX_RELEASE.fileName}`);
    expect(linuxVerifyCommand()).toContain(`${LINUX_RELEASE.sha256}  ${LINUX_RELEASE.fileName}`);
  });

  test('stays in step with the app version the Linux package was built from', () => {
    const pubspec = readFileSync(new URL('../../pubspec.yaml', import.meta.url), 'utf8');
    const match = pubspec.match(/^version:\s*(\d+\.\d+\.\d+)\+(\d+)/m);
    expect(match).not.toBeNull();
    const [, appVersion, appBuild] = match!;
    // The website may trail the source tree, never lead it.
    const toTuple = (v: string) => v.split('.').map(Number);
    const [a, b] = [toTuple(LINUX_RELEASE.version), toTuple(appVersion)];
    const cmp = a[0] - b[0] || a[1] - b[1] || a[2] - b[2];
    expect(cmp).toBeLessThanOrEqual(0);
    expect(LINUX_RELEASE.buildNumber).toBeLessThanOrEqual(Number(appBuild));
  });
});

describe('direct app downloads', () => {
  for (const [platform, release, suffix] of [
    ['android', ANDROID_RELEASE, '.apk'],
  ] as const) {
    test(`${platform} has an exact versioned bucket path`, () => {
      const url = new URL(directDownloadUrl(platform, release));
      expect(url.origin).toBe(RELEASE_HOST);
      expect(url.pathname).toBe(`/v${release.version}/${platform}/${release.fileName}`);
      expect(release.fileName).toContain(`${release.version}+${release.buildNumber}`);
      expect(release.fileName.endsWith(suffix)).toBe(true);
      if (release.available) {
        expect(release.sha256).toMatch(/^[0-9a-f]{64}$/);
        expect(release.sizeBytes).toBeGreaterThan(0);
      }
      const pubspec = readFileSync(new URL('../../pubspec.yaml', import.meta.url), 'utf8');
      const match = pubspec.match(/^version:\s*(\d+\.\d+\.\d+)\+(\d+)/m);
      expect(match).not.toBeNull();
      const [, appVersion, appBuild] = match!;
      const toTuple = (v: string) => v.split('.').map(Number);
      const [a, b] = [toTuple(release.version), toTuple(appVersion)];
      expect(a[0] - b[0] || a[1] - b[1] || a[2] - b[2]).toBeLessThanOrEqual(0);
      expect(release.buildNumber).toBeLessThanOrEqual(Number(appBuild));
    });
  }
});

test('Windows remains Store-only, including untyped URL callers', () => {
  expect(PUBLIC_RELEASE_CHANNELS.windows).toEqual(['store']);
  // @ts-expect-error -- exercise an untyped caller at the distribution boundary.
  expect(() => directDownloadUrl('windows', ANDROID_RELEASE)).toThrow('Unsupported direct download platform');
});

// Unpublished formats must never advertise a nonexistent artifact.
describe('portable Linux formats', () => {
  test('uses exact format labels and keeps unpublished identities unavailable', async () => {
    const { LINUX_DOWNLOADS } = await import('./releases');
    expect(LINUX_DOWNLOADS.map(({ label }) => label)).toEqual([
      'Download .deb', 'AppImage · Ubuntu 24.04+', 'RPM · not ready yet',
    ]);
    for (const { release } of LINUX_DOWNLOADS) {
      expect(linuxDownloadUrl(release)).toContain(release.fileName);
      expect(linuxVerifyCommand(release)).toContain(release.fileName);
      if (release.available) {
        expect(release.sizeBytes).toBeGreaterThan(0);
        expect(release.sha256).toMatch(/^[0-9a-f]{64}$/);
      }
      if (release.fileName.endsWith('.rpm')) {
        expect(linuxInstallCommand(release)).toContain('dnf install');
        expect(linuxInstallCommand(release)).toContain('zypper install');
      }
      if (release.fileName.endsWith('.AppImage')) {
        expect(linuxInstallCommand(release)).toBe(`chmod +x ./${release.fileName} && ./${release.fileName}`);
      }
    }
  });
});
