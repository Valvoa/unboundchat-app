// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/tools/native_tool_catalog.dart';

RuntimeToolSpec fixture(String name, {Map<String, Object?>? schema}) =>
    RuntimeToolSpec(
      name: name,
      functionSchema:
          schema ??
          {
            'type': 'function',
            'function': {
              'name': name,
              'description': 'Read workspace text',
              'parameters': {
                'type': 'object',
                'properties': {
                  'path': {'type': 'string'},
                },
                'required': ['path'],
              },
            },
          },
      binding: const KernelDirectBinding('native_read'),
      parallelClass: ToolParallelClass.pathScopedReader,
      effectClass: ToolEffectClass.readOnly,
      kernelNames: {'native_read'},
      familyId: 'workspace',
      untrustedOutput: true,
      resultSpillChars: 1234,
    );

void main() {
  test(
    'catalog preserves authority and freezes source and returned schema',
    () {
      final source = fixture('read_file');
      final catalog = NativeToolCatalog.fromFilteredSpecs([source]);
      final resolved = catalog.resolve('read_file');
      expect(identical(resolved.binding, source.binding), isTrue);
      expect(resolved.parallelClass, source.parallelClass);
      expect(resolved.effectClass, source.effectClass);
      expect(resolved.kernelNames, source.kernelNames);
      expect(resolved.familyId, source.familyId);
      expect(resolved.untrustedOutput, isTrue);
      expect(resolved.resultSpillChars, 1234);
      final original = source.functionSchema['function']! as Map;
      original['description'] = 'Changed outside catalog';
      final frozen = catalog.describe('read_file')['function']! as Map;
      expect(frozen['description'], 'Read workspace text');
      expect(() => frozen['description'] = 'Changed', throwsUnsupportedError);
      expect(() => resolved.kernelNames.add('foreign'), throwsUnsupportedError);
      final parameters = frozen['parameters'] as Map;
      expect(
        () => (parameters['required'] as List).add('foreign'),
        throwsUnsupportedError,
      );
    },
  );

  test('filtered scope excludes unavailable tools and alias expansion', () {
    final catalog = NativeToolCatalog.fromFilteredSpecs([fixture('read_file')]);
    expect(() => catalog.resolve('write_file'), throwsFormatException);
    expect(() => catalog.describe('read'), throwsFormatException);
    expect(catalog.search('write'), isEmpty);
  });

  test('stable lexical tie and exact matching independent of input order', () {
    final a = NativeToolCatalog.fromFilteredSpecs([
      fixture('b_read'),
      fixture('a_read'),
    ]);
    final b = NativeToolCatalog.fromFilteredSpecs([
      fixture('a_read'),
      fixture('b_read'),
    ]);
    expect(a.names, ['a_read', 'b_read']);
    expect(a.search('workspace'), b.search('workspace'));
    expect(a.search('b_read').first, 'b_read');
  });

  test('duplicate recursive malformed and mismatched schemas refuse', () {
    for (final specs in [
      [fixture('read_file'), fixture('read_file')],
      [fixture('tool_search')],
      [fixture('bad.name')],
      [fixture('read_file', schema: fixture('other').functionSchema)],
      [
        fixture('read_file', schema: {'type': 'function'}),
      ],
    ]) {
      expect(
        () => NativeToolCatalog.fromFilteredSpecs(specs),
        throwsFormatException,
      );
    }
    expect(
      () => freezeNativeJson({r'$ref': '#/hidden'}),
      throwsFormatException,
    );
    final cyclic = <Object?>[];
    cyclic.add(cyclic);
    expect(() => freezeNativeJson(cyclic), throwsFormatException);
    expect(() => freezeNativeJson(double.nan), throwsFormatException);
  });

  test('catalog and search resource bounds fail rather than truncate', () {
    expect(
      () => NativeToolCatalog.fromFilteredSpecs(
        List.generate(257, (i) => fixture('tool_$i')),
      ),
      throwsFormatException,
    );
    final catalog = NativeToolCatalog.fromFilteredSpecs([]);
    for (final query in ['', 'x' * 2001]) {
      expect(() => catalog.search(query), throwsFormatException);
    }
    expect(() => catalog.search('read', limit: 26), throwsFormatException);
    expect(catalog.search('read'), isEmpty);
  });
}
