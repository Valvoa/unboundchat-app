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
  version: '1.5.255',
  buildNumber: 648,
  fileName: 'UnboundChat-1.5.255+648-amd64.deb',
  sizeBytes: 263084848,
  installedSizeMiB: 921.83203125,
  sha256: '6d374de4142b280891a708a8cadf434bcefd2e9770aee5c0cba433c83bf2988e',
  releasedOn: '2026-12-28',
  architecture: 'amd64',
  minimumOs: 'Ubuntu 24.04 LTS or newer',
  available: true,
};

// RPM and AppImage are published. tool/release.dart fills their identities
// from verified release artifacts. Never enter these values by hand.
export const LINUX_RPM_RELEASE: LinuxRelease = {
  version: '1.5.255',
  buildNumber: 648,
  fileName: 'UnboundChat-1.5.255+648-x86_64.rpm',
  sizeBytes: 276193490,
  sha256: '907faf7cbd14a96b73d76aa261d6313b7ec66dc4361fa66d803704032a556212',
  releasedOn: '2026-12-28',
  architecture: 'x86_64',
  minimumOs: 'Fedora (not working yet; a fix is on the way)',
  available: true,
};

export const LINUX_APPIMAGE_RELEASE: LinuxRelease = {
  version: '1.5.255',
  buildNumber: 648,
  fileName: 'UnboundChat-1.5.255+648-x86_64.AppImage',
  sizeBytes: 344365560,
  sha256: '622b203e928f23cde369506935ca78b3c55526ec5f84f8e2c5da02f7c4f4529d',
  releasedOn: '2026-12-28',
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
  version: '1.5.255',
  buildNumber: 648,
  fileName: 'UnboundChat-1.5.255+648-direct.apk',
  sizeBytes: 276121408,
  sha256: '08b8256fa62b5725987ceccd85863674a476585e3020473140527d55da796b4d',
  releasedOn: '2026-12-28',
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
