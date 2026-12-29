// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_relay_hint_config.dart';
import 'package:yaml/yaml.dart';

String _relayConstant(String name) {
  final source = File('relay/src/presentation-hint.ts').readAsStringSync();
  final match = RegExp(
    'export const $name = String.raw`([\\s\\S]*?)`;',
  ).firstMatch(source)!;
  // The generator escapes template delimiters through JSON interpolations.
  return match[1]!.replaceAllMapped(
    RegExp(r'\$\{("(?:\\.|[^"\\])*")\}'),
    (match) => jsonDecode(match[1]!) as String,
  );
}

void main() {
  test(
    'YAML contains the exact newest relay guide, with blank lines intact',
    () {
      final expected =
          _relayConstant('UNBOUNDCHAT_PLATFORM_HINT') +
          _relayConstant('UI_BLOCKS_V3_PLATFORM_HINT');
      final snippet = hermesRelayHintConfigSnippet();
      expect(
        snippet,
        startsWith('platform_hints:\n  relay:\n    append: |-\n'),
      );
      expect(snippet, isNot(contains('\t')));
      final body = snippet
          .split('\n')
          .skip(3)
          .map((line) {
            if (line.isEmpty) return '';
            expect(line, startsWith('      '));
            return line.substring(6);
          })
          .join('\n');
      expect(body, expected);
      final yaml = loadYaml(snippet) as YamlMap;
      // YAML's requested |- chomps the final line break, not guide content.
      expect(
        yaml['platform_hints']['relay']['append'],
        expected.replaceFirst(RegExp(r'\n+$'), ''),
      );
    },
  );
}
