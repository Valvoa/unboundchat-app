// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/attachment_download_failure.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart';
import 'package:unboundchat/services/sync/presigned_s3_blob_store.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';
import 'package:unboundchat/services/sync/supabase_storage_blob_store.dart';

class _DownloadStatusAdapter implements HttpClientAdapter {
  _DownloadStatusAdapter(this.status);
  final int status;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString('', status);

  @override
  void close({bool force = false}) {}
}

void main() {
  test('blob RPC failures report the action without the raw cause', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final store = PresignedS3BlobStore(
      supabase: SupabaseClient('https://example.supabase.co', 'anon'),
      invokeFunction: (_, _) async =>
          throw http.ClientException('Failed host lookup: PRIVATE_HOST'),
    );
    await expectLater(
      store.getObject('owner/attachment/file.bin'),
      throwsA(isA<RemoteBlobStoreException>()),
    );
    final failure = lines.singleWhere(
      (s) => s.contains('event=sync.remote_blob.degraded'),
    );
    expect(failure, contains('blobAction=sign_download'));
    expect(failure, contains('syncPhase=download'));
    expect(failure, isNot(contains('PRIVATE_HOST')));
  });

  test('history cleanup RPC records its actual action', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final store = PresignedS3BlobStore(
      supabase: SupabaseClient('https://example.supabase.co', 'anon'),
      invokeFunction: (_, _) async =>
          throw const FunctionException(status: 503),
    );
    await expectLater(
      store.forgetWorkspaceHistory('private-workspace'),
      throwsA(isA<RemoteBlobStoreException>()),
    );
    final receipt = lines.singleWhere(
      (line) => line.contains('event=sync.remote_blob.degraded'),
    );
    expect(receipt, contains('blobAction=history_cleanup'));
    expect(receipt, contains('syncPhase=cleanup'));
    expect(receipt, isNot(contains('private-workspace')));
  });

  test('direct PUT reports its action, phase and HTTP status', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final dio = Dio()..httpClientAdapter = _DownloadStatusAdapter(403);
    addTearDown(() => dio.close(force: true));
    final store = PresignedS3BlobStore(
      supabase: SupabaseClient('https://example.supabase.co', 'anon'),
      dio: dio,
      invokeFunction: (_, _) async => {
        'url': 'https://storage.test/private',
        'headers': {
          'content-length': '1',
          'content-type': 'application/octet-stream',
        },
      },
    );
    await expectLater(
      store.putObject('owner/private/file.bin', Uint8List.fromList([1])),
      throwsA(isA<RemoteBlobStoreException>()),
    );
    final receipt = lines.singleWhere(
      (line) => line.contains('event=api.provider.failed'),
    );
    expect(receipt, contains('blobAction=put'));
    expect(receipt, contains('syncPhase=upload'));
    expect(receipt, contains('httpStatus=403'));
    expect(receipt, isNot(contains('storage.test')));
  });

  test('direct GET diagnostics identify the download action', () async {
    final dio = Dio()..httpClientAdapter = _DownloadStatusAdapter(503);
    addTearDown(() => dio.close(force: true));
    final store = PresignedS3BlobStore(
      supabase: SupabaseClient('https://example.supabase.co', 'anon'),
      dio: dio,
      invokeFunction: (_, _) async => {'url': 'https://storage.test/private'},
    );
    await expectLater(
      store.getObject('owner/private/file.bin'),
      throwsA(
        isA<RemoteBlobStoreException>()
            .having(
              (error) => error.fields['blobAction']!.encoded,
              'action',
              'get',
            )
            .having(
              (error) => error.fields['syncPhase']!.encoded,
              'phase',
              'download',
            ),
      ),
    );
  });

  test('upload signing HTTP 408 remains an unknown timeout outcome', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final store = PresignedS3BlobStore(
      supabase: SupabaseClient('https://example.supabase.co', 'anon'),
      invokeFunction: (_, _) async =>
          throw const FunctionException(status: 408),
      retryDelay: (_) async {},
    );
    await expectLater(
      store.putObject('owner/private/file.bin', Uint8List.fromList([1])),
      throwsA(
        isA<RemoteBlobStoreException>().having(
          (error) => error.errorCode,
          'unknown outcome',
          AppErrorCode.remoteBlobSignOutcomeUnknown,
        ),
      ),
    );
    expect(
      lines.any(
        (line) =>
            line.contains('event=sync.remote_blob.timed_out') &&
            line.contains('httpStatus=408'),
      ),
      isTrue,
    );
    expect(
      lines.any((line) => line.contains('event=api.provider.failed')),
      isFalse,
    );
  });

  test('worker memory pressure stays retryable', () {
    final failure = AttachmentDownloadFailure.at(
      CryptoIsolateUnavailableException(2 * 1024 * 1024, StateError('worker')),
      'decrypt',
    );
    expect(failure.retriable, isTrue);
    expect(failure.errorCode, AppErrorCode.cryptoIsolateUnavailable);
  });

  final cases = [
    (404, AppErrorCode.attachmentDownloadUnavailable, false),
    (410, AppErrorCode.attachmentDownloadUnavailable, false),
    (401, AppErrorCode.attachmentDownloadAuthRequired, false),
    (403, AppErrorCode.attachmentDownloadAuthRequired, false),
    (400, AppErrorCode.attachmentDownloadHttpRejected, false),
    (408, AppErrorCode.attachmentDownloadOutcomeUnknown, true),
    (429, AppErrorCode.attachmentDownloadRateLimited, true),
    (500, AppErrorCode.attachmentDownloadServiceFailed, true),
    (503, AppErrorCode.attachmentDownloadServiceFailed, true),
  ];
  for (final (status, code, retriable) in cases) {
    final matcher = isA<RemoteBlobStoreException>()
        .having((e) => e.errorCode, 'stable error code', code)
        .having((e) => e.httpStatus, 'HTTP status', status)
        .having((e) => e.isRetriable, 'retry', retriable);
    test('S3 GET classifies HTTP $status', () async {
      final dio = Dio()..httpClientAdapter = _DownloadStatusAdapter(status);
      addTearDown(() => dio.close(force: true));
      final store = PresignedS3BlobStore(
        supabase: SupabaseClient('https://example.supabase.co', 'anon'),
        dio: dio,
        invokeFunction: (_, _) async => {'url': 'https://storage.test/private'},
      );
      await expectLater(
        store.getObject('owner/attachment/file.bin'),
        throwsA(matcher),
      );
    });
    test('sign-download classifies HTTP $status', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final store = PresignedS3BlobStore(
        supabase: SupabaseClient('https://example.supabase.co', 'anon'),
        invokeFunction: (_, _) async => throw FunctionException(status: status),
      );
      await expectLater(
        store.getObject('owner/attachment/file.bin'),
        throwsA(matcher),
      );
      if (status == 408) {
        expect(
          lines.any(
            (line) => line.contains('event=sync.remote_blob.timed_out'),
          ),
          isTrue,
        );
      }
    });
    test('legacy GET classifies HTTP $status', () async {
      final client = SupabaseClient(
        'https://example.supabase.co',
        'anon',
        httpClient: MockClient(
          (_) async => http.Response(
            '{"message":"request rejected","statusCode":"$status"}',
            status,
            headers: {'content-type': 'application/json'},
          ),
        ),
      );
      final store = SupabaseStorageBlobStore(client);
      await expectLater(
        store.getObject('owner/attachment/file.bin'),
        throwsA(matcher),
      );
    });
  }
  test('network and deadlines remain retryable with distinct codes', () {
    expect(
      RemoteBlobStoreException.fromDownloadError(
        http.ClientException('offline'),
      ).errorCode,
      AppErrorCode.remoteBlobNetworkOutcomeUnknown,
    );
    final timeout = RemoteBlobStoreException.fromDownloadError(
      TimeoutException('late'),
    );
    expect(timeout.errorCode, AppErrorCode.attachmentDownloadOutcomeUnknown);
    expect(timeout.isRetriable, isTrue);
  });
}
