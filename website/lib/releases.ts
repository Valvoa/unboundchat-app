// SPDX-License-Identifier: MIT
// The single source of truth for every download the public website offers.
//
// Store platforms link to their listing: the store, not this file, decides
// which version a visitor receives, so no store version is repeated here.
// Linux ships as direct package downloads from the release bucket, so its exact
// artifact identity (version, size, SHA-256) is published next to the link.

export const RELEASE_HOST = 'https://releases.unboundchat.net';

export interface LinuxRelease {
  version: string;
  buildNumber: number;
  /** Object name inside the release bucket, under `v<version>/linux/`. */
  fileName: string;
  sizeBytes: number;
  installedSizeMiB?: number;
  sha256: string;
  releasedOn: string;
  architecture: 'amd64' | 'x86_64';
  minimumOs: string;
  available: boolean;
}

export const LINUX_RELEASE: LinuxRelease = {
  version: '1.5.254',
  buildNumber: 647,
  fileName: 'UnboundChat-1.5.254+647-amd64.deb',
  sizeBytes: 262999122,
  installedSizeMiB: 921.4423828125,
  sha256: '2ccabf0eedf99754446c67595ab82ba1f590d5dd714893274a1c5fdcbc8e8852',
  releasedOn: '2026-12-27',
  architecture: 'amd64',
  minimumOs: 'Ubuntu 24.04 LTS or newer',
  available: true,
};

// RPM and AppImage are published. tool/release.dart fills their identities
// from verified release artifacts. Never enter these values by hand.
export const LINUX_RPM_RELEASE: LinuxRelease = {
  version: '1.5.254',
  buildNumber: 647,
  fileName: 'UnboundChat-1.5.254+647-x86_64.rpm',
  sizeBytes: 276068513,
  sha256: '11a01f9a0933126ff5903578be6a8977d913a7f095852118e186e35f4499e583',
  releasedOn: '2026-12-27',
  architecture: 'x86_64',
  minimumOs: 'Fedora (not working yet; a fix is on the way)',
  available: true,
};

export const LINUX_APPIMAGE_RELEASE: LinuxRelease = {
  version: '1.5.254',
  buildNumber: 647,
  fileName: 'UnboundChat-1.5.254+647-x86_64.AppImage',
  sizeBytes: 344226296,
  sha256: '517327c18f9d21a2dc7130ba371664b0739179b59b3ebc82f21edb4b183b4511',
  releasedOn: '2026-12-27',
  architecture: 'x86_64',
  minimumOs: 'Ubuntu 24.04 LTS or newer (not working on Fedora yet; other distributions not verified)',
  available: true,
};

export interface DirectRelease {
  version: string;
  buildNumber: number;
  fileName: string;
  sizeBytes: number;
  sha256: string;
  releasedOn: string;
  available: boolean;
}

export const ANDROID_RELEASE: DirectRelease = {
  version: '1.5.254',
  buildNumber: 647,
  fileName: 'UnboundChat-1.5.254+647-direct.apk',
  sizeBytes: 274862171,
  sha256: '650a428594c2cf13da89893b2ea0cd54beb949219989289e40c46c61663fd7a1',
  releasedOn: '2026-12-27',
  available: true,
};

/** Windows distribution is owned exclusively by the Microsoft Store. */
export const PUBLIC_RELEASE_CHANNELS = {
  windows: ['store'], android: ['store', 'direct'], linux: ['direct'], ios: [], macos: [],
} as const;

export function directDownloadUrl(platform: 'android', release: DirectRelease): string {
  // Keep the distribution boundary closed for untyped callers too.
  if (platform !== 'android') throw new Error('Unsupported direct download platform');
  return `${RELEASE_HOST}/v${release.version}/${platform}/${release.fileName}`;
}

export function linuxDownloadUrl(release: LinuxRelease = LINUX_RELEASE): string {
  return `${RELEASE_HOST}/v${release.version}/linux/${release.fileName}`;
}

export function linuxInstallCommand(release: LinuxRelease = LINUX_RELEASE): string {
  if (release.fileName.endsWith('.AppImage')) {
    return `chmod +x ./${release.fileName} && ./${release.fileName}`;
  }
  if (release.fileName.endsWith('.rpm')) {
    return `if command -v zypper >/dev/null; then sudo zypper install ./${release.fileName}; else sudo dnf install ./${release.fileName}; fi`;
  }
  return `sudo apt install ./${release.fileName}`;
}

export function linuxVerifyCommand(release: LinuxRelease = LINUX_RELEASE): string {
  return `echo "${release.sha256}  ${release.fileName}" | sha256sum --check`;
}

export function formatMebibytes(bytes: number): string {
  return `${(bytes / (1024 * 1024)).toFixed(0)} MB`;
}

export const STORE_LINKS = {
  windows: 'https://apps.microsoft.com/detail/9n9173g2d9f7',
  android: 'https://play.google.com/store/apps/details?id=com.marko.unboundchat',
} as const;

export const LINUX_DOWNLOADS = [
  { release: LINUX_RELEASE, label: 'Download .deb' },
  { release: LINUX_APPIMAGE_RELEASE, label: 'AppImage · Ubuntu 24.04+' },
  { release: LINUX_RPM_RELEASE, label: 'RPM · not ready yet' },
] as const;
