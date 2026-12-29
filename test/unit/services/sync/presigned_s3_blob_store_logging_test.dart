// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show SupabaseClient;
import 'package:unboundchat/services/api/api_logging_interceptor.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/presigned_s3_blob_store.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';

/// Answers each PUT with the next status in [statuses]; the last one repeats.
final class _ScriptedPutAdapter implements HttpClientAdapter {
  _ScriptedPutAdapter(this.statuses);

  final List<int> statuses;
  int fetchCount = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final index = fetchCount < statuses.length
        ? fetchCount
        : statuses.length - 1;
    fetchCount++;
    return ResponseBody.fromString('', statuses[index]);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final eventId = RegExp(r'event=([a-z0-9_.]+)');

  /// Uploads through a real Dio answering with [statuses] and returns every
  /// structured event id logged on the way. [withInterceptor] mirrors a
  /// release build, where [ApiLoggingInterceptor.attachTo] installs it.
  Future<List<String>> uploadEvents(
    List<int> statuses, {
    bool withInterceptor = true,
  }) async {
    final lines = <String>[];
    final logger = AppLogger.instance..installSessionSink(lines.add);
    addTearDown(logger.clearSessionSink);
    final dio = Dio()..httpClientAdapter = _ScriptedPutAdapter(statuses);
    if (withInterceptor) dio.interceptors.add(ApiLoggingInterceptor());
    addTearDown(() => dio.close(force: true));
    final store = PresignedS3BlobStore(
      supabase: SupabaseClient('https://example.supabase.co', 'anon'),
      dio: dio,
      retryDelay: (_) async {},
      retryJitter: () => 0,
      invokeFunction: (_, _) async => {
        'url': 'https://storage.test/upload',
        'headers': {
          'content-length': '4',
          'content-type': 'application/octet-stream',
        },
      },
    );
    try {
      await store.putObject('user/file', Uint8List(4));
    } on RemoteBlobStoreException {
      // Terminal failures are asserted through the logged events.
    }
    return lines
        .map((line) => eventId.firstMatch(line)?.group(1))
        .whereType<String>()
        .toList();
  }

  List<String> errors(List<String> events) =>
      events.where((id) => id.endsWith('.failed')).toList();

  group('upload failure logging', () {
    test('a retried PUT that then succeeds logs no error', () async {
      final events = await uploadEvents([503, 200]);

      expect(errors(events), isEmpty);
      expect(events, contains(LogEvents.apiProviderDegraded.id));
    });

    test('an exhausted PUT logs exactly one error', () async {
      final events = await uploadEvents([503]);

      expect(errors(events), [LogEvents.apiProviderFailed.id]);
    });

    test('a non-retryable PUT logs exactly one error', () async {
      final events = await uploadEvents([403]);

      expect(errors(events), [LogEvents.apiProviderFailed.id]);
    });

    test(
      'without the release-only interceptor the terminal error still logs',
      () async {
        final events = await uploadEvents([503], withInterceptor: false);

        expect(errors(events), [LogEvents.apiProviderFailed.id]);
      },
    );
  });
}
