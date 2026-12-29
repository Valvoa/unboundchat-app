// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_text_slice_cache.dart';

WorkspaceEntry _entry(String path, {int revision = 1, String uuid = 'file'}) =>
    WorkspaceEntry(
      fileUuid: uuid,
      path: WorkspacePath.parse('/chat/$path'),
      kind: WorkspaceEntryKind.file,
      sizeBytes: 0,
      revision: revision,
      updatedAt: DateTime(2026),
    );

void main() {
  test('the byte bound includes long Unicode path metadata', () async {
    final cache = FileTextSliceCache(maxBytes: 3500);
    final name = List.filled(10, '雪' * 80).join('/');
    await cache.read(
      entry: _entry(name),
      offset: 1,
      limit: 1,
      load: () async => (text: 'small', note: null),
      checkCurrent: () {},
    );
    expect(cache.length, 0);
    expect(cache.retainedBytes, 0);
  });

  test('byte bound evicts least recently used text and its index', () async {
    final cache = FileTextSliceCache(maxBytes: 4500);
    final loads = <String, int>{};
    Future<WorkspaceTextPage> read(String name) => cache.read(
      entry: _entry(name),
      offset: 1,
      limit: 1,
      load: () async {
        loads.update(name, (value) => value + 1, ifAbsent: () => 1);
        return (text: 'x' * 400, note: null);
      },
      checkCurrent: () {},
    );
    await read('a');
    await read('b');
    await read('a');
    await read('c');
    expect(cache.retainedBytes, lessThanOrEqualTo(4500));
    expect(cache.length, 2);
    await read('a');
    expect(loads['a'], 1);
    await read('b');
    expect(loads['b'], 2);
    expect(cache.retainedBytes, lessThanOrEqualTo(4500));
  });

  test(
    'an oversized index is not retained or allowed to evict hot text',
    () async {
      final cache = FileTextSliceCache(maxBytes: 2048);
      var loads = 0;
      Future<WorkspaceTextPage> read(String name, String text) => cache.read(
        entry: _entry(name),
        offset: 1,
        limit: 1,
        load: () async {
          loads++;
          return (text: text, note: null);
        },
        checkCurrent: () {},
      );
      await read('hot', 'small');
      final retained = cache.retainedBytes;
      final big = await read('big', '\n' * 1000);
      expect(big.totalLines, 1001);
      expect(cache.retainedBytes, retained);
      expect(cache.length, 1);
      await read('hot', 'small');
      expect(loads, 2);
      await read('big', '\n' * 1000);
      expect(loads, 3);
    },
  );

  test('tiny files also have a fixed entry bound', () async {
    final cache = FileTextSliceCache();
    for (var i = 0; i < 100; i++) {
      await cache.read(
        entry: _entry('$i'),
        offset: 1,
        limit: 1,
        load: () async => (text: '', note: null),
        checkCurrent: () {},
      );
      expect(cache.length, lessThanOrEqualTo(64));
      expect(cache.retainedBytes, lessThanOrEqualTo(cache.maxBytes));
    }
  });

  test(
    'changed revision and replaced file lifetime discard old text',
    () async {
      final cache = FileTextSliceCache();
      var loads = 0;
      Future<WorkspaceTextPage> read(WorkspaceEntry entry, String text) =>
          cache.read(
            entry: entry,
            offset: 2,
            limit: 1,
            load: () async {
              loads++;
              return (text: text, note: null);
            },
            checkCurrent: () {},
          );
      expect((await read(_entry('a'), 'one\nold')).text, 'old');
      expect((await read(_entry('a', revision: 2), 'one\nnew')).text, 'new');
      expect(
        (await read(
          _entry('a', revision: 2, uuid: 'replacement'),
          'one\nother',
        )).text,
        'other',
      );
      expect(loads, 3);
      expect(cache.length, 1);
    },
  );

  test('a write invalidation cannot be undone by an in-flight read', () async {
    final cache = FileTextSliceCache();
    final loading = Completer<({String text, String? note})>();
    final page = cache.read(
      entry: _entry('a'),
      offset: 1,
      limit: 1,
      load: () => loading.future,
      checkCurrent: () {},
    );
    cache.clear();
    loading.complete((text: 'old', note: null));
    await page;
    expect(cache.retainedBytes, 0);
    expect(cache.length, 0);
  });

  for (final (source, offset, limit, text, total, end, truncated) in [
    ('', 1, 1, '', 1, 1, false),
    ('a\nb\nc', 2, 1, 'b', 3, 2, true),
    ('a\nb\nc', 3, 2, 'c', 3, 3, false),
    ('a\n', 2, 1, '', 2, 2, false),
    ('a\nb', 5, 1, '', 2, 4, false),
    ('a\r\n雪🙂\n\nz', 2, 2, '雪🙂\n', 4, 3, true),
  ]) {
    test(
      'line coordinates stay exact for ${source.codeUnits} at $offset',
      () async {
        final cache = FileTextSliceCache();
        for (var i = 0; i < 2; i++) {
          final page = await cache.read(
            entry: _entry('a'),
            offset: offset,
            limit: limit,
            load: () async => (text: source, note: 'note'),
            checkCurrent: () {},
          );
          expect(page.text, text);
          expect(page.startLine, offset);
          expect(page.endLine, end);
          expect(page.totalLines, total);
          expect(page.truncated, truncated);
          expect(page.extractionNote, 'note');
        }
      },
    );
  }
}
