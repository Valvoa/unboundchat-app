// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

void main() {
  test('normalizes accepted workspace paths and file refs', () {
    final cases = {
      '/chat': '/chat',
      '/chat/': '/chat',
      ' notes\\a.md ': '/chat/notes/a.md',
      '/project//src///a.dart/': '/project/src/a.dart',
      '/home/SOUL.md': '/home/SOUL.md',
    };
    for (final entry in cases.entries) {
      expect(WorkspacePath.parse(entry.key).display, entry.value);
    }
    final file = WorkspaceFileRef(
      fileUuid: 'id',
      path: WorkspacePath.parse('/chat/a'),
      revision: 2,
    );
    expect(
      WorkspaceFileRef.fromJson(
        jsonDecode(jsonEncode(file.toJson())) as Map<String, Object?>,
      ).toJson(),
      file.toJson(),
    );
  });

  test('rejects traversal and every invalid path class', () {
    final bad = [
      '/chat/../home/key',
      'a/../b',
      '/chat/.',
      '/chat/a/./b',
      '/wrong/a',
      '/',
      '/chat/a\u0000b',
      '/chat/a\u007fb',
      '/chat/a\u0080b',
      '/chat/${'x' * 256}',
      '/chat/${'é' * 128}',
      '/chat/${'a' * 1025}',
    ];
    for (final value in bad) {
      expect(
        () => WorkspacePath.parse(value),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            'workspace_path_invalid',
          ),
        ),
        reason: value,
      );
      expect(WorkspacePath.tryParse(value), isNull, reason: value);
    }
  });

  test('parents, children and containment use segment boundaries', () {
    final dir = WorkspacePath.parse('/chat/notes');
    expect(dir.parent?.display, '/chat');
    expect(dir.child('a.md').display, '/chat/notes/a.md');
    expect(WorkspacePath.parse('/chat/notes/a').isWithin(dir), isTrue);
    expect(WorkspacePath.parse('/chat/notebook/a').isWithin(dir), isFalse);
    expect(WorkspacePath.parse('/home/notes/a').isWithin(dir), isFalse);
    expect(() => dir.child('../x'), throwsFormatException);
  });
}
