// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_operation.dart';

void main() {
  test('all Hermes per-action forms decode', () {
    final operations = decodeSkillOperations({
      'operations': [
        {'action': 'create', 'name': 'a', 'content': 'md', 'category': 'tools'},
        {
          'action': 'patch',
          'name': 'a',
          'old_string': 'x',
          'new_string': 'y',
          'replace_all': true,
          'file_path': 'references/a.md',
        },
        {'action': 'patch', 'name': 'a', 'content': 'new md'},
        {
          'action': 'write_file',
          'name': 'a',
          'file_path': 'assets/a.txt',
          'file_content': '',
        },
        {'action': 'remove_file', 'name': 'a', 'file_path': 'assets/a.txt'},
        {'action': 'delete', 'name': 'a', 'absorbed_into': 'b'},
      ],
    });
    expect(operations, [
      isA<SkillCreate>(),
      isA<SkillPatchReplace>(),
      isA<SkillPatchRewrite>(),
      isA<SkillWriteFile>(),
      isA<SkillRemoveFile>(),
      isA<SkillDelete>(),
    ]);
    expect(
      decodeSkillOperations({
        'action': 'edit',
        'name': 'a',
        'content': 'md',
      }).single,
      isA<SkillPatchRewrite>(),
    );
    final wire =
        jsonDecode(
              '{"operations":[{"action":"create","name":"wire","content":"md"}]}',
            )
            as Map<String, dynamic>;
    expect(decodeSkillOperations(wire).single, isA<SkillCreate>());
  });

  test('another action text slot is rejected', () {
    expect(
      () => decodeSkillOperations({
        'action': 'create',
        'name': 'a',
        'file_content': 'wrong',
      }),
      throwsFormatException,
    );
    expect(
      () => decodeSkillOperations({
        'action': 'patch',
        'name': 'a',
        'old_string': 'x',
        'new_string': 'y',
        'content': 'wrong',
      }),
      throwsFormatException,
    );
    expect(
      () => decodeSkillOperations({
        'action': 'write_file',
        'name': 'a',
        'file_path': 'assets/a',
        'content': 'wrong',
      }),
      throwsFormatException,
    );
  });
}
