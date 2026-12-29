// UnboundChat patch (pdfium_dart): fills a directory for the hook's
// `archive_directory` user-define with every pinned release archive, so a
// build host can build offline. Each archive is checked against its pin
// before it is written, and the digest of the library inside it is printed
// next to its pin. This is also how the library pins were produced.
//
// Usage, from third_party/pdfium_dart:
//   dart run tool/fetch_pinned_archives.dart <directory>
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';

import '../hook/build.dart';

Future<void> main(List<String> args) async {
  if (args.length != 1) {
    stderr.writeln(
      'Usage: dart run tool/fetch_pinned_archives.dart <directory>',
    );
    exitCode = 64;
    return;
  }
  final directory = Directory(args.single);
  await directory.create(recursive: true);
  var failures = 0;
  for (final target in pdfiumPinnedTargets) {
    final file = File(
      '${directory.path}${Platform.pathSeparator}pdfium-${target.key}.tgz',
    );
    final pinned = pdfiumArchiveSha256[target.key]!;
    List<int>? bytes;
    if (await file.exists()) {
      final existing = await file.readAsBytes();
      if (sha256.convert(existing).toString() == pinned) bytes = existing;
    }
    if (bytes == null) {
      final downloaded = await downloadPdfiumArchive(pdfiumArchiveUri(target));
      final digest = sha256.convert(downloaded).toString();
      if (digest != pinned) {
        stderr.writeln('${target.key}: archive $digest, pinned $pinned');
        failures++;
        continue;
      }
      final partial = File('${file.path}.partial');
      await partial.writeAsBytes(downloaded, flush: true);
      await partial.rename(file.path);
      bytes = downloaded;
    }
    final member = TarDecoder()
        .decodeBytes(const GZipDecoder().decodeBytes(bytes))
        .findFile(target.archiveLibraryPath);
    if (member == null) {
      stderr.writeln('${target.key}: no ${target.archiveLibraryPath}');
      failures++;
      continue;
    }
    final library = sha256.convert(member.content as List<int>).toString();
    final libraryPin = pdfiumLibrarySha256[target.key];
    final verdict = library == libraryPin ? 'matches pin' : 'DIFFERS from pin';
    if (library != libraryPin) failures++;
    stdout.writeln('${target.key} archive ok; library $library ($verdict)');
  }
  exitCode = failures == 0 ? 0 : 1;
}
