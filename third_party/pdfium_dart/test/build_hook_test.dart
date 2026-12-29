// UnboundChat patch (pdfium_dart): tests for the pinned, fail-closed build
// hook. They never touch the network: every fetch is a fake, and the one test
// that runs the real hook entry point gives it a tampered local archive,
// which must be refused before any download is considered.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../hook/build.dart' as build_hook;
import '../hook/build.dart'
    show
        PdfiumProvisioningException,
        PdfiumSource,
        PdfiumTarget,
        downloadPdfiumArchive,
        pdfiumArchiveSha256,
        pdfiumLibrarySha256,
        pdfiumPinnedTargets,
        provisionPdfium;

final _target = PdfiumTarget.fromPlatform(OS.linux, Architecture.x64);

/// A release-shaped archive holding [library] at the path the hook extracts.
List<int> _archive(List<int> library, {String path = 'lib/libpdfium.so'}) {
  final archive = Archive()
    ..add(ArchiveFile.bytes(path, library))
    ..add(ArchiveFile.bytes('licenses/pdfium.txt', utf8.encode('BSD')));
  return const GZipEncoder().encodeBytes(TarEncoder().encodeBytes(archive));
}

String _sha256(List<int> bytes) => sha256.convert(bytes).toString();

void main() {
  late Directory temp;
  late File library;
  final genuineLibrary = utf8.encode('genuine pdfium');
  final genuineArchive = _archive(genuineLibrary);
  final archivePins = {_target.key: _sha256(genuineArchive)};
  final libraryPins = {_target.key: _sha256(genuineLibrary)};

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('pdfium_hook_test.');
    library = File('${temp.path}/shared/chromium_7811/linux-x64/libpdfium.so');
  });

  tearDown(() => temp.delete(recursive: true));

  Future<build_hook.PdfiumProvisioning> provision({
    Directory? archiveDirectory,
    required build_hook.PdfiumArchiveFetcher fetch,
    List<String>? log,
  }) => provisionPdfium(
    target: _target,
    library: library,
    archiveDirectory: archiveDirectory,
    fetchArchive: fetch,
    archiveDigests: archivePins,
    libraryDigests: libraryPins,
    log: (message) => log?.add(message),
  );

  Future<List<int>> neverFetch(Uri uri) =>
      fail('the network must not be used: $uri');

  group('pins', () {
    test('cover exactly the seven fetchable targets, as SHA-256 hex', () {
      final keys = pdfiumPinnedTargets.map((target) => target.key).toSet();
      expect(keys, {
        'android-arm',
        'android-arm64',
        'android-x64',
        'linux-x64',
        'win-x64',
        'mac-arm64',
        'mac-x64',
      });
      for (final pins in [pdfiumArchiveSha256, pdfiumLibrarySha256]) {
        expect(pins.keys.toSet(), keys);
        for (final digest in pins.values) {
          expect(digest, matches(RegExp(r'^[0-9a-f]{64}$')));
        }
      }
    });

    test('a target without a pin is refused before any I/O', () async {
      final unpinned = PdfiumTarget.fromPlatform(OS.linux, Architecture.arm64);
      await expectLater(
        provisionPdfium(
          target: unpinned,
          library: library,
          fetchArchive: neverFetch,
        ),
        throwsA(isA<PdfiumProvisioningException>()),
      );
      expect(library.existsSync(), isFalse);
    });
  });

  group('downloaded archive', () {
    test('is used when both digests match, written by rename', () async {
      final provisioned = await provision(
        fetch: (uri) async {
          expect(
            uri.toString(),
            'https://github.com/bblanchon/pdfium-binaries/releases/download/'
            'chromium%2F7811/pdfium-linux-x64.tgz',
          );
          return genuineArchive;
        },
      );
      expect(provisioned.source, PdfiumSource.download);
      expect(library.readAsBytesSync(), genuineLibrary);
      expect(File('${library.path}.partial').existsSync(), isFalse);
    });

    test('with a different archive digest is refused and nothing is '
        'written', () async {
      await expectLater(
        provision(fetch: (_) async => _archive(utf8.encode('tampered'))),
        throwsA(
          isA<PdfiumProvisioningException>().having(
            (error) => error.message,
            'message',
            contains('expected ${archivePins[_target.key]}'),
          ),
        ),
      );
      expect(library.existsSync(), isFalse);
    });

    test('whose library differs from its pin is refused', () async {
      // A genuine-looking archive (its own digest pinned) that carries the
      // wrong library still fails: both pins must hold.
      final repacked = _archive(utf8.encode('swapped library'));
      await expectLater(
        provisionPdfium(
          target: _target,
          library: library,
          fetchArchive: (_) async => repacked,
          archiveDigests: {_target.key: _sha256(repacked)},
          libraryDigests: libraryPins,
        ),
        throwsA(isA<PdfiumProvisioningException>()),
      );
      expect(library.existsSync(), isFalse);
    });

    test('without the library member is refused', () async {
      final empty = _archive(genuineLibrary, path: 'lib/other.so');
      await expectLater(
        provisionPdfium(
          target: _target,
          library: library,
          fetchArchive: (_) async => empty,
          archiveDigests: {_target.key: _sha256(empty)},
          libraryDigests: libraryPins,
        ),
        throwsA(isA<PdfiumProvisioningException>()),
      );
    });
  });

  group('cached library', () {
    test('that matches its pin is reused without any fetch', () async {
      await library.parent.create(recursive: true);
      await library.writeAsBytes(genuineLibrary);

      final provisioned = await provision(fetch: neverFetch);

      expect(provisioned.source, PdfiumSource.cache);
    });

    test('that does not match is discarded and re-provisioned', () async {
      await library.parent.create(recursive: true);
      await library.writeAsBytes(utf8.encode('poisoned cache'));
      final log = <String>[];
      var fetches = 0;

      final provisioned = await provision(
        fetch: (_) async {
          fetches++;
          return genuineArchive;
        },
        log: log,
      );

      expect(fetches, 1);
      expect(provisioned.source, PdfiumSource.download);
      expect(library.readAsBytesSync(), genuineLibrary);
      expect(log.single, contains('does not match its pinned SHA-256'));
    });

    test('that does not match is not kept when the refetch fails', () async {
      await library.parent.create(recursive: true);
      await library.writeAsBytes(utf8.encode('poisoned cache'));

      await expectLater(
        provision(fetch: (_) async => _archive(utf8.encode('tampered'))),
        throwsA(isA<PdfiumProvisioningException>()),
      );
      expect(library.existsSync(), isFalse);
    });
  });

  group('local archive directory', () {
    late Directory archives;

    setUp(() async {
      archives = await Directory('${temp.path}/archives').create();
    });

    test('is preferred to the network', () async {
      final local = File('${archives.path}/pdfium-linux-x64.tgz');
      await local.writeAsBytes(genuineArchive);

      final provisioned = await provision(
        archiveDirectory: archives,
        fetch: neverFetch,
      );

      expect(provisioned.source, PdfiumSource.localArchive);
      expect(provisioned.archive?.path, local.path);
      expect(library.readAsBytesSync(), genuineLibrary);
    });

    test('holding a tampered archive fails closed, with no network '
        'fallback', () async {
      await File(
        '${archives.path}/pdfium-linux-x64.tgz',
      ).writeAsBytes(_archive(utf8.encode('tampered')));

      await expectLater(
        provision(archiveDirectory: archives, fetch: neverFetch),
        throwsA(isA<PdfiumProvisioningException>()),
      );
      expect(library.existsSync(), isFalse);
    });

    test('without this target falls back to the download', () async {
      final log = <String>[];
      final provisioned = await provision(
        archiveDirectory: archives,
        fetch: (_) async => genuineArchive,
        log: log,
      );

      expect(provisioned.source, PdfiumSource.download);
      expect(log.single, contains('No pdfium-linux-x64.tgz'));
    });

    test('is read from the user-define by the real hook entry point', () async {
      // The real main, the real pins and a pubspec-relative define: a
      // tampered archive there must fail the build before any download.
      await File(
        '${archives.path}/pdfium-linux-x64.tgz',
      ).writeAsBytes(_archive(utf8.encode('tampered')));

      await expectLater(
        testCodeBuildHook(
          mainMethod: build_hook.main,
          targetOS: OS.linux,
          targetArchitecture: Architecture.x64,
          userDefines: PackageUserDefines(
            workspacePubspec: PackageUserDefinesSource(
              defines: {build_hook.pdfiumArchiveDirectoryDefine: archives.path},
              basePath: Directory.current.uri.resolve('pubspec.yaml'),
            ),
          ),
          check: (_, _) => fail('a tampered archive must not build'),
        ),
        throwsA(isA<PdfiumProvisioningException>()),
      );
    });
  });

  group('download', () {
    final uri = Uri.parse('https://example.invalid/pdfium.tgz');

    test('retries a failed attempt and returns the body', () async {
      var calls = 0;
      final bytes = await downloadPdfiumArchive(
        uri,
        createClient: () => MockClient((request) async {
          calls++;
          return calls < 3
              ? http.Response('busy', 503)
              : http.Response.bytes(genuineArchive, 200);
        }),
        pause: (_) => Duration.zero,
      );
      expect(calls, 3);
      expect(bytes, genuineArchive);
    });

    test('gives up after the bounded number of attempts', () async {
      var calls = 0;
      await expectLater(
        downloadPdfiumArchive(
          uri,
          createClient: () => MockClient((request) async {
            calls++;
            return http.Response('gone', 504);
          }),
          attempts: 3,
          pause: (_) => Duration.zero,
        ),
        throwsA(isA<PdfiumProvisioningException>()),
      );
      expect(calls, 3);
    });

    test('times out a stalled attempt instead of waiting forever', () async {
      var calls = 0;
      await expectLater(
        downloadPdfiumArchive(
          uri,
          createClient: () => MockClient((request) {
            calls++;
            return Completer<http.Response>().future;
          }),
          attempts: 2,
          timeout: const Duration(milliseconds: 20),
          pause: (_) => Duration.zero,
        ),
        throwsA(isA<PdfiumProvisioningException>()),
      );
      expect(calls, 2);
    });

    test('refuses a body over the size bound', () async {
      await expectLater(
        downloadPdfiumArchive(
          uri,
          createClient: () => MockClient(
            (request) async => http.Response.bytes(List.filled(64, 1), 200),
          ),
          attempts: 1,
          maximumBytes: 32,
        ),
        throwsA(isA<PdfiumProvisioningException>()),
      );
    });
  });
}
