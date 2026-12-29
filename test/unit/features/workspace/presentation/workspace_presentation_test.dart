// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/presentation/providers/workspace_browser_providers.dart';
import 'package:unboundchat/features/workspace/presentation/widgets/csv_table_view.dart';
import 'package:unboundchat/features/workspace/presentation/workspace_labels.dart';

WorkspaceEntry _entry(String path, WorkspaceEntryKind kind) => WorkspaceEntry(
  fileUuid: path,
  path: WorkspacePath.parse(path),
  kind: kind,
  sizeBytes: 0,
  revision: 1,
  updatedAt: DateTime(2026),
);

void main() {
  group('parseDelimited', () {
    test('reads quoted separators, doubled quotes and line breaks', () {
      final rows = parseDelimited(
        'date,item,amount\r\n'
        '2026-09-01,"Coffee, large",3.50\n'
        '2026-09-02,"He said ""hi""","1,200"\n'
        '2026-09-03,"two\nlines",4\n',
      );
      expect(rows, [
        ['date', 'item', 'amount'],
        ['2026-09-01', 'Coffee, large', '3.50'],
        ['2026-09-02', 'He said "hi"', '1,200'],
        ['2026-09-03', 'two\nlines', '4'],
      ]);
    });

    test('keeps a last row without a trailing newline and drops a BOM', () {
      expect(parseDelimited('﻿a,b\n1,2'), [
        ['a', 'b'],
        ['1', '2'],
      ]);
    });

    test('reads tabs and stops at the row limit', () {
      expect(
        parseDelimited('a\tb\n1\t2\n3\t4\n', separator: '\t', maxRows: 2),
        [
          ['a', 'b'],
          ['1', '2'],
        ],
      );
    });

    test('keeps empty fields', () {
      expect(parseDelimited('a,,c\n'), [
        ['a', '', 'c'],
      ]);
    });
  });

  group('WorkspaceFileActions.childPath', () {
    final folder = WorkspacePath.parse('/home/trackers');

    test('accepts a plain file name', () {
      expect(
        WorkspaceFileActions.childPath(folder, ' meals.csv ')?.display,
        '/home/trackers/meals.csv',
      );
      expect(
        WorkspaceFileActions.childPath(
          const WorkspacePath.root(WorkspaceMount.home),
          'SOUL.md',
        )?.display,
        '/home/SOUL.md',
      );
    });

    test('refuses separators, dot segments and empty names', () {
      for (final name in [
        '',
        '  ',
        'a/b.csv',
        r'a\b.csv',
        '..',
        '.',
        'x\u0001',
      ]) {
        expect(
          WorkspaceFileActions.childPath(folder, name),
          isNull,
          reason: name,
        );
      }
    });
  });

  test('folders sort before files, then by name ignoring case', () {
    final sorted = sortWorkspaceEntries([
      _entry('/home/b.md', WorkspaceEntryKind.file),
      _entry('/home/trackers', WorkspaceEntryKind.directory),
      _entry('/home/A.md', WorkspaceEntryKind.file),
      _entry('/home/cron', WorkspaceEntryKind.directory),
    ]);
    expect(sorted.map((entry) => entry.path.name), [
      'cron',
      'trackers',
      'A.md',
      'b.md',
    ]);
  });

  test('file sizes read naturally', () {
    expect(formatWorkspaceBytes(812), '812 B');
    expect(formatWorkspaceBytes(4300), '4.2 KB');
    expect(formatWorkspaceBytes(13 * 1024 * 1024), '13 MB');
  });

  test('extension labels are short and uppercase', () {
    expect(workspaceExtensionLabel('meals.csv'), 'CSV');
    expect(workspaceExtensionLabel('notes'), 'FILE');
    expect(workspaceExtensionLabel('archive.markdown'), 'MARK');
  });

  test('locations compare by project and path', () {
    final a = WorkspaceLocation.project(1, WorkspacePath.parse('/project/a'));
    final b = WorkspaceLocation.project(1, WorkspacePath.parse('/project/a'));
    final c = WorkspaceLocation.project(2, WorkspacePath.parse('/project/a'));
    expect(a, b);
    expect(a.hashCode, b.hashCode);
    expect(a == c, isFalse);
    expect(a.scope.projectId, 1);
  });
}
