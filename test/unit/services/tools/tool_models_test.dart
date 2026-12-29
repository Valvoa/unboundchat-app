// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/tools/tool_models.dart';

void main() {
  group('ToolDefinition', () {
    test('toJson produces correct OpenRouter format', () {
      const def = ToolDefinition(
        name: 'test_tool',
        description: 'A test tool',
        parametersSchema: {
          'type': 'object',
          'properties': {
            'input': {'type': 'string'},
          },
        },
      );

      final json = def.toJson();
      expect(json['type'], 'function');
      expect(json['function']['name'], 'test_tool');
      expect(json['function']['description'], 'A test tool');
      expect(json['function']['parameters'], isA<Map>());
    });
  });

  group('ToolCall', () {
    test('fromJson with string arguments', () {
      final json = {
        'id': 'call_123',
        'function': {'name': 'memory_store', 'arguments': '{"key": "value"}'},
      };
      final call = ToolCall.fromJson(json);
      expect(call.id, 'call_123');
      expect(call.name, 'memory_store');
      expect(call.arguments, {'key': 'value'});
    });

    test('fromJson with Map arguments', () {
      final json = {
        'id': 'call_456',
        'function': {
          'name': 'memory_query',
          'arguments': {'category': 'notes'},
        },
      };
      final call = ToolCall.fromJson(json);
      expect(call.name, 'memory_query');
      expect(call.arguments, {'category': 'notes'});
    });

    test('fromJson with null arguments defaults to empty map', () {
      final json = {
        'id': 'call_789',
        'function': {'name': 'test', 'arguments': null},
      };
      final call = ToolCall.fromJson(json);
      expect(call.arguments, isEmpty);
    });

    test('fromJson with missing function defaults gracefully', () {
      final json = <String, dynamic>{};
      final call = ToolCall.fromJson(json);
      expect(call.id, '');
      expect(call.name, '');
      expect(call.arguments, isEmpty);
    });

    test('toJson encodes arguments as string', () {
      const call = ToolCall(
        id: 'call_1',
        name: 'test',
        arguments: {'key': 'value'},
      );
      final json = call.toJson();
      expect(json['id'], 'call_1');
      expect(json['type'], 'function');
      expect(json['function']['name'], 'test');
      final decodedArgs = jsonDecode(json['function']['arguments'] as String);
      expect(decodedArgs, {'key': 'value'});
    });

    test('fromJson -> toJson roundtrip preserves data', () {
      final original = {
        'id': 'call_rt',
        'function': {
          'name': 'memory_query',
          'arguments': '{"category": "notes", "limit": 5}',
        },
      };
      final call = ToolCall.fromJson(original);
      final json = call.toJson();
      expect(json['id'], 'call_rt');
      expect(json['function']['name'], 'memory_query');
      final args =
          jsonDecode(json['function']['arguments'] as String)
              as Map<String, dynamic>;
      expect(args['category'], 'notes');
      expect(args['limit'], 5);
    });

    test('toString omits raw argument values', () {
      const call = ToolCall(
        id: 'call_1',
        name: 'memory_store',
        arguments: {
          'data': {'text': 'private note'},
          'category': 'personal',
        },
      );

      final text = call.toString();

      expect(text, contains('call_1'));
      expect(text, contains('argKeys'));
      expect(text, isNot(contains('private note')));
      expect(text, isNot(contains('personal')));
    });
  });

  group('ToolResult', () {
    test('stores toolCallId and content', () {
      const result = ToolResult(toolCallId: 'call_1', content: 'Success');
      expect(result.toolCallId, 'call_1');
      expect(result.content, 'Success');
    });

    test('toString includes id and omits raw content', () {
      const result = ToolResult(toolCallId: 'call_1', content: 'data');
      expect(result.toString(), contains('call_1'));
      expect(result.toString(), contains('contentBytes'));
      expect(result.toString(), isNot(contains('data')));
    });
  });
}
