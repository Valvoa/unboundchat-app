// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/agent_json_schema_validator.dart';
import 'package:unboundchat/services/agent/runtime/delegation/delegation_output_schema.dart';

void main() {
  final optionalStringSchema = <String, dynamic>{
    'type': 'object',
    'properties': {
      'name': {'type': 'string', 'minLength': 1},
      'status': {
        'type': 'string',
        'enum': ['ready'],
      },
    },
  };

  test('output validates optional empty strings without normalization', () {
    expect(
      validateDelegationOutput('{"name":"","status":""}', optionalStringSchema),
      [r'$.name needs at least 1 characters', r'$.status must be one of ready'],
    );
    expect(validateDelegationOutput('{}', optionalStringSchema), isEmpty);
    expect(
      validateDelegationOutput(
        '{"name":"one","status":"ready"}',
        optionalStringSchema,
      ),
      isEmpty,
    );
  });

  test('output validates optional empty strings inside array objects', () {
    expect(
      validateDelegationOutput('[{"name":"","status":""}]', {
        'type': 'array',
        'items': optionalStringSchema,
      }),
      [
        r'$[0].name needs at least 1 characters',
        r'$[0].status must be one of ready',
      ],
    );
  });

  test('output validates an empty root string', () {
    expect(validateDelegationOutput('""', {'type': 'string', 'minLength': 1}), [
      r'$ needs at least 1 characters',
    ]);
  });

  test('argument validation still normalizes optional empty strings', () {
    final arguments = <String, dynamic>{'name': '', 'status': ''};
    expect(validateAgentArguments(optionalStringSchema, arguments), isEmpty);
    expect(arguments, {'name': '', 'status': ''});
  });

  test('array output schema accepts a fenced JSON array', () {
    final errors = validateDelegationOutput('```json\n[{"name":"one"}]\n```', {
      'type': 'array',
      'minItems': 1,
      'items': {
        'type': 'object',
        'required': ['name'],
        'properties': {
          'name': {'type': 'string'},
        },
      },
    });
    expect(errors, isEmpty);
  });

  test('output schema names missing required fields for one correction', () {
    final errors = validateDelegationOutput('{"count":2}', {
      'type': 'object',
      'required': ['name'],
      'properties': {
        'name': {'type': 'string'},
      },
    });
    expect(errors, contains(r'$.name is required'));
  });
}
