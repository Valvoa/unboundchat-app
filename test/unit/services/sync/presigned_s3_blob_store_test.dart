// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show FunctionException, SupabaseClient;
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/attachment_sync_operation.dart';
import 'package:unboundchat/services/sync/presigned_s3_blob_store.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';

class _MockDio extends Mock implements Dio {
  @override
  BaseOptions options = BaseOptions();
}

final class _TrickleAdapter implements HttpClientAdapter {
  bool cancelled = false;
  int chunks = 0;
  int? chunkLimit;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    awaitFutureCancellation(cancelFuture);
    return ResponseBody(
      Stream<Uint8List>.multi((controller) {
        final timer = Timer.periodic(const Duration(seconds: 1), (timer) {
          chunks++;
          controller.addSync(Uint8List.fromList([1]));
          if (chunks == chunkLimit) {
            timer.cancel();
            controller.closeSync();
          }
        });
        controller.onCancel = timer.cancel;
      }),
      200,
    );
  }

  void awaitFutureCancellation(Future<void>? future) {
    future?.then((_) {
      cancelled = true;
    });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  setUpAll(() {
    registerFallbackValue(Options());
  });

  SupabaseClient client() =>
      SupabaseClient('https://example.supabase.co', 'test-anon-key')
        ..auth.stopAutoRefresh();

  test(
    'upload sends the exact server-signed length and type headers',
    () async {
      final dio = _MockDio();
      when(
        () => dio.put<void>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).thenAnswer(
        (_) async => Response<void>(
          statusCode: 200,
          requestOptions: RequestOptions(path: 'https://storage.test/upload'),
        ),
      );
      final store = PresignedS3BlobStore(
        supabase: client(),
        dio: dio,
        invokeFunction: (action, body) async {
          expect(action, 'sign-upload');
          expect(body['contentLength'], 4);
          return {
            'url': 'https://storage.test/upload',
            'headers': {
              'content-length': '4',
              'content-type': 'application/octet-stream',
            },
            'expiresIn': 900,
          };
        },
      );

      await store.putObject('user/file', Uint8List.fromList([1, 2, 3, 4]));

      final captured =
          verify(
                () => dio.put<void>(
                  'https://storage.test/upload',
                  data: any(named: 'data'),
                  options: captureAny(named: 'options'),
                ),
              ).captured.single
              as Options;
      expect(captured.headers?[Headers.contentLengthHeader], '4');
      expect(
        captured.headers?[Headers.contentTypeHeader],
        'application/octet-stream',
      );
      expect(captured.connectTimeout, const Duration(seconds: 20));
      expect(
        captured.sendTimeout,
        PresignedS3BlobStore.uploadSendTimeoutForBytes(4),
      );
    },
  );

  for (final dispatched in [false, true]) {
    test(
      'same-generation remote finalize departure probe dispatched=$dispatched',
      () async {
        final dio = _MockDio();
        final entered = Completer<void>();
        final release = Completer<void>();
        final settled = Completer<void>();
        var finalized = false;
        final actions = <String>[];
        const key =
            'user/.sync-generation/3/00000000-0000-4000-8000-000000000000/file';
        final operation = AttachmentSyncOperation(() => true, 'finalize');
        when(
          () => dio.put<void>(
            any(),
            data: any(named: 'data'),
            cancelToken: operation.cancelToken,
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async {
          if (!dispatched) {
            entered.complete();
            await release.future;
          }
          return Response<void>(
            requestOptions: RequestOptions(path: 'fixture'),
          );
        });
        final store = PresignedS3BlobStore(
          supabase: client(),
          dio: dio,
          invokeFunction: (action, body) async {
            actions.add(action);
            expect(body['resetGeneration'], '3');
            if (action == 'sign-upload') {
              expect(body['key'], 'user/file');
              return {
                'url': 'https://storage.test/upload',
                'headers': {
                  'content-length': '4',
                  'content-type': 'application/octet-stream',
                },
                'resetGeneration': '3',
                'storageKey': key,
              };
            }
            expect(action, 'finalize-upload');
            expect(body['storageKey'], key);
            entered.complete();
            await release.future;
            finalized = true;
            return {'storageKey': key, 'resetGeneration': '3'};
          },
        );
        final cancelled = expectLater(
          operation.run(() async {
            try {
              await store.putGenerationObject(
                'user/file',
                Uint8List(4),
                resetGeneration: 3,
              );
            } finally {
              settled.complete();
            }
          }),
          throwsA(same(AttachmentSyncOperation.cancelled)),
        );
        try {
          await entered.future.timeout(const Duration(seconds: 5));
          expect(
            actions,
            dispatched ? ['sign-upload', 'finalize-upload'] : ['sign-upload'],
          );
          final clock = Stopwatch()..start();
          var departed = false;
          final stop = operation.stop().then((_) => departed = true);
          await Future<void>.delayed(Duration.zero);
          expect(departed, isFalse);
          expect(finalized, isFalse);
          await stop;
          expect(
            clock.elapsed,
            greaterThanOrEqualTo(const Duration(seconds: 2)),
          );
          await cancelled;
          expect(finalized, isFalse);
          expect(settled.isCompleted, isFalse);
          debugPrint(
            'finalize owner=user generation=3 dispatched=$dispatched '
            'caller_released_ms=${clock.elapsedMilliseconds} fake_finalized_at_release=false',
          );
        } finally {
          release.complete();
          await cancelled;
          await settled.future;
        }
        expect(
          actions,
          dispatched ? ['sign-upload', 'finalize-upload'] : ['sign-upload'],
        );
        expect(finalized, dispatched);
        debugPrint(
          'finalize owner=user generation=3 dispatched=$dispatched '
          'fake_finalized_after_endpoint_release=$finalized',
        );
      },
    );
  }

  test('retired attachment PUT cannot finalize its signed upload', () async {
    final dio = _MockDio();
    var current = true;
    final operation = AttachmentSyncOperation(() => current, 'signed-put');
    final actions = <String>[];
    when(
      () => dio.put<void>(
        any(),
        data: any(named: 'data'),
        cancelToken: operation.cancelToken,
        options: any(named: 'options'),
      ),
    ).thenAnswer((_) async {
      current = false;
      return Response<void>(requestOptions: RequestOptions(path: 'fixture'));
    });
    final store = PresignedS3BlobStore(
      supabase: client(),
      dio: dio,
      invokeFunction: (action, _) async {
        actions.add(action);
        return {
          'url': 'https://storage.test/upload',
          'headers': {
            'content-length': '4',
            'content-type': 'application/octet-stream',
          },
          'resetGeneration': '3',
          'storageKey':
              'user/.sync-generation/3/00000000-0000-4000-8000-000000000000/file',
        };
      },
    );

    await expectLater(
      operation.run(
        () => store.putGenerationObject(
          'user/file',
          Uint8List(4),
          resetGeneration: 3,
        ),
      ),
      throwsA(same(AttachmentSyncOperation.cancelled)),
    );
    expect(actions, ['sign-upload']);
  });

  test('upload send deadline scales with actual wire bytes', () {
    expect(
      PresignedS3BlobStore.uploadSendTimeoutForBytes(0),
      const Duration(seconds: 30),
    );
    expect(
      PresignedS3BlobStore.uploadSendTimeoutForBytes(1024 * 1024),
      const Duration(seconds: 38),
    );
    expect(
      PresignedS3BlobStore.uploadSendTimeoutForBytes(69_905_103),
      const Duration(seconds: 564),
    );
  });

  test(
    'retriable PUT failures repeat the complete signing sequence twice',
    () async {
      final dio = _MockDio();
      var putAttempts = 0;
      when(
        () => dio.put<void>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((invocation) async {
        putAttempts++;
        if (putAttempts < 3) {
          final request = RequestOptions(
            path: invocation.positionalArguments.first as String,
          );
          throw DioException(
            requestOptions: request,
            type: DioExceptionType.badResponse,
            response: Response<void>(statusCode: 503, requestOptions: request),
          );
        }
        return Response<void>(
          statusCode: 200,
          requestOptions: RequestOptions(path: 'https://storage.test/upload-3'),
        );
      });
      final signedUrls = <String>[];
      final delays = <Duration>[];
      final store = PresignedS3BlobStore(
        supabase: client(),
        dio: dio,
        retryDelay: (duration) async => delays.add(duration),
        retryJitter: () => 0,
        invokeFunction: (action, _) async {
          expect(action, 'sign-upload');
          final url = 'https://storage.test/upload-${signedUrls.length + 1}';
          signedUrls.add(url);
          return {
            'url': url,
            'headers': {
              'content-length': '4',
              'content-type': 'application/octet-stream',
            },
          };
        },
      );

      await store.putObject('user/file', Uint8List(4));

      expect(signedUrls, [
        'https://storage.test/upload-1',
        'https://storage.test/upload-2',
        'https://storage.test/upload-3',
      ]);
      expect(putAttempts, 3);
      expect(delays, const [
        Duration(milliseconds: 375),
        Duration(milliseconds: 750),
      ]);
    },
  );

  test(
    'persistent sign timeout is retried twice with a bounded subtype',
    () async {
      var signAttempts = 0;
      final store = PresignedS3BlobStore(
        supabase: client(),
        retryDelay: (_) async {},
        retryJitter: () => 0.5,
        invokeFunction: (_, _) async {
          signAttempts++;
          throw TimeoutException('private signing detail');
        },
      );

      await expectLater(
        store.putObject('user/file', Uint8List(4)),
        throwsA(
          isA<RemoteBlobStoreException>()
              .having((error) => error.subtype.token, 'subtype', 'sign_timeout')
              .having((error) => error.isRetriable, 'retriable', isTrue),
        ),
      );
      expect(signAttempts, 3);
    },
  );

  test(
    'signing HTTP retry policy maps wire size and authorization failures',
    () async {
      for (final testCase
          in <
            ({
              int status,
              Object details,
              int attempts,
              String subtype,
              bool retriable,
            })
          >[
            (
              status: 400,
              details: const {'error': 'invalid_content_length'},
              attempts: 1,
              subtype: 'wire_size_rejected',
              retriable: false,
            ),
            (
              status: 403,
              details: const {'error': 'sync_write_denied'},
              attempts: 1,
              subtype: 'sign_http_4xx',
              retriable: false,
            ),
            (
              status: 429,
              details: const {'error': 'rate_limited'},
              attempts: 3,
              subtype: 'sign_http_4xx',
              retriable: true,
            ),
            (
              status: 503,
              details: const {'error': 'authentication_unavailable'},
              attempts: 3,
              subtype: 'sign_http_5xx',
              retriable: true,
            ),
          ]) {
        var signAttempts = 0;
        final store = PresignedS3BlobStore(
          supabase: client(),
          retryDelay: (_) async {},
          retryJitter: () => 0.5,
          invokeFunction: (_, _) async {
            signAttempts++;
            throw FunctionException(
              status: testCase.status,
              details: testCase.details,
            );
          },
        );

        await expectLater(
          store.putObject('user/file', Uint8List(4)),
          throwsA(
            isA<RemoteBlobStoreException>()
                .having(
                  (error) => error.subtype.token,
                  'subtype',
                  testCase.subtype,
                )
                .having(
                  (error) => error.isRetriable,
                  'retriable',
                  testCase.retriable,
                ),
          ),
        );
        expect(signAttempts, testCase.attempts);
      }
    },
  );

  test(
    'PUT retry policy distinguishes transient and deterministic HTTP errors',
    () async {
      for (final testCase
          in <({int status, int attempts, String subtype, bool retriable})>[
            (
              status: 408,
              attempts: 3,
              subtype: 'put_http_408',
              retriable: true,
            ),
            (
              status: 429,
              attempts: 3,
              subtype: 'put_http_429',
              retriable: true,
            ),
            (
              status: 503,
              attempts: 3,
              subtype: 'put_http_5xx',
              retriable: true,
            ),
            (
              status: 400,
              attempts: 1,
              subtype: 'put_http_4xx',
              retriable: false,
            ),
            (
              status: 403,
              attempts: 1,
              subtype: 'put_http_403',
              retriable: false,
            ),
          ]) {
        final dio = _MockDio();
        var putAttempts = 0;
        var signAttempts = 0;
        when(
          () => dio.put<void>(
            any(),
            data: any(named: 'data'),
            options: any(named: 'options'),
          ),
        ).thenAnswer((_) async {
          putAttempts++;
          final request = RequestOptions(path: 'https://storage.test/upload');
          throw DioException(
            requestOptions: request,
            type: DioExceptionType.badResponse,
            response: Response<void>(
              statusCode: testCase.status,
              requestOptions: request,
            ),
          );
        });
        final store = PresignedS3BlobStore(
          supabase: client(),
          dio: dio,
          retryDelay: (_) async {},
          retryJitter: () => 0.5,
          invokeFunction: (_, _) async {
            signAttempts++;
            return {
              'url': 'https://storage.test/upload',
              'headers': {
                'content-length': '4',
                'content-type': 'application/octet-stream',
              },
            };
          },
        );

        await expectLater(
          store.putObject('user/file', Uint8List(4)),
          throwsA(
            isA<RemoteBlobStoreException>()
                .having(
                  (error) => error.subtype.token,
                  'subtype',
                  testCase.subtype,
                )
                .having(
                  (error) => error.isRetriable,
                  'retriable',
                  testCase.retriable,
                ),
          ),
        );
        expect(putAttempts, testCase.attempts);
        expect(signAttempts, testCase.attempts);
      }
    },
  );

  test(
    'send timeout maps to a privacy-safe subtype and retries twice',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final dio = _MockDio();
      var attempts = 0;
      when(
        () => dio.put<void>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async {
        attempts++;
        throw DioException(
          requestOptions: RequestOptions(path: 'private-url'),
          type: DioExceptionType.sendTimeout,
        );
      });
      final store = PresignedS3BlobStore(
        supabase: client(),
        dio: dio,
        retryDelay: (_) async {},
        invokeFunction: (_, _) async => {
          'url': 'https://storage.test/upload',
          'headers': {
            'content-length': '4',
            'content-type': 'application/octet-stream',
          },
        },
      );

      await expectLater(
        store.putObject('user/file', Uint8List(4)),
        throwsA(
          isA<RemoteBlobStoreException>().having(
            (error) => error.subtype.token,
            'subtype',
            'put_send_timeout',
          ),
        ),
      );
      expect(attempts, 3);
      expect(
        lines.where(
          (line) => line.contains('event=sync.remote_blob.timed_out'),
        ),
        hasLength(3),
      );
      expect(
        lines.any((line) => line.contains('event=api.provider.failed')),
        isFalse,
      );
      expect(lines.every((line) => !line.contains('private-url')), isTrue);
    },
  );

  test(
    'upload fails closed when the signing contract mismatches bytes',
    () async {
      final dio = _MockDio();
      final store = PresignedS3BlobStore(
        supabase: client(),
        dio: dio,
        invokeFunction: (_, _) async => {
          'url': 'https://storage.test/upload',
          'headers': {
            'content-length': '999',
            'content-type': 'application/octet-stream',
          },
        },
      );

      await expectLater(
        store.putObject('user/file', Uint8List.fromList([1, 2, 3, 4])),
        throwsA(isA<RemoteBlobStoreException>()),
      );
      verifyNever(
        () => dio.put<void>(
          any(),
          data: any(named: 'data'),
          options: any(named: 'options'),
        ),
      );
    },
  );

  test('delete requests are split at the server key-array limit', () async {
    final batches = <List<String>>[];
    final store = PresignedS3BlobStore(
      supabase: client(),
      invokeFunction: (action, body) async {
        expect(action, 'delete');
        batches.add(List<String>.from(body['keys']! as List));
        return {'deleted': (body['keys']! as List).length};
      },
    );
    final keys = List.generate(2001, (index) => 'user/$index');

    await store.deleteObjects(keys);

    expect(batches.map((batch) => batch.length), [1000, 1000, 1]);
    expect(batches.expand((batch) => batch), keys);
  });

  for (final testCase in <({int? size, int seconds})>[
    (size: 1, seconds: 120),
    (size: 50 * 1024 * 1024, seconds: 564),
    (size: null, seconds: 600),
  ]) {
    testWidgets(
      'continuous S3 bytes cannot outlive the total download deadline; size=${testCase.size}',
      (tester) async {
        final adapter = _TrickleAdapter();
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final store = PresignedS3BlobStore(
          supabase: client(),
          dio: dio,
          invokeFunction: (_, _) async => {
            'url': 'https://storage.test/download',
          },
        );
        Object? outcome;
        final download = store
            .getObject('user/file', expectedSize: testCase.size)
            .then<void>(
              (_) {
                outcome = 'unexpected success';
              },
              onError: (Object error) {
                outcome = error;
              },
            );
        await tester.pump();
        for (var second = 0; second <= testCase.seconds; second++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(adapter.chunks, greaterThan(100));
        expect(
          outcome,
          isA<RemoteBlobStoreException>()
              .having(
                (error) => error.subtype,
                'subtype',
                RemoteBlobStoreFailureSubtype.getTimeout,
              )
              .having((error) => error.timedOut, 'unknown timeout', isTrue),
        );
        expect(adapter.cancelled, isTrue);
        expect(
          lines.any(
            (line) => line.contains('event=sync.attachment_download.timed_out'),
          ),
          isTrue,
        );
        final chunks = adapter.chunks;
        await tester.pump(const Duration(seconds: 5));
        expect(adapter.chunks, chunks);
        await download;
      },
    );
  }

  for (final size in <int?>[50 * 1024 * 1024, null]) {
    testWidgets(
      'large or unknown S3 download can complete after two minutes; size=$size',
      (tester) async {
        final adapter = _TrickleAdapter()..chunkLimit = 180;
        final dio = Dio()..httpClientAdapter = adapter;
        addTearDown(() => dio.close(force: true));
        final store = PresignedS3BlobStore(
          supabase: client(),
          dio: dio,
          invokeFunction: (_, _) async => {
            'url': 'https://storage.test/download',
          },
        );
        Object? outcome;
        final download = store
            .getObject('user/file', expectedSize: size)
            .then<void>(
              (bytes) {
                outcome = bytes;
              },
              onError: (Object error) {
                outcome = error;
              },
            );
        await tester.pump();
        for (var second = 0; second < 121; second++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(outcome, isNull);
        for (var second = 0; second < 60; second++) {
          await tester.pump(const Duration(seconds: 1));
        }
        expect(
          outcome,
          isA<Uint8List>().having((bytes) => bytes.length, 'all chunks', 180),
        );
        expect(adapter.cancelled, isFalse);
        await download;
      },
    );
  }

  test('download bounds the object-store connection attempt', () async {
    final dio = _MockDio();
    when(
      () => dio.get<List<int>>(
        any(),
        options: any(named: 'options'),
        cancelToken: any(named: 'cancelToken'),
      ),
    ).thenAnswer(
      (_) async => Response<List<int>>(
        data: [1, 2, 3],
        statusCode: 200,
        requestOptions: RequestOptions(path: 'https://storage.test/download'),
      ),
    );
    final store = PresignedS3BlobStore(
      supabase: client(),
      dio: dio,
      invokeFunction: (action, _) async {
        expect(action, 'sign-download');
        return {'url': 'https://storage.test/download'};
      },
    );

    expect(await store.getObject('user/file'), orderedEquals([1, 2, 3]));
    final captured =
        verify(
              () => dio.get<List<int>>(
                'https://storage.test/download',
                options: captureAny(named: 'options'),
                cancelToken: any(named: 'cancelToken'),
              ),
            ).captured.single
            as Options;
    expect(captured.connectTimeout, const Duration(seconds: 20));
  });
}
