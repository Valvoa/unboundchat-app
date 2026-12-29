// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_media_preview_route.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_archive.dart';

Uint8List _zip(Map<String, String> entries, {List<String> folders = const []}) {
  final archive = Archive();
  for (final folder in folders) {
    archive.add(ArchiveFile.directory(folder));
  }
  for (final entry in entries.entries) {
    archive.add(ArchiveFile.bytes(entry.key, utf8.encode(entry.value)));
  }
  return ZipEncoder().encodeBytes(archive);
}

void main() {
  test('oversized central directory is refused before listing headers', () {
    final bytes = _zip({for (var i = 0; i < 10001; i++) 'entry-$i': ''});
    expect(readZipListing(bytes), isNull);
    // Lying about the count must not turn the same directory into a listing.
    final end = bytes.length - 22;
    final data = ByteData.sublistView(bytes);
    data.setUint16(end + 8, 1, Endian.little);
    data.setUint16(end + 10, 1, Endian.little);
    expect(readZipListing(bytes), isNull);
  });

  test(
    'off-isolate loading reports rejected archives without content',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final listing = await loadHermesZipListing(
        _zip({'secret-sentinel': 'payload'}),
      );
      expect(listing!.totalEntries, 1);
      expect(await loadHermesZipListing(Uint8List(0)), isNull);
      expect(
        await loadHermesZipListing(
          _zip({for (var i = 0; i < 10001; i++) 'entry-$i': ''}),
        ),
        isNull,
      );
      expect(
        logs.any((line) => line.contains('chat.hermes_preview.started')),
        isTrue,
      );
      expect(
        logs.any((line) => line.contains('chat.hermes_preview.ok')),
        isTrue,
      );
      expect(
        logs.any(
          (line) =>
              line.contains('chat.preview.degraded') &&
              line.contains('chat_preview_invalid') &&
              line.contains('FormatException'),
        ),
        isTrue,
      );
      expect(logs.join(), isNot(contains('secret-sentinel')));
      expect(logs.join(), isNot(contains('payload')));
    },
  );

  test('a fixture zip lists its names and declared sizes', () {
    final listing = readZipListing(
      _zip(
        {'readme.txt': 'hello', 'src/main.dart': 'void main() {}'},
        folders: ['src/'],
      ),
    )!;

    expect(listing.totalEntries, 3);
    expect(listing.truncated, isFalse);
    final byPath = {
      for (final entry in listing.entries) entry.displayPath: entry,
    };
    expect(byPath.keys, containsAll(['readme.txt', 'src/main.dart', 'src']));
    expect(byPath['readme.txt']!.sizeBytes, 5);
    expect(byPath['readme.txt']!.depth, 0);
    expect(byPath['src/main.dart']!.name, 'main.dart');
    expect(byPath['src/main.dart']!.depth, 1);
    expect(byPath['src']!.isDirectory, isTrue);
    expect(listing.totalUncompressedBytes, 5 + 'void main() {}'.length);
  });

  test('a non-zip, an empty zip and a truncated zip all answer null', () {
    expect(
      readZipListing(Uint8List.fromList(utf8.encode('not a zip'))),
      isNull,
    );
    expect(readZipListing(_zip(const {})), isNull);
    final real = _zip({'a.txt': 'a'});
    expect(readZipListing(real.sublist(0, real.length ~/ 2)), isNull);
  });

  test('hostile names are shown sanitized and nothing is written to disk', () {
    final before = Directory.current
        .listSync()
        .map((entity) => entity.path)
        .toSet();
    final listing = readZipListing(
      _zip({
        '../../evil': 'x',
        r'..\..\evil-windows': 'x',
        'C:/rooted.txt': 'x',
        '/absolute.txt': 'x',
        'bell\u0007and\u0000nul.txt': 'x',
        'invoice\u202Egnp.exe': 'x',
      }),
    )!;

    final paths = listing.entries.map((entry) => entry.displayPath).toList();
    expect(paths, contains('evil'));
    expect(paths, contains('evil-windows'));
    expect(paths, contains('rooted.txt'));
    expect(paths, contains('absolute.txt'));
    for (final path in paths) {
      expect(path, isNot(contains('..')));
      expect(path, isNot(startsWith('/')));
      expect(path, isNot(contains('\u0000')));
      expect(path, isNot(contains('\u202E')));
      expect(path, isNot(contains(r'\')));
    }
    // A listing is a read: the working directory is untouched.
    expect(
      Directory.current.listSync().map((entity) => entity.path).toSet(),
      before,
    );
  });

  test('a name that sanitizes to nothing still renders as a character', () {
    expect(sanitizeArchiveEntryName('../..'), '\u{FFFD}');
    expect(sanitizeArchiveEntryName(''), '\u{FFFD}');
  });

  test('a listing caps its rows but keeps the real count and total', () {
    final entries = <String, String>{
      for (var index = 0; index < 5000; index++) 'file-$index.txt': 'ab',
    };
    final listing = readZipListing(_zip(entries))!;

    expect(listing.entries, hasLength(mediaPreviewArchiveEntryLimit));
    expect(listing.totalEntries, 5000);
    expect(listing.truncated, isTrue);
    // Every member counts towards the total, including the unlisted ones.
    expect(listing.totalUncompressedBytes, 10000);
  });

  test('nothing is inflated, so a declared size is reported as declared', () {
    // A highly compressible member: the listing reports the uncompressed size
    // from the header without ever producing those bytes.
    final listing = readZipListing(_zip({'bomb.txt': 'a' * 200000}))!;
    expect(listing.entries.single.sizeBytes, 200000);
    expect(listing.totalUncompressedBytes, 200000);
  });
}
