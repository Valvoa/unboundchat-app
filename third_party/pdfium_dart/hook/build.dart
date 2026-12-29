// UnboundChat patch (pdfium_dart): this hook no longer trusts any PDFium
// binary it has not verified. Upstream 0.2.5 downloads the archive with one
// unchecked GET and reuses whatever file sits in the cache. Here the archive
// and the library extracted from it are both pinned by SHA-256, a mismatch
// fails the build, a cached library is re-hashed on every run, and an
// operator-provided archive directory is used before any download. See
// PATCHES.md for the full registry.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';
import 'package:http/http.dart' as http;

const _pdfiumRelease = 'chromium%2F7811';
const _assetName = 'libpdfium';

/// UnboundChat patch (pdfium_dart): the `hooks: user_defines: pdfium_dart:`
/// key naming a directory of already downloaded release archives
/// (`pdfium-<platform>-<arch>.tgz`, the upstream asset names). A relative
/// path resolves against the workspace `pubspec.yaml`. An archive found there
/// is used instead of the network; it must still match its pinned digest.
const pdfiumArchiveDirectoryDefine = 'archive_directory';

/// UnboundChat patch (pdfium_dart): SHA-256 of each `chromium/7811` release
/// archive, as published by GitHub for bblanchon/pdfium-binaries. A target
/// without a pin is refused rather than fetched unverified.
const pdfiumArchiveSha256 = <String, String>{
  'android-arm':
      'bb9250eefb33343f56f27f7e60c81ab3236d932c40e21557bf02ca4c276eb832',
  'android-arm64':
      'f51539cadeb5135534305b8bdf8685ce2fbe9991dbbc5b35f553108411b9ed14',
  'android-x64':
      '23faaf6f993a39524d9dc7fafbb760e295f8bd5e9ffa46139bad2299fb5c80f3',
  'linux-x64':
      'e76e0a37aefb843d56f04657475ce612157021b1ebc53d801f2fbfcc537ccf64',
  'win-x64': '2e7af12674ac3716cb0e20369bb9fb269ceadfa2f0b0597097a520e6834175a0',
  'mac-arm64':
      'f9bbf1ebdc459e5f5ff25b2d457cc21db55ebfc0cf3d89fc1b90ce5445dac394',
  'mac-x64': 'b31565aacda1f84393cd98438b06b49f21124888785e7dd1ddf015fa4406bd80',
};

/// UnboundChat patch (pdfium_dart): SHA-256 of the library inside each pinned
/// archive. The cache holds only the extracted library, so this is what a
/// cached file is checked against before it is reused.
const pdfiumLibrarySha256 = <String, String>{
  'android-arm':
      '3d67be8a7f8a4f77e5a91530fbab69e0b27a8f4f4db5d4a0df512fbfaf40bd27',
  'android-arm64':
      'ef8c440d29e2a0820a65554487d23020bd88756ee2d6aad8f8fb59bab3b2eb14',
  'android-x64':
      'dd8c2880d41baf4c6406d5d2bf0c1beffe42b45e756ff08a9c612ad35d5a5c64',
  'linux-x64':
      'd106072a29b3689a5d6739948f98a97fe3ec82f5a1c309dc44e86f6c549fb44e',
  'win-x64': '019b6ee6e54e5508002e43c5199b00f6caca26d32dd23c7bb229ff6855cd5394',
  'mac-arm64':
      '9f2b17bc233ee8ed2fa0fc794d39015f419bd22d8264c6bbb023365daa221fb5',
  'mac-x64': '2c3d717277e2c9bdb1cc032045ea70bb1ebec0d19a32319a56b332cdaed7bf82',
};

/// UnboundChat patch (pdfium_dart): every target with a pin, in the order of
/// the maps above.
final pdfiumPinnedTargets = <PdfiumTarget>[
  PdfiumTarget.fromPlatform(OS.android, Architecture.arm),
  PdfiumTarget.fromPlatform(OS.android, Architecture.arm64),
  PdfiumTarget.fromPlatform(OS.android, Architecture.x64),
  PdfiumTarget.fromPlatform(OS.linux, Architecture.x64),
  PdfiumTarget.fromPlatform(OS.windows, Architecture.x64),
  PdfiumTarget.fromPlatform(OS.macOS, Architecture.arm64),
  PdfiumTarget.fromPlatform(OS.macOS, Architecture.x64),
];

/// UnboundChat patch (pdfium_dart): download bounds. A GitHub 5xx or a stalled
/// connection is retried a fixed number of times; nothing waits forever.
const pdfiumDownloadAttempts = 3;
const pdfiumDownloadTimeout = Duration(minutes: 2);

/// UnboundChat patch (pdfium_dart): the archives are 3–5 MB. A response far
/// beyond that is not a PDFium archive and is not buffered.
const pdfiumArchiveMaximumBytes = 64 * 1024 * 1024;

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    if (input.config.code.targetOS == OS.iOS) return;

    final target = PdfiumTarget.fromCodeConfig(input.config.code);
    final outputSubdir = _pdfiumRelease.replaceAll('%2F', '_');
    final outputFile = input.outputDirectoryShared.resolve(
      '$outputSubdir/${target.key}/${target.libraryFileName}',
    );
    final archiveDirectory = input.userDefines.path(
      pdfiumArchiveDirectoryDefine,
    );

    final provisioned = await provisionPdfium(
      target: target,
      library: File.fromUri(outputFile),
      archiveDirectory: archiveDirectory == null
          ? null
          : Directory.fromUri(archiveDirectory),
    );

    output.assets.code.add(
      CodeAsset(
        package: input.packageName,
        name: _assetName,
        linkMode: DynamicLoadingBundled(),
        file: outputFile,
      ),
    );
    // UnboundChat patch (pdfium_dart): the hooks runner skips a hook whose
    // inputs are unchanged, which would also skip the digest check. Declaring
    // the cached library (and a local archive) as dependencies makes any
    // change to their contents re-run this hook, and so re-verify them.
    output.dependencies.add(outputFile);
    final archive = provisioned.archive;
    if (archive != null) output.dependencies.add(archive.uri);
  });
}

/// UnboundChat patch (pdfium_dart): where a verified library came from.
enum PdfiumSource { cache, localArchive, download }

/// UnboundChat patch (pdfium_dart): the outcome of [provisionPdfium].
final class PdfiumProvisioning {
  const PdfiumProvisioning(this.source, {this.archive});

  final PdfiumSource source;

  /// The local archive the library was extracted from, if any.
  final File? archive;
}

/// UnboundChat patch (pdfium_dart): every refusal to use a binary.
final class PdfiumProvisioningException implements Exception {
  const PdfiumProvisioningException(this.message);

  final String message;

  @override
  String toString() => 'PdfiumProvisioningException: $message';
}

/// Fetches one release archive.
typedef PdfiumArchiveFetcher = Future<List<int>> Function(Uri uri);

/// UnboundChat patch (pdfium_dart): makes [library] hold the pinned PDFium for
/// [target], or throws [PdfiumProvisioningException].
///
/// Order: a cached [library] whose digest matches is reused; one that does not
/// is deleted. Then an archive from [archiveDirectory] is preferred to
/// [fetchArchive]. Whatever the source, the archive and the extracted library
/// must both match their pins before anything is written, and the write is a
/// rename, so an interrupted build never leaves a partial library behind.
Future<PdfiumProvisioning> provisionPdfium({
  required PdfiumTarget target,
  required File library,
  Directory? archiveDirectory,
  PdfiumArchiveFetcher fetchArchive = downloadPdfiumArchive,
  Map<String, String> archiveDigests = pdfiumArchiveSha256,
  Map<String, String> libraryDigests = pdfiumLibrarySha256,
  void Function(String message) log = _log,
}) async {
  final archiveDigest = archiveDigests[target.key];
  final libraryDigest = libraryDigests[target.key];
  if (archiveDigest == null || libraryDigest == null) {
    throw PdfiumProvisioningException(
      'No pinned PDFium $_pdfiumRelease digest for ${target.key}; '
      'refusing to use an unverified binary.',
    );
  }

  if (await library.exists()) {
    if (_sha256(await library.readAsBytes()) == libraryDigest) {
      return const PdfiumProvisioning(PdfiumSource.cache);
    }
    log(
      'Cached PDFium for ${target.key} does not match its pinned SHA-256; '
      'discarding it.',
    );
    await library.delete();
  }

  final archiveName = 'pdfium-${target.key}.tgz';
  final local = archiveDirectory == null
      ? null
      : File('${archiveDirectory.path}${Platform.pathSeparator}$archiveName');
  final List<int> archiveBytes;
  final PdfiumSource source;
  if (local != null && await local.exists()) {
    archiveBytes = await local.readAsBytes();
    source = PdfiumSource.localArchive;
  } else {
    if (archiveDirectory != null) {
      log('No $archiveName in the PDFium archive directory; downloading it.');
    }
    archiveBytes = await fetchArchive(pdfiumArchiveUri(target));
    source = PdfiumSource.download;
  }

  final actualArchiveDigest = _sha256(archiveBytes);
  if (actualArchiveDigest != archiveDigest) {
    throw PdfiumProvisioningException(
      'PDFium archive $archiveName has SHA-256 $actualArchiveDigest, '
      'expected $archiveDigest.',
    );
  }

  final ArchiveFile? member;
  try {
    member = TarDecoder()
        .decodeBytes(const GZipDecoder().decodeBytes(archiveBytes))
        .findFile(target.archiveLibraryPath);
  } on Object catch (error) {
    throw PdfiumProvisioningException(
      'PDFium archive $archiveName could not be unpacked: $error',
    );
  }
  if (member == null) {
    throw PdfiumProvisioningException(
      'PDFium archive $archiveName does not contain '
      '${target.archiveLibraryPath}.',
    );
  }
  final libraryBytes = member.content as List<int>;
  final actualLibraryDigest = _sha256(libraryBytes);
  if (actualLibraryDigest != libraryDigest) {
    throw PdfiumProvisioningException(
      'PDFium library ${target.archiveLibraryPath} in $archiveName has '
      'SHA-256 $actualLibraryDigest, expected $libraryDigest.',
    );
  }

  await library.parent.create(recursive: true);
  final partial = File('${library.path}.partial');
  await partial.writeAsBytes(libraryBytes, flush: true);
  await partial.rename(library.path);
  return PdfiumProvisioning(
    source,
    archive: source == PdfiumSource.localArchive ? local : null,
  );
}

/// UnboundChat patch (pdfium_dart): the upstream release asset for [target].
Uri pdfiumArchiveUri(PdfiumTarget target) => Uri.parse(
  'https://github.com/bblanchon/pdfium-binaries/releases/download/'
  '$_pdfiumRelease/pdfium-${target.key}.tgz',
);

/// UnboundChat patch (pdfium_dart): one GET per attempt, each bounded by
/// [timeout] and [maximumBytes], retried [attempts] times with a short
/// growing pause. The client is closed after every attempt, which is what
/// actually aborts a request that timed out.
Future<List<int>> downloadPdfiumArchive(
  Uri uri, {
  http.Client Function() createClient = http.Client.new,
  int attempts = pdfiumDownloadAttempts,
  Duration timeout = pdfiumDownloadTimeout,
  int maximumBytes = pdfiumArchiveMaximumBytes,
  Duration Function(int attempt) pause = _pauseBeforeRetry,
}) async {
  Object? lastError;
  for (var attempt = 1; attempt <= attempts; attempt++) {
    final client = createClient();
    try {
      return await _readArchive(client, uri, maximumBytes).timeout(timeout);
    } on Object catch (error) {
      lastError = error;
    } finally {
      client.close();
    }
    if (attempt < attempts) await Future<void>.delayed(pause(attempt));
  }
  throw PdfiumProvisioningException(
    'Failed to download PDFium after $attempts attempts: $uri ($lastError)',
  );
}

Future<List<int>> _readArchive(
  http.Client client,
  Uri uri,
  int maximumBytes,
) async {
  final response = await client.send(http.Request('GET', uri));
  if (response.statusCode != 200) {
    await response.stream.drain<void>();
    throw http.ClientException('HTTP ${response.statusCode}', uri);
  }
  final declared = response.contentLength;
  if (declared != null && declared > maximumBytes) {
    throw http.ClientException('archive of $declared bytes refused', uri);
  }
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in response.stream) {
    bytes.add(chunk);
    if (bytes.length > maximumBytes) {
      throw http.ClientException('archive over $maximumBytes bytes', uri);
    }
  }
  return bytes.takeBytes();
}

Duration _pauseBeforeRetry(int attempt) => Duration(seconds: 2 * attempt);

String _sha256(List<int> bytes) => sha256.convert(bytes).toString();

void _log(String message) => stderr.writeln('pdfium_dart: $message');

final class PdfiumTarget {
  const PdfiumTarget({
    required this.archivePlatform,
    required this.archiveArch,
    required this.archiveLibraryPath,
    required this.libraryFileName,
  });

  final String archivePlatform;
  final String archiveArch;
  final String archiveLibraryPath;
  final String libraryFileName;

  /// UnboundChat patch (pdfium_dart): the `<platform>-<arch>` key the pins
  /// and the release asset names share.
  String get key => '$archivePlatform-$archiveArch';

  static PdfiumTarget fromCodeConfig(CodeConfig config) =>
      fromPlatform(config.targetOS, config.targetArchitecture);

  /// UnboundChat patch (pdfium_dart): split out of [fromCodeConfig] so the
  /// mapping can be tested without a hook input.
  static PdfiumTarget fromPlatform(OS os, Architecture architecture) {
    final arch = switch (architecture) {
      Architecture.ia32 => 'x86',
      Architecture.x64 => 'x64',
      Architecture.arm => 'arm',
      Architecture.arm64 => 'arm64',
      _ => throw UnsupportedError(
        'Unsupported PDFium architecture: $architecture',
      ),
    };

    return switch (os) {
      OS.android => PdfiumTarget(
        archivePlatform: 'android',
        archiveArch: arch,
        archiveLibraryPath: 'lib/libpdfium.so',
        libraryFileName: 'libpdfium.so',
      ),
      OS.windows => PdfiumTarget(
        archivePlatform: 'win',
        archiveArch: arch,
        archiveLibraryPath: 'bin/pdfium.dll',
        libraryFileName: 'pdfium.dll',
      ),
      OS.linux => PdfiumTarget(
        archivePlatform: 'linux',
        archiveArch: arch,
        archiveLibraryPath: 'lib/libpdfium.so',
        libraryFileName: 'libpdfium.so',
      ),
      OS.macOS => PdfiumTarget(
        archivePlatform: 'mac',
        archiveArch: arch,
        archiveLibraryPath: 'lib/libpdfium.dylib',
        libraryFileName: 'libpdfium.dylib',
      ),
      _ => throw UnsupportedError('Unsupported PDFium platform: $os'),
    };
  }
}
