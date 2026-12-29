// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/contracts/repeated_result_stub.dart';
import 'package:unboundchat/services/agent/runtime/loop/public_file_result_projection.dart';
import 'package:unboundchat/services/agent/runtime/tool_schemas/file_tool_schemas.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

String page(String content, {Map<String, Object?> extra = const {}}) =>
    jsonEncode({
      'path': '/chat/source.txt',
      'revision': 7,
      'total_lines': 100,
      'content': content,
      'truncated': false,
      ...extra,
    });
Map project(String raw, {int remaining = 12000}) =>
    jsonDecode(
          projectPublicFileResult(
            raw,
            ceilingChars: 12000,
            remainingChars: remaining,
          )!,
        )
        as Map;

void main() {
  test('complete numbered lines preserve escape cost and continuation', () {
    final lines = List.generate(100, (i) => '${i + 1}|${'"\\😀' * 100}');
    final raw = page(lines.join('\n'));
    final body = project(raw);
    final kept = (body['content'] as String).split('\n');
    expect(kept, lines.take(kept.length).toList());
    expect(jsonEncode(body).length, lessThanOrEqualTo(12000));
    expect(body['next_offset'], kept.length + 1);
    expect(body['revision'], 7);
  });
  test('single enormous line omitted whole with unchanged offset', () {
    final body = project(page('42|${'x' * 20000}'));
    expect(body['content'], '');
    expect(body['next_offset'], 42);
    expect(
      (body['public_projection'] as Map)['requires_programmatic_processing'],
      true,
    );
  });
  test('already partial native line never gets full-line credit', () {
    final body = project(
      page(
        '42|partial',
        extra: {
          'truncated': true,
          'truncated_by': 'bytes',
          'truncated_lines': true,
          'next_offset': 43,
        },
      ),
    );
    expect(body['content'], '');
    expect(body['next_offset'], 42);
    expect(
      (body['public_projection'] as Map)['original_truncated_lines'],
      true,
    );
    expect(
      (body['public_projection'] as Map)['original_truncated_by'],
      'bytes',
    );
  });
  test('exhausted batch has no metadata exception', () {
    expect(
      projectPublicFileResult(
        page('1|complete'),
        ceilingChars: 12000,
        remainingChars: 0,
      ),
      '',
    );
  });
  test('binary payload omitted whole preserving actual bytes and encoding', () {
    final body = project(
      jsonEncode({
        'path': '/chat/a.bin',
        'revision': 2,
        'encoding': 'base64',
        'bytes': 20000,
        'content_base64': 'A' * 26668,
      }),
    );
    expect(body.containsKey('content_base64'), false);
    expect(body['bytes'], 20000);
    expect(body['encoding'], 'base64');
  });
  test('small binary reads are never inlined either', () {
    final body = project(
      jsonEncode({
        'path': '/chat/a.bin',
        'encoding': 'base64',
        'bytes': 3,
        'content_base64': 'AQID',
      }),
    );
    expect(body.containsKey('content_base64'), false);
    expect(body['path'], '/chat/a.bin');
  });
  test(
    'errors malformed unrecognized and nonconsecutive preserved conservatively',
    () {
      for (final raw in [
        'invalid',
        '{"error":"${'x' * 13000}"}',
        page('not numbered'),
        page('1|a\n3|b'),
        '{"content":"unknown"}',
      ]) {
        expect(
          projectPublicFileResult(raw, ceilingChars: 12000, remainingChars: 0),
          isNull,
        );
      }
    },
  );
  test('small valid native body unchanged and source flags preserved', () {
    final raw = page(
      '20|complete',
      extra: {'truncated': true, 'next_offset': 21},
    );
    expect(
      projectPublicFileResult(raw, ceilingChars: 12000, remainingChars: 12000),
      raw,
    );
  });
  test('unknown large payload fields cannot bypass recognized projection', () {
    final body = project(
      page(
        '1|complete',
        extra: {'arbitrary_body': 'secret-like-synthetic-' * 2000},
      ),
    );
    expect(body.containsKey('arbitrary_body'), false);
    expect(body['content'], '1|complete');
    expect(body['truncated'], false);
    expect(body.containsKey('next_offset'), false);
    expect(jsonEncode(body).length, lessThanOrEqualTo(12000));
  });
  test(
    'remaining budget caps full lines and constructor ceiling is configurable',
    () {
      final raw = page(
        List.generate(100, (i) => '${i + 1}|${'x' * 100}').join('\n'),
      );
      final body =
          jsonDecode(
                projectPublicFileResult(
                  raw,
                  ceilingChars: 800,
                  remainingChars: 1000,
                )!,
              )
              as Map;
      expect(jsonEncode(body).length, lessThanOrEqualTo(800));
      expect(body['next_offset'], greaterThan(1));
      final smaller = project(raw, remaining: 900);
      expect(jsonEncode(smaller).length, lessThanOrEqualTo(900));
    },
  );
  test(
    'meaningful native note retained and oversized metadata conservatively rejected',
    () {
      final raw = page(
        '1|${'x' * 20000}',
        extra: {'note': 'Native extraction note'},
      );
      expect(project(raw)['note'], 'Native extraction note');
      expect(
        projectPublicFileResult(
          page('1|large', extra: {'note': 'x' * 5000}),
          ceilingChars: 12000,
          remainingChars: 0,
        ),
        isNull,
      );
    },
  );
  test(
    'advertised read contract distinguishes public projection and raw limits',
    () {
      final properties =
          (readFileToolSchema['parameters'] as Map)['properties'] as Map;
      expect(properties.keys.toSet(), {'path', 'offset', 'limit', 'encoding'});
      expect((properties['limit'] as Map)['default'], 2000);
      expect((properties['limit'] as Map)['maximum'], 2000);
      expect((properties['encoding'] as Map)['enum'], ['base64']);
      final description = readFileToolSchema['description'] as String;
      for (final term in [
        '12000',
        '4096',
        'next_offset',
        'public_projection',
        'truncated_lines',
        '8 MB',
        'If execute_code is available',
      ]) {
        expect(description, contains(term));
      }
      expect(
        writeFileToolSchema['description'],
        contains('Omitted public lines/bytes do not count'),
      );
    },
  );

  test('a repeat-call stub is plain text, not a parse failure', () {
    // The 1.5.157 phone logged agent.orchestrator_run.degraded
    // failureType=FormatException when an identical read_file was replaced
    // by the guardrail's stub plus its notice.
    final events = <String>[];
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      events.add(event);
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);

    final projected = projectPublicFileResult(
      '${repeatedResultStub('call_1')}\nRepeated identical call.',
      ceilingChars: 12000,
      remainingChars: 200000,
    );

    expect(projected, isNull);
    expect(events.where((e) => e.contains('orchestrator_run')), isEmpty);
  });

  test('only the repeat-call stub is skipped; other text still fails', () {
    expect(isRepeatedResultStub(repeatedResultStub('call_9')), isTrue);
    expect(
      isRepeatedResultStub('  ${repeatedResultStub('c')}\nnotice'),
      isTrue,
    );
    expect(isRepeatedResultStub('malformed delivery'), isFalse);
    expect(isRepeatedResultStub('{"path":"/chat/a.txt"}'), isFalse);
  });
}
