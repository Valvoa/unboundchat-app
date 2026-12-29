// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/sync/presigned_s3_blob_store.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';

class _Dio extends Mock implements Dio {
  @override
  BaseOptions options = BaseOptions();
}

void main() {
  const logical = 'owner/workspace/file/1/v3/file.bin';
  const physical =
      'owner/.sync-generation/7/cccccccc-cccc-4ccc-8ccc-cccccccccccc/workspace/file/1/v3/file.bin';
  setUpAll(() => registerFallbackValue(Options()));

  Map<String, dynamic> signature({
    String key = physical,
    String generation = '7',
  }) => {
    'url': 'https://store.test/upload',
    'storageKey': key,
    'resetGeneration': generation,
    'headers': {
      'content-length': '4',
      'content-type': 'application/octet-stream',
    },
  };

  _Dio dio({Future<void> Function()? afterPut}) {
    final value = _Dio();
    when(
      () => value.put<void>(
        any(),
        data: any(named: 'data'),
        options: any(named: 'options'),
      ),
    ).thenAnswer((_) async {
      await afterPut?.call();
      return Response<void>(
        statusCode: 200,
        requestOptions: RequestOptions(path: '/upload'),
      );
    });
    return value;
  }

  PresignedS3BlobStore store(_Dio value, BlobFunctionInvoker invoke) =>
      PresignedS3BlobStore(
        supabase: SupabaseClient(
          'https://synthetic.supabase.co',
          'synthetic-anon',
        ),
        dio: value,
        invokeFunction: invoke,
        retryDelay: (_) async {},
      );

  test(
    'generation upload returns only the finalized immutable physical key',
    () async {
      final operations = <String>[];
      final value = dio(afterPut: () async => operations.add('put'));
      final sut = store(value, (action, body) async {
        operations.add(action);
        expect(body['resetGeneration'], '7');
        if (action == 'sign-upload') {
          expect(body['key'], logical);
          return signature();
        }
        expect(action, 'finalize-upload');
        expect(body['storageKey'], physical);
        return {'storageKey': physical, 'resetGeneration': '7'};
      });
      expect(
        await sut.putGenerationObject(
          logical,
          Uint8List(4),
          resetGeneration: 7,
        ),
        physical,
      );
      expect(operations, ['sign-upload', 'put', 'finalize-upload']);
    },
  );

  test(
    'invalid owner generation or logical path contracts prevent any PUT',
    () async {
      for (final invalid in [
        signature(key: physical.replaceFirst('owner/', 'foreign/')),
        signature(generation: '8'),
        signature(
          key: physical.replaceFirst('/workspace/file/', '/workspace/other/'),
        ),
        signature(
          key: physical.replaceFirst(
            'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
            'not-an-upload',
          ),
        ),
      ]) {
        final value = dio();
        final sut = store(value, (_, _) async => invalid);
        await expectLater(
          sut.putGenerationObject(logical, Uint8List(4), resetGeneration: 7),
          throwsA(isA<RemoteBlobStoreException>()),
        );
        verifyNever(
          () => value.put<void>(
            any(),
            data: any(named: 'data'),
            options: any(named: 'options'),
          ),
        );
      }
    },
  );

  test(
    'generation replacement during admitted PUT prevents finalized publication',
    () async {
      var generation = 7;
      final value = dio(afterPut: () async => generation = 8);
      var attempts = 0;
      final sut = store(value, (action, body) async {
        attempts++;
        if (action == 'sign-upload') return signature();
        expect(generation, 8);
        throw const FunctionException(
          status: 409,
          details: {'error': 'stale_reset_generation'},
        );
      });
      await expectLater(
        sut.putGenerationObject(logical, Uint8List(4), resetGeneration: 7),
        throwsA(isA<RemoteBlobStoreException>()),
      );
      expect(attempts, 2);
    },
  );

  test(
    'changed finalization key cannot be returned as committed bytes',
    () async {
      final sut = store(
        dio(),
        (action, _) async => action == 'sign-upload'
            ? signature()
            : {
                'storageKey': physical.replaceFirst(
                  'cccccccc-cccc',
                  'dddddddd-dddd',
                ),
                'resetGeneration': '7',
              },
      );
      await expectLater(
        sut.putGenerationObject(logical, Uint8List(4), resetGeneration: 7),
        throwsA(isA<RemoteBlobStoreException>()),
      );
    },
  );

  test(
    'history receipt preserves unknown issued PUT cleanup debt after purge',
    () async {
      final sut = store(dio(), (action, body) async {
        expect(action, 'forget-workspace');
        expect(body, {'syncId': 'file'});
        return {'deleted': 2, 'pending': 2};
      });
      final receipt = await sut.forgetWorkspaceHistory('file');
      expect(receipt.deletedCount, 2);
      expect(receipt.pendingCount, 2);
    },
  );

  test(
    'legacy upload contract stays distinct from generation publication',
    () async {
      final actions = <String>[];
      final sut = store(dio(), (action, body) async {
        actions.add(action);
        expect(body.containsKey('resetGeneration'), isFalse);
        return signature()
          ..remove('resetGeneration')
          ..remove('storageKey');
      });
      await sut.putObject(logical, Uint8List(4));
      expect(actions, ['sign-upload']);
    },
  );
}
