// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/agent_json_schema_validator.dart';
import 'package:unboundchat/services/agent/runtime/tool_schemas/hermes_tool_schemas.dart';

Object? sample(Map<String, dynamic> schema) {
  if (schema['enum'] case final List choices when choices.isNotEmpty) {
    return choices.first;
  }
  if (schema['anyOf'] case final List branches when branches.isNotEmpty) {
    return sample((branches.first as Map).cast<String, dynamic>());
  }
  return switch (schema['type']) {
    'object' => <String, Object?>{
      for (final name in (schema['required'] as List? ?? const []))
        name as String: sample(
          ((schema['properties'] as Map)[name] as Map).cast<String, dynamic>(),
        ),
    },
    'array' => [
      for (var i = 0; i < (schema['minItems'] as int? ?? 0); i++)
        sample((schema['items'] as Map).cast<String, dynamic>()),
    ],
    'string' => 'x' * (schema['minLength'] as int? ?? 1),
    'integer' => schema['minimum'] as int? ?? 1,
    'number' => schema['minimum'] as num? ?? 1,
    'boolean' => true,
    _ => null,
  };
}

void main() {
  test('shared cleanup keeps empty strings the schema accepts', () {
    const schema = <String, dynamic>{
      'type': 'object',
      'required': ['path'],
      'properties': {
        'path': {'type': 'string'},
        'content': {'type': 'string'},
        'mode': {
          'type': 'string',
          'enum': ['a', 'b'],
        },
      },
    };
    const input = <String, dynamic>{
      'path': '/chat/a',
      'content': '',
      'mode': '',
    };
    expect(normalizeAgentArguments(schema, input), {
      'path': '/chat/a',
      'content': '',
    });
    expect(normalizeAgentArguments(schema, input, anyEmptyOptional: true), {
      'path': '/chat/a',
    });
  });

  test('phone shared cleanup removes only declared optional empty strings', () {
    const schema = <String, dynamic>{
      'type': 'object',
      'additionalProperties': false,
      'required': ['ref'],
      'properties': {
        'ref': {'type': 'string', 'minLength': 1},
        'voice': {'type': 'string', 'minLength': 1},
        'token': {'type': 'string', 'minLength': 1},
        'rows': {
          'type': 'array',
          'items': {
            'type': 'object',
            'required': ['text'],
            'properties': {
              'text': {'type': 'string', 'minLength': 1},
              'note': {'type': 'string', 'minLength': 1},
            },
          },
        },
      },
    };
    const input = <String, dynamic>{
      'ref': 'e5',
      'voice': '',
      'token': ' ',
      'rows': [
        {'text': 'text', 'note': ''},
      ],
    };
    expect(validateAgentArguments(schema, input), isEmpty);
    final cleaned = normalizeAgentArguments(schema, input);
    expect(cleaned, {
      'ref': 'e5',
      'token': ' ',
      'rows': [
        {'text': 'text'},
      ],
    });
    expect(input['voice'], '');
    expect(normalizeAgentArguments(schema, cleaned), cleaned);
    expect(validateAgentArguments(schema, {'ref': ''}).single, contains('ref'));
    expect(
      validateAgentArguments(schema, {'ref': 'e5', 'unknown': ''}).single,
      contains('unknown'),
    );
    expect(
      validateAgentArguments(schema, {
        'ref': 'e5',
        'rows': [
          {'text': ''},
        ],
      }).single,
      contains('rows[0].text'),
    );
  });

  test('kernel validator accepts a valid sample for every Hermes schema', () {
    for (final entry in hermesToolSchemas.entries) {
      final params = (entry.value['parameters'] as Map).cast<String, dynamic>();
      final value = sample(params) as Map<String, Object?>;
      expect(
        validateAgentArguments(params, value.cast<String, dynamic>()),
        isEmpty,
        reason: entry.key,
      );
    }
  });
}
