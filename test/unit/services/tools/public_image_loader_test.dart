// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/tools/public_image_loader.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import '../../../helpers/service_failure_logs.dart';

const _onePixelPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
    'nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==';

Uint8List get _onePixelPng => base64Decode(_onePixelPngBase64);

void main() {
  test('body stream failure closes the response and logs no content', () async {
    final failureLogs = captureServiceFailureLogs();
    var closed = false;
    final loader = PublicImageLoader(
      transport: _FakeTransport(
        (_) async => _response(
          headers: {HttpHeaders.contentTypeHeader: 'image/png'},
          body: Stream<List<int>>.error(StateError('private-failure-content')),
          onClose: () => closed = true,
        ),
      ),
    );
    await expectLater(
      loader.load('https://images.example/fixture.png'),
      throwsA(_hasFailure(PublicImageLoadFailure.bodyReadFailed)),
    );
    expect(closed, isTrue);
    expectServiceFailureLog(
      failureLogs,
      event: 'agent.image_read.degraded',
      source: 'public_image_loader',
    );
  });

  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'accepts a real gzip image whose wire length differs from decoded length',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final encoded = gzip.encode(_onePixelPng);
      expect(encoded.length, isNot(_onePixelPng.length));
      final requests = server.listen((request) async {
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
        request.response.contentLength = encoded.length;
        request.response.add(encoded);
        await request.response.close();
      });
      addTearDown(requests.cancel);
      final transport = PublicUrlFetchTransport(
        lookup: (_) async => [InternetAddress('93.184.216.34')],
        socketConnector: (_, _, _) =>
            Socket.connect(server.address, server.port),
      );
      final loaded = await HttpOverrides.runWithHttpOverrides(
        () => PublicImageLoader(
          transport: transport,
        ).load('http://images.example:${server.port}/compressed.png'),
        _LoopbackHttpOverrides(),
      );
      expect(loaded.bytes, _onePixelPng);
    },
  );

  test('blocks a private first URL without opening the transport', () async {
    final transport = _FakeTransport((_) {
      fail('The transport must not see a blocked URL.');
    });
    final loader = PublicImageLoader(transport: transport);

    await expectLater(
      loader.load('http://127.0.0.1/private.png'),
      throwsA(_hasFailure(PublicImageLoadFailure.blockedUrl)),
    );
    expect(transport.requestedUris, isEmpty);
  });

  test('blocks a redirect to a private URL before the next request', () async {
    var closed = false;
    final transport = _FakeTransport(
      (_) async => _response(
        statusCode: HttpStatus.found,
        headers: {HttpHeaders.locationHeader: 'http://10.0.0.4/image.png'},
        onClose: () => closed = true,
      ),
    );
    final loader = PublicImageLoader(transport: transport);

    await expectLater(
      loader.load('https://images.example/start'),
      throwsA(_hasFailure(PublicImageLoadFailure.blockedRedirect)),
    );
    expect(transport.requestedUris, hasLength(1));
    expect(closed, isTrue);
  });

  test('validates and requests each public redirect hop', () async {
    var index = 0;
    var closeCount = 0;
    final transport = _FakeTransport((_) async {
      index += 1;
      if (index == 1) {
        return _response(
          statusCode: HttpStatus.temporaryRedirect,
          headers: {HttpHeaders.locationHeader: '/second'},
          onClose: () => closeCount += 1,
        );
      }
      return _pngResponse(onClose: () => closeCount += 1);
    });
    final loader = PublicImageLoader(transport: transport);

    final image = await loader.load('https://images.example/first');

    expect(image.bytes, _onePixelPng);
    expect(transport.requestedUris.map((uri) => uri.path), [
      '/first',
      '/second',
    ]);
    expect(closeCount, 2);
  });

  test(
    'rejects an oversized Content-Length without reading the body',
    () async {
      var listened = false;
      var closed = false;
      final transport = _FakeTransport(
        (_) async => _response(
          headers: {
            HttpHeaders.contentTypeHeader: 'image/png',
            HttpHeaders.contentLengthHeader: '9',
          },
          body: Stream<List<int>>.multi((controller) {
            listened = true;
            controller.add(_onePixelPng);
            controller.close();
          }),
          onClose: () => closed = true,
        ),
      );
      final loader = PublicImageLoader(transport: transport, maxByteCount: 8);

      await expectLater(
        loader.load('https://images.example/large.png'),
        throwsA(_hasFailure(PublicImageLoadFailure.imageTooLarge)),
      );
      expect(listened, isFalse);
      expect(closed, isTrue);
    },
  );

  test('stops a chunked body as soon as it passes the byte limit', () async {
    var closed = false;
    final transport = _FakeTransport(
      (_) async => _response(
        headers: {HttpHeaders.contentTypeHeader: 'image/png'},
        body: Stream.fromIterable([
          _onePixelPng.sublist(0, 5),
          _onePixelPng.sublist(5, 10),
        ]),
        onClose: () => closed = true,
      ),
    );
    final loader = PublicImageLoader(transport: transport, maxByteCount: 8);

    await expectLater(
      loader.load('https://images.example/chunked.png'),
      throwsA(_hasFailure(PublicImageLoadFailure.imageTooLarge)),
    );
    expect(closed, isTrue);
  });

  test(
    'rejects a Content-Length that does not match the received body',
    () async {
      var closed = false;
      final transport = _FakeTransport(
        (_) async => _response(
          headers: {
            HttpHeaders.contentTypeHeader: 'image/png',
            HttpHeaders.contentLengthHeader: '${_onePixelPng.length + 1}',
          },
          body: Stream.value(_onePixelPng),
          onClose: () => closed = true,
        ),
      );
      final loader = PublicImageLoader(transport: transport);

      await expectLater(
        loader.load('https://images.example/short.png'),
        throwsA(_hasFailure(PublicImageLoadFailure.contentLengthMismatch)),
      );
      expect(closed, isTrue);
    },
  );

  test('times out a stalled body and closes its response', () async {
    final body = StreamController<List<int>>();
    addTearDown(body.close);
    var closed = false;
    final transport = _FakeTransport(
      (_) async => _response(
        headers: {HttpHeaders.contentTypeHeader: 'image/png'},
        body: body.stream,
        onClose: () => closed = true,
      ),
    );
    final loader = PublicImageLoader(
      transport: transport,
      receiveIdleTimeout: const Duration(milliseconds: 20),
      totalTimeout: const Duration(seconds: 1),
    );

    final load = loader.load('https://images.example/stalled.png');
    body.add(_onePixelPng.sublist(0, 8));

    await expectLater(
      load,
      throwsA(_hasFailure(PublicImageLoadFailure.receiveTimeout)),
    );
    expect(closed, isTrue);
  });

  test('enforces the total deadline and closes its response', () async {
    final body = StreamController<List<int>>();
    addTearDown(body.close);
    var closed = false;
    final transport = _FakeTransport(
      (_) async => _response(
        headers: {HttpHeaders.contentTypeHeader: 'image/png'},
        body: body.stream,
        onClose: () => closed = true,
      ),
    );
    final loader = PublicImageLoader(
      transport: transport,
      receiveIdleTimeout: const Duration(seconds: 1),
      totalTimeout: const Duration(milliseconds: 20),
    );

    await expectLater(
      loader.load('https://images.example/total-timeout.png'),
      throwsA(_hasFailure(PublicImageLoadFailure.totalTimeout)),
    );
    expect(closed, isTrue);
  });

  test('cancels a body read and closes its response', () async {
    final body = StreamController<List<int>>();
    addTearDown(body.close);
    var closed = false;
    final transport = _FakeTransport(
      (_) async => _response(
        headers: {HttpHeaders.contentTypeHeader: 'image/png'},
        body: body.stream,
        onClose: () => closed = true,
      ),
    );
    final loader = PublicImageLoader(transport: transport);
    final cancellation = PublicImageLoadCancellation();

    final load = loader.load(
      'https://images.example/cancel.png',
      cancellation: cancellation,
    );
    await Future<void>.delayed(Duration.zero);
    cancellation.cancel();

    await expectLater(
      load,
      throwsA(_hasFailure(PublicImageLoadFailure.cancelled)),
    );
    expect(closed, isTrue);
  });

  test('closes a response that arrives after cancellation', () async {
    final pending = Completer<PublicUrlFetchResponse>();
    var closed = false;
    final transport = _FakeTransport((_) => pending.future);
    final loader = PublicImageLoader(transport: transport);
    final cancellation = PublicImageLoadCancellation();

    final load = loader.load(
      'https://images.example/late.png',
      cancellation: cancellation,
    );
    var settled = false;
    final rejected =
        expectLater(
          load,
          throwsA(_hasFailure(PublicImageLoadFailure.cancelled)),
        ).whenComplete(() {
          settled = true;
        });
    cancellation.cancel();
    await transport.signalObserved.future;
    expect(settled, isFalse, reason: 'Opening remains physically owned');
    pending.complete(_pngResponse(onClose: () => closed = true));
    await rejected;
    expect(closed, isTrue);
  });

  for (final deadline in [false, true]) {
    test(
      'opening ${deadline ? 'deadline' : 'Stop'} joins late response and held physical close',
      () async {
        final opening = Completer<PublicUrlFetchResponse>();
        final closeEntered = Completer<void>(),
            releaseClose = Completer<void>();
        final transport = _FakeTransport((_) => opening.future);
        final cancellation = PublicImageLoadCancellation();
        final loader = PublicImageLoader(
          transport: transport,
          totalTimeout: deadline
              ? const Duration(milliseconds: 20)
              : const Duration(seconds: 2),
        );
        var settled = false, closed = false, bodyReads = 0;
        final load = loader.load(
          'https://images.example/held.png',
          cancellation: cancellation,
        );
        final rejected =
            expectLater(
              load,
              throwsA(
                _hasFailure(
                  deadline
                      ? PublicImageLoadFailure.totalTimeout
                      : PublicImageLoadFailure.cancelled,
                ),
              ),
            ).whenComplete(() {
              settled = true;
            });
        if (!deadline) {
          cancellation.cancel();
        }
        await transport.signalObserved.future;
        expect(settled, isFalse);
        final body = Stream<List<int>>.multi((controller) {
          bodyReads++;
          controller.close();
        });
        opening.complete(
          PublicUrlFetchResponse(
            uri: Uri.https('images.example', '/held.png'),
            statusCode: 200,
            body: body,
            headerReader: (_) => 'image/png',
            close: () async {
              closeEntered.complete();
              await releaseClose.future;
              closed = true;
            },
          ),
        );
        await closeEntered.future;
        expect(
          settled,
          isFalse,
          reason: 'Actual late response close must join',
        );
        expect(closed, isFalse);
        expect(
          bodyReads,
          0,
          reason: 'Cancelled opening cannot publish/read late plaintext',
        );
        releaseClose.complete();
        await rejected;
        expect(closed, isTrue);
        expect(transport.requestedUris, hasLength(1));
      },
    );
  }

  test('loads a valid PNG response and a valid PNG data URI', () async {
    var closed = false;
    final loader = PublicImageLoader(
      transport: _FakeTransport(
        (_) async => _pngResponse(onClose: () => closed = true),
      ),
    );

    final network = await loader.load('https://images.example/image.png');
    final inline = await loader.load(
      'data:image/png;base64,$_onePixelPngBase64',
    );

    expect(network.bytes, _onePixelPng);
    expect(network.mimeType, 'image/png');
    expect(inline.bytes, _onePixelPng);
    expect(inline.mimeType, 'image/png');
    expect(closed, isTrue);
  });

  test('rejects malformed and oversized base64 before image decode', () async {
    final loader = PublicImageLoader(
      transport: _FakeTransport((_) => fail('Data URIs must not fetch.')),
      maxByteCount: 4,
    );

    await expectLater(
      loader.load('data:image/png;base64,AAAA!'),
      throwsA(_hasFailure(PublicImageLoadFailure.invalidDataUrl)),
    );
    await expectLater(
      loader.load('data:image/png;base64,AAAAAAAA'),
      throwsA(_hasFailure(PublicImageLoadFailure.imageTooLarge)),
    );
  });

  test('rejects unsupported MIME and mislabeled or malformed bodies', () async {
    final responses = <PublicUrlFetchResponse>[
      _response(
        headers: {HttpHeaders.contentTypeHeader: 'text/plain'},
        body: Stream.value(_onePixelPng),
      ),
      _response(
        headers: {HttpHeaders.contentTypeHeader: 'image/jpeg'},
        body: Stream.value(_onePixelPng),
      ),
      _response(
        headers: {HttpHeaders.contentTypeHeader: 'image/png'},
        body: Stream.value(utf8.encode('not an image')),
      ),
    ];
    final loader = PublicImageLoader(
      transport: _FakeTransport((_) async => responses.removeAt(0)),
    );

    await expectLater(
      loader.load('https://images.example/wrong-type'),
      throwsA(_hasFailure(PublicImageLoadFailure.unsupportedImageMime)),
    );
    await expectLater(
      loader.load('https://images.example/mislabeled'),
      throwsA(_hasFailure(PublicImageLoadFailure.imageMimeMismatch)),
    );
    await expectLater(
      loader.load('https://images.example/malformed'),
      throwsA(_hasFailure(PublicImageLoadFailure.invalidImageBody)),
    );
  });

  test('checks decoded dimensions before allowing image bytes', () async {
    final loader = PublicImageLoader(
      transport: _FakeTransport((_) async => _pngResponse()),
      maxPixelCount: 0,
    );

    await expectLater(
      loader.load('https://images.example/pixel.png'),
      throwsA(_hasFailure(PublicImageLoadFailure.decodedImageTooLarge)),
    );
  });

  test('bounds cached bytes and validates them as an image', () async {
    final loader = PublicImageLoader(
      transport: _FakeTransport((_) => fail('Cached bytes must not fetch.')),
      maxByteCount: 8,
    );

    await expectLater(
      loader.load(
        'https://images.example/cached.png',
        cachedBytes: _onePixelPng,
      ),
      throwsA(_hasFailure(PublicImageLoadFailure.imageTooLarge)),
    );
  });

  test('rejects non-success status and too many redirects', () async {
    final statuses = <int>[HttpStatus.notFound, HttpStatus.found];
    final loader = PublicImageLoader(
      transport: _FakeTransport((_) async {
        final status = statuses.removeAt(0);
        return _response(
          statusCode: status,
          headers: status == HttpStatus.found
              ? {HttpHeaders.locationHeader: '/again'}
              : const {},
        );
      }),
      maxRedirects: 0,
    );

    await expectLater(
      loader.load('https://images.example/missing.png'),
      throwsA(_hasFailure(PublicImageLoadFailure.httpStatus)),
    );
    await expectLater(
      loader.load('https://images.example/redirect.png'),
      throwsA(_hasFailure(PublicImageLoadFailure.redirectLimit)),
    );
  });
}

Matcher _hasFailure(PublicImageLoadFailure failure) =>
    isA<PublicImageLoadException>().having(
      (error) => error.failure,
      'failure',
      failure,
    );

PublicUrlFetchResponse _pngResponse({void Function()? onClose}) {
  return _response(
    headers: {
      HttpHeaders.contentTypeHeader: 'image/png',
      HttpHeaders.contentLengthHeader: '${_onePixelPng.length}',
    },
    body: Stream.value(_onePixelPng),
    onClose: onClose,
  );
}

PublicUrlFetchResponse _response({
  int statusCode = HttpStatus.ok,
  Map<String, String> headers = const {},
  Stream<List<int>>? body,
  void Function()? onClose,
}) {
  return PublicUrlFetchResponse(
    uri: Uri.parse('https://images.example/image.png'),
    statusCode: statusCode,
    body: body ?? const Stream.empty(),
    headerReader: (name) => headers[name.toLowerCase()] ?? headers[name],
    close: () => onClose?.call(),
  );
}

class _FakeTransport extends PublicUrlFetchTransport {
  _FakeTransport(this._onGet);

  final Future<PublicUrlFetchResponse> Function(Uri uri) _onGet;
  final requestedUris = <Uri>[];
  final signalObserved = Completer<void>();

  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) {
    requestedUris.add(uri);
    unawaited(
      cancellationSignal?.then<void>((_) {
        if (!signalObserved.isCompleted) {
          signalObserved.complete();
        }
      }),
    );
    return _onGet(uri);
  }
}

// Use real sockets only within the explicitly pinned loopback fixture.
class _LoopbackHttpOverrides extends HttpOverrides {}
