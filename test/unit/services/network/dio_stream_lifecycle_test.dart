// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

class _StreamAdapter implements HttpClientAdapter {
  _StreamAdapter(this.source);
  final Stream<Uint8List> source;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody(source, 200);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test(
    'pausing a response pauses its source and cancellation releases it',
    () async {
      var pauses = 0;
      var resumes = 0;
      var cancelled = false;
      final source = StreamController<Uint8List>(
        onPause: () => pauses++,
        onResume: () => resumes++,
        onCancel: () => cancelled = true,
      );
      final dio = Dio()..httpClientAdapter = _StreamAdapter(source.stream);
      addTearDown(() => dio.close(force: true));
      final token = CancelToken();
      final response = await dio.get<ResponseBody>(
        'https://fixture.invalid/image',
        options: Options(responseType: ResponseType.stream),
        cancelToken: token,
      );
      final first = Completer<void>();
      final done = Completer<void>();
      final subscription = response.data!.stream.listen(
        (_) {
          if (!first.isCompleted) first.complete();
        },
        onError: (Object error) {
          expect(error, isA<DioException>());
        },
        onDone: done.complete,
      );
      source.add(Uint8List.fromList([1, 2, 3]));
      await first.future;
      subscription.pause();
      await Future<void>.delayed(Duration.zero);
      expect(
        pauses,
        greaterThan(0),
        reason: 'A paused image consumer must stop network buffering',
      );
      subscription.resume();
      await Future<void>.delayed(Duration.zero);
      expect(resumes, greaterThan(0));
      token.cancel();
      await done.future.timeout(const Duration(seconds: 2));
      expect(cancelled, isTrue);
      await subscription.cancel();
      await source.close();
    },
  );

  test(
    'shared interceptor failure completes every request without hanging',
    () async {
      final shared = Completer<void>();
      final entered = Completer<void>();
      var requests = 0;
      final dio = Dio();
      addTearDown(() => dio.close(force: true));
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) async {
            if (++requests == 2) entered.complete();
            await shared.future;
            handler.next(options);
          },
        ),
      );
      final checks = [
        for (var i = 0; i < 2; i++)
          expectLater(
            dio.get<void>('https://fixture.invalid/$i'),
            throwsA(isA<DioException>()),
          ),
      ];
      await entered.future;
      shared.completeError(StateError('synthetic shared failure'));
      await Future.wait(checks).timeout(const Duration(seconds: 2));
    },
  );
}
