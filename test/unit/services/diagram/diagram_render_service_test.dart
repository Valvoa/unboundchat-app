// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/diagram/diagram_cache_service.dart';
import 'package:unboundchat/services/diagram/diagram_render_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

class _MockDio extends Mock implements Dio {
  @override
  BaseOptions options = BaseOptions();
}

class _FakeDiagramCacheService extends DiagramCacheService {
  int putCalls = 0;
  String? cached;

  @override
  Future<String?> get(bool isDark, String code) async => cached;

  @override
  Future<void> put(bool isDark, String code, String svgContent) async {
    putCalls++;
  }
}

void main() {
  test(
    'oversized stream is cancelled before buffering the remaining body',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final adapter = _OversizedAdapter();
      final cache = _FakeDiagramCacheService();
      final service = DiagramRenderService(
        cache: cache,
        dio: Dio()..httpClientAdapter = adapter,
      );
      await expectLater(
        service.fetchMermaidSvg('graph TD; A-->B'),
        throwsA(
          isA<DiagramRenderException>().having(
            (e) => e.type,
            'type',
            DiagramRenderFailureType.invalidOutput,
          ),
        ),
      );
      expect(adapter.emitted, lessThan(100));
      expect(cache.putCalls, 0);
      expect(
        logs.join('\n'),
        contains(LogEvents.uiDiagramProcessingDegraded.id),
      );
    },
  );
  setUpAll(() {
    registerFallbackValue(Options());
  });

  test('cache-only lookup never falls through to the transport', () async {
    final dio = _MockDio();
    final cache = _FakeDiagramCacheService();
    final service = DiagramRenderService(cache: cache, dio: dio);

    expect(await service.getCachedMermaidSvg('private source'), isNull);
    cache.cached = '<svg/>';
    expect(await service.getCachedMermaidSvg('private source'), '<svg/>');
    verifyNever(
      () => dio.get<ResponseBody>(
        any(),
        options: any(named: 'options'),
        cancelToken: any(named: 'cancelToken'),
        onReceiveProgress: any(named: 'onReceiveProgress'),
      ),
    );
  });

  test('session consent belongs to the exact source and service identity', () {
    final cache = _FakeDiagramCacheService();
    final service = DiagramRenderService(cache: cache, dio: _MockDio());
    expect(service.hasConsent('graph TD; Private-->A'), isFalse);
    service.grantConsent('graph TD; Private-->A');
    expect(service.hasConsent('graph TD; Private-->A'), isTrue);
    expect(service.hasConsent('graph TD; Private-->A\n'), isFalse);
    expect(service.hasConsent('graph TD; Private-->B'), isFalse);
    expect(
      DiagramRenderService(
        cache: cache,
        dio: _MockDio(),
      ).hasConsent('graph TD; Private-->A'),
      isFalse,
    );
  });

  test('invalid Mermaid response is rejected before caching', () async {
    final dio = _MockDio();
    final cache = _FakeDiagramCacheService();
    final service = DiagramRenderService(cache: cache, dio: dio);

    when(
      () => dio.get<ResponseBody>(
        any(),
        options: any(named: 'options'),
        cancelToken: any(named: 'cancelToken'),
        onReceiveProgress: any(named: 'onReceiveProgress'),
      ),
    ).thenAnswer(
      (_) async => Response<ResponseBody>(
        data: ResponseBody.fromString('not XML', 200),
        statusCode: 200,
        requestOptions: RequestOptions(path: 'https://mermaid.ink/svg/test'),
      ),
    );

    await expectLater(
      service.fetchMermaidSvg('graph TD; A-->B'),
      throwsA(isA<DiagramRenderException>()),
    );
    expect(cache.putCalls, 0);
  });

  test('non-SVG 200 response is classified as invalid output', () async {
    final dio = _MockDio();
    final cache = _FakeDiagramCacheService();
    final service = DiagramRenderService(cache: cache, dio: dio);

    when(
      () => dio.get<ResponseBody>(
        any(),
        options: any(named: 'options'),
        cancelToken: any(named: 'cancelToken'),
        onReceiveProgress: any(named: 'onReceiveProgress'),
      ),
    ).thenAnswer(
      (_) async => Response<ResponseBody>(
        data: ResponseBody.fromString('not XML', 200),
        statusCode: 200,
        requestOptions: RequestOptions(path: 'https://mermaid.ink/svg/test'),
      ),
    );

    await expectLater(
      service.fetchMermaidSvg('graph TD; A-->B'),
      throwsA(
        isA<DiagramRenderException>().having(
          (error) => error.type,
          'type',
          DiagramRenderFailureType.invalidOutput,
        ),
      ),
    );
    expect(cache.putCalls, 0);
  });

  test('HTTP 400 is a confirmed upstream rejection', () async {
    final dio = _MockDio();
    final service = DiagramRenderService(
      cache: _FakeDiagramCacheService(),
      dio: dio,
    );
    final request = RequestOptions(path: 'https://mermaid.ink/svg/test');

    when(
      () => dio.get<ResponseBody>(
        any(),
        options: any(named: 'options'),
        cancelToken: any(named: 'cancelToken'),
        onReceiveProgress: any(named: 'onReceiveProgress'),
      ),
    ).thenThrow(
      DioException(
        requestOptions: request,
        response: Response<ResponseBody>(
          requestOptions: request,
          statusCode: 400,
        ),
        type: DioExceptionType.badResponse,
      ),
    );

    await expectLater(
      service.fetchMermaidSvg('graph TD; A-->B'),
      throwsA(
        isA<DiagramRenderException>().having(
          (error) => error.type,
          'type',
          DiagramRenderFailureType.upstreamRejected,
        ),
      ),
    );
  });

  test('non-400 badResponse is a confirmed upstream rejection', () async {
    final dio = _MockDio();
    final service = DiagramRenderService(
      cache: _FakeDiagramCacheService(),
      dio: dio,
    );
    final request = RequestOptions(path: 'https://mermaid.ink/svg/test');

    when(
      () => dio.get<ResponseBody>(
        any(),
        options: any(named: 'options'),
        cancelToken: any(named: 'cancelToken'),
        onReceiveProgress: any(named: 'onReceiveProgress'),
      ),
    ).thenThrow(
      DioException(
        requestOptions: request,
        response: Response<ResponseBody>(
          requestOptions: request,
          statusCode: 503,
        ),
        type: DioExceptionType.badResponse,
      ),
    );

    await expectLater(
      service.fetchMermaidSvg('graph TD; A-->B'),
      throwsA(
        isA<DiagramRenderException>().having(
          (error) => error.type,
          'type',
          DiagramRenderFailureType.upstreamRejected,
        ),
      ),
    );
  });

  test('Dio timeout leaves the transport outcome unknown', () async {
    final dio = _MockDio();
    final service = DiagramRenderService(
      cache: _FakeDiagramCacheService(),
      dio: dio,
    );
    final request = RequestOptions(path: 'https://mermaid.ink/svg/test');

    when(
      () => dio.get<ResponseBody>(
        any(),
        options: any(named: 'options'),
        cancelToken: any(named: 'cancelToken'),
        onReceiveProgress: any(named: 'onReceiveProgress'),
      ),
    ).thenThrow(
      DioException(
        requestOptions: request,
        type: DioExceptionType.receiveTimeout,
      ),
    );

    await expectLater(
      service.fetchMermaidSvg('graph TD; A-->B'),
      throwsA(
        isA<DiagramRenderException>().having(
          (error) => error.type,
          'type',
          DiagramRenderFailureType.transportOutcomeUnknown,
        ),
      ),
    );
  });
}

class _OversizedAdapter implements HttpClientAdapter {
  int emitted = 0;
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Stream<Uint8List> chunks() async* {
      yield Uint8List.fromList('<svg><!--'.codeUnits);
      for (var i = 0; i < 100; i++) {
        emitted++;
        yield Uint8List.fromList(List.filled(65536, 120));
      }
      yield Uint8List.fromList('--></svg>'.codeUnits);
    }

    return ResponseBody(chunks(), 200);
  }

  @override
  void close({bool force = false}) {}
}
