// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/prompt/hermes_prompt_texts_adapter.dart';
import 'package:unboundchat/services/agent/runtime/tool_schemas/core_tool_schemas.dart';

void main() {
  test('web tools carry honest source guidance', () {
    for (final names in [
      <String>{'web_extract'},
      <String>{'web_search'},
      <String>{'browser_navigate'},
      <String>{'web_fetch'},
    ]) {
      final text = const HermesPromptTextsAdapter().toolGuidanceBlock(
        toolNames: names,
      );
      expect(
        text,
        'When an answer depends on web sources, state only what sources you '
        'successfully read support, and say plainly what you could not verify. '
        'Search snippets, failed reads and error pages are leads, not verification. '
        'After a redirect, cite final_url.',
      );
    }
  });
  test('scratch writes require an allowed destination', () {
    final text = buildExecuteCodeSchema()['description'] as String;
    expect(text, contains('File writes still require permission;'));
    expect(
      text,
      contains('use only an allowed destination with tools.write_file.'),
    );
    expect(text, contains('keep intermediate work in one call'));
    expect(
      text,
      contains('Required source evidence must still be read in full.'),
    );
    expect(text, isNot(contains('under /chat with tools.write_file')));
  });
}
