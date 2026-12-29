// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_download.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';

class _Controller extends Mock implements InAppWebViewController {}

class _Dio extends Mock implements Dio {}

// Only opening is synthetic; collection, staging, acknowledgement and cleanup
// use the actual WebView engine under the public importer's ownership.
class _Downloads extends Fake
    implements BrowserSessionEngine, BrowserDownloadSessionEngine {
  _Downloads(this.engine);
  final InAppWebViewBrowserSessionEngine engine;
  late String sessionId;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    this.sessionId = sessionId;
    final session = BrowserSession.create(
      id: sessionId,
      runId: runId,
      currentUrl: url,
    );
    engine.attachController(session, _Controller());
    return BrowserNavigationResult.completed(session: session);
  }

  @override
  Future<List<BrowserDownloadCandidate>> takeDownloads(String id) =>
      engine.takeDownloads(id);
  @override
  Future<void> acknowledgeDownload(String id, String path) =>
      engine.acknowledgeDownload(id, path);
  @override
  Future<void> closeSession(String id) => engine.closeSession(id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    registerFallbackValue(Uri.parse('https://example.com'));
    registerFallbackValue(Options());
    registerFallbackValue(CancelToken());
  });
  test(
    'failed workspace saver retries retained bytes with one publication in flight',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'webview-download-retry.',
      );
      addTearDown(() async {
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      final dio = _Dio();
      when(
        () => dio.getUri<ResponseBody>(
          any(),
          options: any(named: 'options'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer(
        (_) async => Response<ResponseBody>(
          requestOptions: RequestOptions(path: 'https://example.com/file'),
          statusCode: 200,
          data: ResponseBody(Stream.value(Uint8List.fromList([1, 2, 3])), 200),
        ),
      );
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        downloadClientFactory: () => dio,
        downloadCookiesForUrl: (_) async => [],
        downloadDirectoryForTesting: (_) async => directory,
      );
      final downloads = _Downloads(engine);
      var calls = 0;
      final entered = Completer<void>();
      final release = Completer<void>();
      final service = AgentBrowserSessionService(
        engine: downloads,
        saveDownload: (runId, path, name, bytes, mime) async {
          calls++;
          expect(await File(path).readAsBytes(), [1, 2, 3]);
          if (calls == 1) throw StateError('controlled publication refusal');
          if (calls == 2) {
            entered.complete();
            await release.future;
          } else {
            // Publication has succeeded, but another cleanup removed its stage
            // before acknowledgement. Missing staging is already acknowledged.
            await File(path).delete();
          }
          return AgentBrowserDownloadedFile(
            fileId: 1,
            name: name,
            bytes: bytes,
          );
        },
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await service.dispose();
        await engine.dispose();
      });
      await service.openUrl(runId: 1, url: 'https://example.com');
      await engine.saveDownloadForTesting(
        downloads.sessionId,
        DownloadStartRequest(
          contentLength: 3,
          url: WebUri('https://example.com/file'),
        ),
      );
      await expectLater(service.collectDownloadedFiles(1), throwsStateError);
      expect(await directory.list().length, 1);
      final retry = service.collectDownloadedFiles(1);
      // Attach the assertion before waiting, so a regression cannot hang the test.
      final retried = expectLater(retry, completion(hasLength(1)));
      await Future.any([entered.future, retry]);
      expect(calls, 2);
      final concurrent = service.collectDownloadedFiles(1);
      await Future<void>.delayed(Duration.zero);
      expect(calls, 2);
      release.complete();
      await retried;
      expect(await concurrent, hasLength(1));
      expect(await engine.takeDownloads(downloads.sessionId), isEmpty);
      expect(await directory.list().length, 0);
      await engine.saveDownloadForTesting(
        downloads.sessionId,
        DownloadStartRequest(
          contentLength: 3,
          url: WebUri('https://example.com/file'),
        ),
      );
      await expectLater(
        service.collectDownloadedFiles(1),
        completion(hasLength(1)),
      );
      expect(await service.collectDownloadedFiles(1), isEmpty);
      expect(calls, 3);
      // A completed acknowledgement stays harmless on subsequent calls.
      await engine.saveDownloadForTesting(
        downloads.sessionId,
        DownloadStartRequest(
          contentLength: 3,
          url: WebUri('https://example.com/file'),
        ),
      );
      final candidate = (await engine.takeDownloads(
        downloads.sessionId,
      )).single;
      await Future.wait([
        downloads.acknowledgeDownload(downloads.sessionId, candidate.path),
        downloads.acknowledgeDownload(downloads.sessionId, candidate.path),
      ]);
      await downloads.acknowledgeDownload(downloads.sessionId, candidate.path);
      expect(await directory.list().length, 0);
      expect(await engine.takeDownloads(downloads.sessionId), isEmpty);
      await engine.saveDownloadForTesting(
        downloads.sessionId,
        DownloadStartRequest(
          contentLength: 3,
          url: WebUri('https://example.com/file'),
        ),
      );
      final blocked = (await engine.takeDownloads(downloads.sessionId)).single;
      await File(blocked.path).delete();
      // A directory at the owned path produces a real, non-missing I/O error.
      await Directory(blocked.path).create();
      await expectLater(
        downloads.acknowledgeDownload(downloads.sessionId, blocked.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(await engine.takeDownloads(downloads.sessionId), isEmpty);
      await Directory(blocked.path).delete();
      await downloads.acknowledgeDownload(downloads.sessionId, blocked.path);
      await downloads.acknowledgeDownload(downloads.sessionId, blocked.path);
    },
  );
}
