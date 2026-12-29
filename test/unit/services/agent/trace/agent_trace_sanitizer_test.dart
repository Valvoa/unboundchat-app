// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/trace/agent_trace_sanitizer.dart';

enum _Choice { first }

final class _Detail {
  @override
  String toString() => 'some detail';
}

void main() {
  test('keeps head and tail within 64 KiB, with the original length', () {
    final input = 'HEAD ${'large text 😀 ' * 10000} TAIL';
    final result = AgentTraceSanitizer().text(input);
    expect(utf8.encode(result).length, lessThanOrEqualTo(65536));
    expect(result, startsWith('HEAD '));
    expect(result, endsWith(' TAIL'));
    expect(result, contains('original length ${input.length} chars'));
  });

  test('redacts secrets and email in nested values and unknown objects', () {
    final result =
        AgentTraceSanitizer().sanitize({
              'data': [
                'Bearer private-token',
                'user@example.com',
                'sk-abcdefgh12345678',
                {'password': 'tiny', 'numericPassword': 123456},
              ],
              'when': DateTime.utc(2026, 10, 19),
              'choice': _Choice.first,
              'detail': _Detail(),
              'inputTokens': 23,
              'nan': double.nan,
            })
            as Map;
    final json = jsonEncode(result);
    expect(json, isNot(contains('private-token')));
    expect(json, isNot(contains('user@example.com')));
    expect(json, isNot(contains('abcdefgh12345678')));
    expect(json, isNot(contains('tiny')));
    expect(json, isNot(contains('123456')));
    expect(result['when'], '2026-10-19T00:00:00.000Z');
    expect(result['choice'], 'first');
    expect(result['detail'], 'some detail');
    expect(result['inputTokens'], 23);
  });

  test('omits binary bytes and embedded base64, and bounds cyclic trees', () {
    final cycle = <Object?>[];
    cycle.add(cycle);
    final result =
        AgentTraceSanitizer().sanitize({
              'bytes': Uint8List(2048),
              'encoded': 'image: ${base64Encode(List.filled(2048, 42))}',
              'cycle': cycle,
              'wide': List.filled(100000, 'some text'),
            })
            as Map;
    expect(result['bytes'], '[binary 2048 bytes omitted]');
    expect(result['encoded'], 'image: [binary 2048 bytes omitted]');
    expect(jsonEncode(result), contains('cyclic value omitted'));
    expect((result['wide'] as List).length, lessThan(2048));
  });

  test('base64 binary omission starts strictly above 1 KiB', () {
    final atLimit = base64Encode(List.filled(1024, 0));
    final overLimit = base64Encode(List.filled(1025, 0));
    expect(AgentTraceSanitizer().text(atLimit), atLimit);
    expect(
      AgentTraceSanitizer().text(overLimit),
      '[binary 1025 bytes omitted]',
    );
  });
}
