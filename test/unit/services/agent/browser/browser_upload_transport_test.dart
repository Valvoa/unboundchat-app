// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/services/agent/browser/browser_upload_transport.dart';

void main() {
  final file = BrowserUploadFile(
    id: 'f1',
    name: 'proof.txt',
    mime: 'text/plain',
    bytes: Uint8List.fromList([97, 98, 99]),
  );
  final binding = <String, Object?>{
    'doc': 'document',
    'accept': '.txt',
    'signature': 'field',
    'origin': 'https://example.org',
  };

  test('exact Unicode review labels survive persisted draft sanitization', () {
    final name = 'réport 📄 ${'长' * 170}.txt';
    final origin = 'https://${'a' * 60}.${'b' * 60}.example.org:8443';
    final selected = BrowserUploadFile(
      id: 'unicode',
      name: name,
      mime: 'text/plain',
      bytes: Uint8List(0),
    );
    final context = sanitizeAgentExternalActionContext(
      jsonDecode(jsonEncode(browserUploadPreviewContext(selected, origin))),
    );
    expect(context['operation'], 'upload');
    for (final entry in {'name': name, 'origin': origin}.entries) {
      final encoded = context.entries
          .where((token) => token.key.startsWith('upload_${entry.key}_'))
          .map((token) => token.value)
          .join();
      expect(
        utf8.decode(base64Url.decode(base64Url.normalize(encoded))),
        entry.value,
      );
    }
    expect(context.length, lessThan(24));
  });

  test(
    'WebView2 assigns once to the resolved object and reads exact metadata',
    () async {
      final root = await Directory('build').createTemp('upload-test-');
      addTearDown(() => root.delete(recursive: true));
      final calls = <String>[];
      final result = await BrowserCdpUploadTransport(
        directory: () async => root,
        isCurrent: () => true,
        settlement: () => null,
        resolve: () async => (objectId: 'exact-object', binding: binding),
        transport: (method, args) async {
          calls.add(method);
          expect(args['objectId'], 'exact-object');
          if (method == 'DOM.setFileInputFiles') {
            final path = (args['files'] as List).single as String;
            expect(await File(path).readAsBytes(), [97, 98, 99]);
            if (!Platform.isWindows) {
              expect((await File(path).stat()).mode & 511, 384);
            }
            return <String, Object?>{};
          }
          return {
            'result': {
              'value': {
                'files': [
                  {'name': 'proof.txt', 'size': 3},
                ],
              },
            },
          };
        },
      ).assign(expected: binding, file: file);
      expect(result['code'], 'OK');
      expect(calls, ['DOM.setFileInputFiles', 'Runtime.callFunctionOn']);
      expect(await root.list().toList(), isEmpty);
    },
  );

  for (final name in [
    '📎' * 70 + '.txt',
    'reserved?.txt',
    'CON',
    'AUX.txt',
    'LPT².txt',
    'trail.',
  ]) {
    test('WebView2 refuses unsupported leaf before staging: $name', () async {
      final root = await Directory('build').createTemp('upload-test-');
      addTearDown(() => root.delete(recursive: true));
      var calls = 0;
      final result =
          await BrowserCdpUploadTransport(
            directory: () async => root,
            isCurrent: () => true,
            settlement: () => null,
            resolve: () async => (objectId: 'exact', binding: binding),
            transport: (method, args) async {
              calls++;
              return null;
            },
          ).assign(
            expected: binding,
            file: BrowserUploadFile(
              id: 'f1',
              name: name,
              mime: 'text/plain',
              bytes: Uint8List.fromList([97, 98, 99]),
            ),
          );
      expect(result['code'], 'INVALID');
      expect(calls, 0);
      expect(await root.list().toList(), isEmpty);
    });
  }

  test(
    'changed field refuses before CDP; file cleanup still settles',
    () async {
      final root = await Directory('build').createTemp('upload-test-');
      addTearDown(() => root.delete(recursive: true));
      var sends = 0;
      final result = await BrowserCdpUploadTransport(
        directory: () async => root,
        isCurrent: () => true,
        settlement: () => null,
        resolve: () async =>
            (objectId: 'new', binding: {...binding, 'signature': 'other'}),
        transport: (method, args) async {
          sends++;
          return null;
        },
      ).assign(expected: binding, file: file);
      expect(result['code'], 'UPLOAD_CHANGED');
      expect(sends, 0);
      expect(await root.list().toList(), isEmpty);
    },
  );

  test(
    'cleanup failure records exact debt and blocks another assignment',
    () async {
      final root = await Directory('build').createTemp('upload-test-');
      addTearDown(() async {
        BrowserCdpUploadTransport.cleanupDebt.clear();
        await root.delete(recursive: true);
      });
      var sends = 0;
      final transport = BrowserCdpUploadTransport(
        directory: () async => root,
        isCurrent: () => true,
        settlement: () => null,
        resolve: () async => (objectId: 'exact', binding: binding),
        transport: (method, args) async {
          sends++;
          if (method == 'DOM.setFileInputFiles') {
            final staged = File((args['files'] as List).single as String);
            await staged.parent.delete(recursive: true);
            return <String, Object?>{};
          }
          return {
            'result': {
              'value': {
                'files': [
                  {'name': file.name, 'size': 3},
                ],
              },
            },
          };
        },
      );
      final first = await transport.assign(expected: binding, file: file);
      expect(first['code'], 'OK');
      expect(BrowserCdpUploadTransport.cleanupDebt, hasLength(1));
      expect(
        BrowserCdpUploadTransport.cleanupDebt.single,
        startsWith(root.path),
      );
      final refused = await transport.assign(expected: binding, file: file);
      expect(refused['code'], 'UPLOAD_CHANGED');
      expect(sends, 2);
    },
  );

  test(
    'a lost CDP reply is unknown, never retried, and keeps source until settlement',
    () async {
      final root = await Directory('build').createTemp('upload-test-');
      addTearDown(() => root.delete(recursive: true));
      final pending = Completer<Object?>();
      var sends = 0;
      final result = await BrowserCdpUploadTransport(
        directory: () async => root,
        isCurrent: () => true,
        settlement: () => pending.future,
        resolve: () async => (objectId: 'exact', binding: binding),
        transport: (method, args) async {
          sends++;
          throw TimeoutException('unknown');
        },
      ).assign(expected: binding, file: file);
      expect(result['code'], 'TIMEOUT');
      expect(sends, 1);
      expect(BrowserCdpUploadTransport.cleanupDebt, hasLength(1));
      expect(await root.list().toList(), hasLength(1));
      pending.complete(null);
      for (
        var i = 0;
        i < 100 && BrowserCdpUploadTransport.cleanupDebt.isNotEmpty;
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(BrowserCdpUploadTransport.cleanupDebt, isEmpty);
      expect(await root.list().toList(), isEmpty);
    },
  );

  test('Stop after assignment cannot produce late success', () async {
    final root = await Directory('build').createTemp('upload-test-');
    addTearDown(() => root.delete(recursive: true));
    var current = true;
    final result = await BrowserCdpUploadTransport(
      directory: () async => root,
      isCurrent: () => current,
      settlement: () => null,
      resolve: () async => (objectId: 'exact', binding: binding),
      transport: (method, args) async {
        current = false;
        return null;
      },
    ).assign(expected: binding, file: file);
    expect(result['code'], 'TIMEOUT');
  });

  test(
    'accept checks MIME, wildcard, extension, and rejects a different type',
    () {
      expect(browserUploadAccepts('text/*', file), isTrue);
      expect(browserUploadAccepts('.TXT', file), isTrue);
      expect(browserUploadAccepts('image/png', file), isFalse);
    },
  );
}
