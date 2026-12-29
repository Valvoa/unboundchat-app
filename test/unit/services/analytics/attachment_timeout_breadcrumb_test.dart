// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:sentry_flutter/sentry_flutter.dart' as sentry;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show SupabaseClient;
import 'package:unbound_platform/src/diagnostics.dart' show PlayDiagnostics;
import 'package:unbound_platform/unbound_platform.dart' as play;
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/sync/presigned_s3_blob_store.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';

const _timeoutEvent = 'sync.attachment_download.timed_out';
const _reasonSentinel = 'synthetic_zorb_reason';
const _carriedSentinel = 'synthetic_zorb_carried';
const _objectKey = 'fixture/object';
const _downloadUrl = 'https://storage.example.invalid/download';
const _storeDeadline = Duration(seconds: 1);
const _s3Data = {'stage': 'download', 'retriable': 'true'};
const _boundedData = {'stage': 'download', 'reason': 'deadline_exceeded'};

Map<String, LogValue> get _carriedFields => {
  'reason': LogValue.token(_reasonSentinel),
  'carried': LogValue.token(_carriedSentinel),
};

class _GetterS3Timeout extends RemoteBlobStoreException {
  _GetterS3Timeout()
    : super.typed(
        'Fixture timeout',
        action: RemoteBlobAction.get,
        subtype: RemoteBlobStoreFailureSubtype.getTimeout,
        isRetriable: true,
      );

  @override
  Map<String, LogValue> get fields => {...super.fields, ..._carriedFields};
}

class _GetterProviderTimeout with LoggableError implements Exception {
  @override
  String get errorCode => AppErrorCode.providerTimeout;

  @override
  Map<String, LogValue> get fields => _carriedFields;
}

class _UnusedSupabaseClient extends Fake implements SupabaseClient {}

class _MockDio extends Mock implements Dio {
  @override
  final interceptors = Interceptors();
}

class _DownloadDelegate extends Fake implements RemoteBlobStore {
  _DownloadDelegate(this.download);

  final Future<Uint8List> Function() download;

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) => download();
}

class _Http408Adapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString('', 408);

  @override
  void close({bool force = false}) {}
}

PresignedS3BlobStore _s3Store(Dio dio) => PresignedS3BlobStore(
  supabase: _UnusedSupabaseClient(),
  dio: dio,
  invokeFunction: (_, _) async => {'url': _downloadUrl},
);

Dio _stubS3Get(Future<Response<List<int>>> Function() download) {
  final dio = _MockDio();
  when(
    () => dio.get<List<int>>(
      _downloadUrl,
      cancelToken: any(named: 'cancelToken'),
      options: any(named: 'options'),
    ),
  ).thenAnswer((_) => download());
  return dio;
}

BoundedRemoteBlobStore _boundedStore(Future<Uint8List> Function() download) =>
    BoundedRemoteBlobStore(
      _DownloadDelegate(download),
      timeout: _storeDeadline,
    );

TypeMatcher<RemoteBlobStoreException> _classifiedDownloadTimeout(
  Matcher cause,
) => isA<RemoteBlobStoreException>()
    .having((error) => error.action, 'action', RemoteBlobAction.get)
    .having(
      (error) => error.subtype,
      'subtype',
      RemoteBlobStoreFailureSubtype.getTimeout,
    )
    .having((error) => error.timedOut, 'timed out', isTrue)
    .having((error) => error.cause, 'cause', cause);

sentry.Breadcrumb _rawBreadcrumb(
  Map<String, Object?> data, {
  String message = _timeoutEvent,
}) => sentry.Breadcrumb(
  message: message,
  category: 'app',
  type: 'default',
  level: sentry.SentryLevel.warning,
  timestamp: DateTime.utc(2026, 1, 1),
  data: Map.of(data),
);

sentry.Breadcrumb _copyBreadcrumb(sentry.Breadcrumb source) =>
    sentry.Breadcrumb(
      message: source.message,
      category: source.category,
      type: source.type,
      level: source.level,
      timestamp: source.timestamp,
      data: Map.of(source.data!),
    );

void _expectMetadata(sentry.Breadcrumb result, sentry.Breadcrumb source) {
  expect(result.message, source.message);
  expect(result.category, 'app');
  expect(result.type, 'default');
  expect(result.level, source.level);
  expect(result.timestamp, source.timestamp);
}

Future<sentry.Breadcrumb> _attached(
  sentry.SentryFlutterOptions options,
  sentry.Breadcrumb breadcrumb,
) async {
  final event = await options.beforeSend!(
    sentry.SentryEvent(breadcrumbs: [breadcrumb]),
    sentry.Hint(),
  );
  expect(event, isNotNull);
  return event!.breadcrumbs!.single;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late sentry.SentryFlutterOptions options;
  final lines = <String>[];
  final breadcrumbs = <sentry.Breadcrumb>[];

  setUpAll(() {
    registerFallbackValue(Options());
    registerFallbackValue(CancelToken());
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    final analytics = AnalyticsService(emitRemotely: false);
    addTearDown(analytics.dispose);
    await analytics.setEnabled(true);
    final adapter = PlayDiagnostics();
    final host = SentryService(analytics: analytics, diagnostics: adapter);
    addTearDown(host.dispose);
    options = sentry.SentryFlutterOptions();
    adapter.configureOptionsForTesting(
      options,
      play.DiagnosticsConfiguration(
        endpoint: 'https://fixture@example.invalid/1',
        consentGranted: true,
        privacy: host.privacyPolicy,
      ),
    );

    lines.clear();
    breadcrumbs.clear();
    final previousLogger = AppLogger.instance;
    // Capture formatted local lines without opening a file in the timer tests.
    final logger =
        AppLogger.forTesting(
            logFile: File('unused-attachment-timeout.log'),
            initialized: false,
          )
          ..installSessionSink(lines.add)
          ..installBreadcrumbSink((message, {category, type, data}) {
            breadcrumbs.add(
              sentry.Breadcrumb(
                message: message,
                category: category,
                type: type,
                data: data,
              ),
            );
          });
    AppLogger.instanceForTesting = logger;
    addTearDown(() => AppLogger.instanceForTesting = previousLogger);
  });

  Future<void> expectProducer(
    Map<String, Object?> expectedData, {
    required Matcher localFields,
  }) async {
    final line = lines.singleWhere(
      (line) => line.contains('event=$_timeoutEvent '),
    );
    expect(line, allOf(contains(' stage=download '), localFields));
    expect(line, matches(RegExp(r' elapsedMs=[0-9]+\b')));
    final crumb = breadcrumbs.singleWhere(
      (crumb) => crumb.message == _timeoutEvent,
    );
    expect(crumb.category, 'app');
    expect(crumb.type, 'default');
    final live = options.beforeBreadcrumb!(
      _copyBreadcrumb(crumb),
      sentry.Hint(),
    );
    final attached = await _attached(options, _copyBreadcrumb(crumb));
    expect(live, isNotNull);
    _expectMetadata(live!, crumb);
    _expectMetadata(attached, crumb);
    expect([live.data, attached.data], [expectedData, expectedData]);
  }

  Matcher s3LocalFields({required String socketFault}) => allOf(
    contains(' errorCode=attachment_download_outcome_unknown '),
    contains(' blobAction=get '),
    contains(' syncPhase=download '),
    matches(RegExp(r' sourceFailureRef=[0-9a-f]{10}\b')),
    contains(' socketFault=$socketFault '),
    contains(' failureSubtype=get_timeout '),
    contains(' retriable=true '),
  );

  Matcher boundedLocalFields(String code) => allOf(
    contains(' reason=deadline_exceeded '),
    contains(' timedOut=true '),
    contains(' errorCode=$code '),
    contains(' errorRuntimeType='),
  );

  test(
    'S3 timeout keeps getter fields local and returns the original error',
    () async {
      final failure = _GetterS3Timeout();
      final store = _s3Store(_stubS3Get(() async => throw failure));
      await expectLater(store.getObject(_objectKey), throwsA(same(failure)));
      await expectProducer(
        _s3Data,
        localFields: allOf(
          contains(' reason=$_reasonSentinel '),
          contains(' carried=$_carriedSentinel '),
        ),
      );
    },
  );

  test(
    'bounded timeout keeps getter fields local and returns the original error',
    () async {
      final failure = _GetterProviderTimeout();
      final store = _boundedStore(() async => throw failure);
      await expectLater(store.getObject(_objectKey), throwsA(same(failure)));
      await expectProducer(
        const {'stage': 'download'},
        localFields: allOf(
          contains(' reason=$_reasonSentinel '),
          contains(' carried=$_carriedSentinel '),
          contains(' errorCode=provider_timeout '),
        ),
      );
    },
  );

  testWidgets('S3 deadline retains the classified retry flag', (tester) async {
    final response = Completer<Response<List<int>>>();
    final store = _s3Store(_stubS3Get(() => response.future));
    final checked = expectLater(
      store.getObject(_objectKey, expectedSize: 1),
      throwsA(_classifiedDownloadTimeout(isA<TimeoutException>())),
    );
    await tester.pump();
    await tester.pump(PresignedS3BlobStore.downloadTimeoutForBytes(1));
    await checked;
    await expectProducer(
      _s3Data,
      localFields: s3LocalFields(socketFault: 'timeout'),
    );
  });

  test(
    'S3 HTTP 408 retains the retry flag and logs the status locally',
    () async {
      final dio = Dio()..httpClientAdapter = _Http408Adapter();
      addTearDown(() => dio.close(force: true));
      await expectLater(
        _s3Store(dio).getObject(_objectKey),
        throwsA(
          _classifiedDownloadTimeout(
            isA<DioException>(),
          ).having((error) => error.httpStatus, 'HTTP status', 408),
        ),
      );
      await expectProducer(
        _s3Data,
        localFields: allOf(
          s3LocalFields(socketFault: 'other'),
          contains(' httpStatus=408 '),
        ),
      );
    },
  );

  testWidgets('bounded outer deadline retains the deadline reason', (
    tester,
  ) async {
    final response = Completer<Uint8List>();
    final checked = expectLater(
      _boundedStore(() => response.future).getObject(_objectKey),
      throwsA(_classifiedDownloadTimeout(isA<TimeoutException>())),
    );
    await tester.pump(_storeDeadline);
    await checked;
    await expectProducer(
      _boundedData,
      localFields: boundedLocalFields('operation_timed_out'),
    );
  });

  test('bounded typed Dio deadline retains the deadline reason', () async {
    final failure = DioException(
      requestOptions: RequestOptions(path: _downloadUrl),
      type: DioExceptionType.receiveTimeout,
    );
    final store = _boundedStore(() async => throw failure);
    await expectLater(store.getObject(_objectKey), throwsA(same(failure)));
    await expectProducer(
      _boundedData,
      localFields: boundedLocalFields('provider_timeout'),
    );
  });

  const rawData = {
    'stage': 'download',
    'reason': _reasonSentinel,
    'retriable': 'false',
    'carried': _carriedSentinel,
  };
  const expectedRawData = {'stage': 'download', 'retriable': 'false'};
  const rejectedData = {
    'stage': 'upload',
    'reason': _reasonSentinel,
    'retriable': true,
    'carried': _carriedSentinel,
  };
  const rawCases = [
    (rawData, expectedRawData),
    (rejectedData, <String, Object?>{}),
    (
      {'reason': 'deadline_exceeded', 'retriable': 'TRUE'},
      {'reason': 'deadline_exceeded'},
    ),
  ];

  test(
    'beforeBreadcrumb projects fresh timeout data including empty results',
    () {
      for (final (data, expected) in rawCases) {
        final raw = _rawBreadcrumb(data);
        final scrubbed = options.beforeBreadcrumb!(raw, sentry.Hint());
        expect(scrubbed, isNotNull);
        _expectMetadata(scrubbed!, raw);
        expect(scrubbed.data, expected);
      }
    },
  );

  test(
    'beforeSend projects fresh attached timeout data including empty results',
    () async {
      for (final (data, expected) in rawCases) {
        final raw = _rawBreadcrumb(data);
        final scrubbed = await _attached(options, raw);
        _expectMetadata(scrubbed, raw);
        expect(scrubbed.data, expected);
      }
    },
  );

  test('beforeSend preserves the result of beforeBreadcrumb', () async {
    for (final (data, _) in rawCases) {
      final raw = _rawBreadcrumb(data);
      final live = options.beforeBreadcrumb!(raw, sentry.Hint());
      expect(live, isNotNull);
      final attached = await _attached(options, _copyBreadcrumb(live!));
      _expectMetadata(attached, raw);
      expect(attached.data, live.data);
    }
  });

  test('the adjacent download event keeps its existing Play data', () async {
    sentry.Breadcrumb raw() =>
        _rawBreadcrumb(rawData, message: 'sync.attachment_download.degraded');
    final live = options.beforeBreadcrumb!(raw(), sentry.Hint());
    final attached = await _attached(options, raw());
    expect(live, isNotNull);
    _expectMetadata(live!, raw());
    _expectMetadata(attached, raw());
    expect([live.data, attached.data], [rawData, rawData]);
  });
}
