// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tools/native_tool_catalog.dart';
import 'package:unboundchat/services/agent/runtime/tools/native_tool_discovery_schemas.dart';

import 'native_tool_catalog_test.dart' show fixture;

void main() {
  test('stock names and strict immutable wire shapes', () {
    final schemas = NativeToolDiscoverySchemas.schemas;
    expect(schemas.map((s) => (s['function'] as Map)['name']), [
      'tool_search',
      'tool_describe',
      'tool_call',
    ]);
    final parameters = (schemas[2]['function'] as Map)['parameters'] as Map;
    expect(parameters['required'], ['calls']);
    expect(parameters['additionalProperties'], isFalse);
    expect(() => schemas.clear(), throwsUnsupportedError);
    expect(() => parameters['required'] = [], throwsUnsupportedError);
  });

  test('only supported singleton normalization and strict limits', () {
    expect(NativeToolDiscoverySchemas.queries({'queries': 'read'}), ['read']);
    expect(NativeToolDiscoverySchemas.names({'names': 'read_file'}), [
      'read_file',
    ]);
    expect(NativeToolDiscoverySchemas.searchLimit({}), 5);
    for (final value in [
      null,
      [],
      [' '],
      [' read '],
      [1],
      List.filled(8, 'read'),
    ]) {
      expect(
        () => NativeToolDiscoverySchemas.queries({'queries': value}),
        throwsFormatException,
      );
    }
    for (final limit in [null, 0, 26, 1.0, true, '5']) {
      expect(
        () => NativeToolDiscoverySchemas.queries({
          'queries': 'read',
          'limit': limit,
        }),
        throwsFormatException,
      );
    }
    expect(
      () => NativeToolDiscoverySchemas.names({
        'names': ['read', 'read'],
      }),
      throwsFormatException,
    );
    expect(
      () => NativeToolDiscoverySchemas.names({'names': 'read', 'alias': 'x'}),
      throwsFormatException,
    );
  });

  test(
    'complete batch membership and exact native names admitted atomically',
    () {
      final catalog = NativeToolCatalog.fromFilteredSpecs([
        fixture('read_file'),
      ]);
      final arguments = <String, Object?>{'path': '/chat/source.txt'};
      final calls = NativeToolDiscoverySchemas.calls({
        'calls': [
          {'name': 'read_file', 'arguments': arguments},
        ],
      }, catalog);
      arguments['path'] = '/foreign';
      expect(calls.single.arguments['path'], '/chat/source.txt');
      expect(
        () => calls.single.arguments['path'] = '/foreign',
        throwsUnsupportedError,
      );
      for (final name in ['unknown', 'read', 'tool_call', 'tool_describe']) {
        expect(
          () => NativeToolDiscoverySchemas.calls({
            'calls': [
              {'name': 'read_file', 'arguments': <String, Object?>{}},
              {'name': name, 'arguments': <String, Object?>{}},
            ],
          }, catalog),
          throwsFormatException,
        );
      }
    },
  );

  test('invalid structural argument dialect and oversized batches refuse', () {
    final catalog = NativeToolCatalog.fromFilteredSpecs([fixture('read_file')]);
    for (final raw in [
      [],
      {},
      [
        {'name': 'read_file', 'arguments': '{}'},
      ],
      [
        {'name': 'read_file', 'arguments': {}, 'alias': 'x'},
      ],
      List.generate(11, (_) => {'name': 'read_file', 'arguments': {}}),
    ]) {
      expect(
        () => NativeToolDiscoverySchemas.calls({'calls': raw}, catalog),
        throwsFormatException,
      );
    }
    expect(
      () => NativeToolDiscoverySchemas.calls({
        'calls': [
          {
            'name': 'read_file',
            'arguments': {'path': 'x' * 100001},
          },
        ],
      }, catalog),
      throwsFormatException,
    );
  });

  test(
    'structural decoding does not pretend to validate underlying schema',
    () {
      final catalog = NativeToolCatalog.fromFilteredSpecs([
        fixture('read_file'),
      ]);
      final decoded = NativeToolDiscoverySchemas.calls({
        'calls': [
          {'name': 'read_file', 'arguments': <String, Object?>{}},
        ],
      }, catalog);
      expect(
        decoded.single.arguments,
        isEmpty,
      ); // Required path is future native admission.
    },
  );
}
