// SPDX-License-Identifier: MIT
import '../../../helpers/agent_tool_label_fixture.dart';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/logging/log_events/agent_tool_argument_events.dart';

String _shape(Map<String, LogValue> fields) => fields.entries
    .where((entry) => RegExp(r'^shape[0-9]+$').hasMatch(entry.key))
    .map((entry) => entry.value.encoded)
    .join();

void main() {
  test('fingerprint contains sorted names and types, never scalar values', () {
    final args = {
      'z': null,
      'flag': true,
      'count': 34789231,
      'tasks': [
        {
          'goal': 'sk-proj-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          'context': 'https://private.example/path',
          'output_schema': {'x': 42},
        },
      ],
      '/home/private/person': 'private content',
      'config': {'path': '/home/private/secret.txt', 'ratio': 0.1234},
    };
    final fields = toolArgumentRejectionFields(
      rejectionCode: 'invalid_arguments',
      arguments: args,
      rawLength: jsonEncode(args).length,
    );
    final text = fields.values.map((v) => v.encoded).join(' ');
    expect(_shape(fields), contains('tasks.array'));
    expect(_shape(fields), contains('tasks.item.object'));
    expect(_shape(fields), contains('tasks.item.goal.string'));
    expect(_shape(fields), contains('config.path.string'));
    expect(_shape(fields), contains('count.number'));
    expect(_shape(fields), contains('flag.bool'));
    expect(_shape(fields), contains('other.string'));
    expect(_shape(fields), isNot(contains('output_schema.x')));
    for (final value in [
      'sk-proj-',
      'private.example',
      '/home/',
      '34789231',
      '0.1234',
      'private content',
    ]) {
      expect(text, isNot(contains(value)));
    }
    expect(fields.values.every((v) => v.encoded.length <= 80), true);
  });

  test('missing fields and wrong types have safe paths', () {
    const schema = {
      'type': 'object',
      'required': ['tasks'],
      'properties': {
        'tasks': {
          'type': 'array',
          'items': {
            'type': 'object',
            'required': ['goal'],
            'properties': {
              'goal': {'type': 'string'},
            },
          },
        },
      },
    };
    for (final input in [
      {'tasks': 'secret'},
      {
        'tasks': ['secret'],
      },
      {
        'tasks': [
          {'task': 'secret'},
        ],
      },
    ]) {
      final fields = toolArgumentRejectionFields(
        rejectionCode: 'invalid_arguments',
        arguments: input,
        rawLength: 0,
        schema: schema,
      );
      expect(fields['offendingPath']!.encoded, startsWith('root.tasks'));
      if ((input['tasks'] as dynamic) is List &&
          (input['tasks'] as List).first is Map) {
        expect(fields['missingRequired']!.encoded, 'root.tasks.item.goal');
      }
    }
  });

  test('schema bounds identify the field without logging numbers', () {
    final fields = toolArgumentRejectionFields(
      rejectionCode: 'invalid_arguments',
      arguments: {'limit': 987654321},
      rawLength: 0,
      schema: {
        'type': 'object',
        'properties': {
          'limit': {'type': 'integer', 'minimum': 1, 'maximum': 10},
        },
      },
    );
    expect(fields['offendingPath']!.encoded, 'root.limit');
    expect(
      fields.values.map((v) => v.encoded).join(' '),
      isNot(contains('987654321')),
    );
  });

  test('unknown and unsafe keys have a bounded, content-free path', () {
    final fields = toolArgumentRejectionFields(
      rejectionCode: 'invalid_arguments',
      arguments: {'https://secret.example/private': 'hidden'},
      rawLength: 32,
      schema: {'type': 'object', 'additionalProperties': false},
    );
    expect(fields['offendingPath']!.encoded, 'root.other');
    expect(_shape(fields), 'other.string');
  });

  test('identifier keys and supplied schemas cannot expand the vocabulary', () {
    const privateKey = 'patient_alice_hiv_positive';
    for (final schema in <Map>[
      {'type': 'object', 'additionalProperties': false},
      {
        'type': 'object',
        'properties': {
          privateKey: {'type': 'string'},
        },
        'required': [privateKey],
      },
    ]) {
      for (final arguments in [
        {privateKey: true},
        <String, Object?>{},
      ]) {
        final fields = toolArgumentRejectionFields(
          rejectionCode: 'invalid_arguments',
          arguments: arguments,
          rawLength: 0,
          schema: schema,
        );
        expect(fields['tool']!.encoded, 'unknown_tool');
        expect(
          fields.values.map((v) => v.encoded).join(' '),
          isNot(contains(privateKey)),
        );
        if (arguments.isNotEmpty) {
          expect(_shape(fields), 'other.bool');
          expect(fields['offendingPath']!.encoded, 'root.other');
        } else if (schema.containsKey('required')) {
          expect(fields['missingRequired']!.encoded, 'root.other');
        }
      }
    }
  });

  test('key count and total fingerprint size are bounded', () {
    final fields = toolArgumentRejectionFields(
      rejectionCode: 'invalid_arguments',
      rawLength: 10000,
      arguments: {
        for (var i = 0; i < 100; i++) 'field_${'long_' * 7}$i': {'child': true},
      },
    );
    expect(_shape(fields).length, lessThanOrEqualTo(512));
    expect(
      _shape(fields)
          .split('-')
          .every(
            (entry) => RegExp(
              r'\.(object|array|string|number|bool|null)$',
            ).hasMatch(entry),
          ),
      true,
    );
    expect(fields['shapeTruncated']!.encoded, 'true');
    expect(fields.length, lessThanOrEqualTo(14));
  });

  test(
    'one event reaches full diagnostics even with logging switched off',
    () async {
      final root = await Directory('build').createTemp('argument-export-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/app_logs.txt');
      await file.create();
      final logger = AppLogger.forTesting(logFile: file);
      logger.updateSettings(const LogSettings(loggingEnabled: false));
      final scope = ToolArgumentLogScope(
        toolName: 'delegate_task',
        toolLabel: registeredToolLabel('delegate_task'),
        arguments: {
          'patient_alice_hiv_positive': true,
          'tasks': [
            {'patient_bob_private_diagnosis': true},
            'SECRET_LOOKING_VALUE',
            'https://private.example',
            '/home/private',
          ],
        },
        rawLength: 91,
        logger: logger,
      );
      scope.run(() {
        scope.record('invalid_arguments');
        scope.record('tool_result_error');
      });
      await logger.waitForPendingWrites();
      // This is the exact content source used by fullDiagnostic export.
      final exported = await logger.getLogContent();
      expect(
        RegExp('event=agent.tool_arguments.degraded').allMatches(exported),
        hasLength(1),
      );
      expect(exported, contains('tool=delegate_task'));
      expect(exported, contains('tasks.item.string'));
      expect(exported, contains('other.bool'));
      expect(exported, contains('tasks.item.other.bool'));
      expect(exported, isNot(contains('patient_alice_hiv_positive')));
      expect(exported, isNot(contains('patient_bob_private_diagnosis')));
      ToolArgumentLogScope(
        toolName: 'patient_alice_hiv_positive',
        arguments: const {},
        logger: logger,
      ).record('invalid_arguments');
      await logger.waitForPendingWrites();
      final unknownToolExport = await logger.getLogContent();
      expect(unknownToolExport, contains('tool=unknown_tool'));
      expect(unknownToolExport, isNot(contains('patient_alice_hiv_positive')));
      expect(exported, isNot(contains('SECRET_LOOKING_VALUE')));
      expect(exported, isNot(contains('private.example')));
      expect(exported, isNot(contains('/home/private')));
    },
  );
}
