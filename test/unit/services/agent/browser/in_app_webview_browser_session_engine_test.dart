// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:image/image.dart' as image;
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';
import 'package:unboundchat/services/agent/browser/browser_page_agent_script.dart';
import 'package:unboundchat/services/agent/browser/browser_tab_controller.dart';
import 'package:unboundchat/core/errors/exceptions.dart';

class _Controller extends Mock implements InAppWebViewController {}

// Model the installed Windows CDP transport, including the awaited private world.
// Reuse existing receipts so these tests still prove code mapping and no retries.
void _mockActionCdp(_Controller controller) {
  when(
    () => controller.callDevToolsProtocolMethod(
      methodName: any(named: 'methodName'),
      parameters: any(named: 'parameters'),
    ),
  ).thenAnswer((invocation) async {
    final method = invocation.namedArguments[#methodName];
    final args = invocation.namedArguments[#parameters] as Map;
    if (method == 'Page.getFrameTree') {
      return {
        'frameTree': {
          'frame': {'id': 'main'},
        },
      };
    }
    if (method == 'Page.createIsolatedWorld') return {'executionContextId': 42};
    expect(method, 'Runtime.evaluate');
    expect(args['contextId'], 42);
    expect(args['awaitPromise'], true);
    final value = await controller.evaluateJavascript(
      source: args['expression'] as String,
      contentWorld: ContentWorld.DEFAULT_CLIENT,
    );
    return {
      'result': {'value': value},
    };
  });
}

class _DownloadDio extends Mock implements Dio {}

class _Headless extends Mock implements HeadlessInAppWebView {}

class _StageFile extends Mock implements File {
  _StageFile(this.actual, this.owner);
  final File actual;
  final _StageOverrides owner;
  @override
  String get path => actual.path;
  @override
  Future<bool> exists() => actual.exists();
  @override
  Future<File> delete({bool recursive = false}) async {
    if (owner.refuseDelete) {
      throw const FileSystemException('owned cleanup refused');
    }
    await actual.delete(recursive: recursive);
    return this;
  }

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _StageHandle(await actual.open(mode: mode), owner);
}

class _StageHandle extends Mock implements RandomAccessFile {
  _StageHandle(this.actual, this.owner) {
    owner.handles.add(this);
  }
  final RandomAccessFile actual;
  final _StageOverrides owner;
  bool closed = false;
  @override
  Future<RandomAccessFile> writeFrom(
    List<int> buffer, [
    int start = 0,
    int? end,
  ]) async {
    await actual.writeFrom(buffer, start, end);
    if (!owner.written.isCompleted) owner.written.complete();
    return this;
  }

  @override
  Future<RandomAccessFile> flush() async {
    await actual.flush();
    return this;
  }

  @override
  Future<void> close() async {
    await actual.close();
    closed = true;
    owner.closedHandles++;
  }
}

final class _StageOverrides extends IOOverrides {
  _StageOverrides(this.directory);
  final String directory;
  final written = Completer<void>();
  bool refuseDelete = false;
  int closedHandles = 0;
  final handles = <_StageHandle>[];
  Future<void> closeFixtureHandles() async {
    for (final handle in handles) {
      if (!handle.closed) await handle.close();
    }
  }

  @override
  File createFile(String path) {
    final actual = super.createFile(path);
    return path.startsWith('$directory${Platform.pathSeparator}')
        ? _StageFile(actual, this)
        : actual;
  }
}

void main() {
  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.windows,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
  ]) {
    test('$platform uploads require user file picking', () {
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: platform,
      );
      expect(
        engine.uploadLimit('session'),
        platform == TargetPlatform.windows
            ? AppErrorCode.browserUploadWindowsQualificationRequired
            : AppErrorCode.browserUploadTakeoverRequired,
      );
    });
    test('$platform native popup is refused without parent replay', () async {
      final parent = _Controller();
      final cancelledChild = _Headless();
      var cancellations = 0;
      var disposed = 0;
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: platform,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        popupCancellationFactory: (id, cancel) {
          expect(id, 73);
          when(() => cancelledChild.run()).thenAnswer((_) async {
            final policy = await cancel(
              parent,
              NavigationAction(
                request: URLRequest(url: WebUri('https://popup.example/child')),
                isForMainFrame: true,
              ),
            );
            expect(policy, NavigationActionPolicy.CANCEL);
            cancellations++;
          });
          when(() => cancelledChild.dispose()).thenAnswer((_) async {
            disposed++;
          });
          return cancelledChild;
        },
      );
      final session = BrowserSession.create(
        id: 'popup-$platform',
        runId: 41,
        currentUrl: Uri.parse('https://parent.example/'),
      );
      engine.attachController(session, parent);
      final adopted = await engine.nativePopupRequested(
        session.id,
        Uri.parse('https://popup.example/child'),
        windowId: 73,
      );
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final facts = engine.tabMetadata(session.id);
      expect(facts['popup_limit'], 'popup_unsupported');
      expect(
        facts.containsKey('popup_url'),
        platform != TargetPlatform.android,
      );
      expect(
        adopted,
        platform == TargetPlatform.iOS || platform == TargetPlatform.macOS,
      );
      if (platform == TargetPlatform.iOS || platform == TargetPlatform.macOS) {
        expect(cancellations, 1);
        expect(disposed, 1);
      } else {
        expect(cancellations, 0);
        expect(disposed, 0);
      }
      if (platform == TargetPlatform.windows) {
        final replay = NavigationAction(
          request: URLRequest(url: WebUri('https://popup.example/child')),
          isForMainFrame: true,
        );
        expect(
          await engine.nativeNavigationOverrideRequested(session.id, replay),
          NavigationActionPolicy.CANCEL,
        );
        // The fence is exact and one-shot; a later explicit visit is allowed.
        expect(
          await engine.nativeNavigationOverrideRequested(session.id, replay),
          NavigationActionPolicy.ALLOW,
        );
      }
      verifyNever(() => parent.loadUrl(urlRequest: any(named: 'urlRequest')));
      await engine.dispose();
    });
  }

  test(
    'app-owned child shares group; closing first tab keeps root live and Stop closes sibling',
    () async {
      final rootController = _Controller();
      final childController = _Controller();
      final childView = _Headless();
      when(() => childView.run()).thenAnswer((_) async {});
      when(() => childView.dispose()).thenAnswer((_) async {});
      when(() => childView.webViewController).thenReturn(childController);
      late InAppWebViewBrowserSessionEngine engine;
      engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.windows,
        headlessViewFactory: () => childView,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      final session = BrowserSession.create(
        id: 'group',
        runId: 41,
        currentUrl: Uri.parse('https://parent.example/'),
      );
      engine.attachController(session, rootController);
      final before = await engine.tabs(session, action: 'list');
      when(
        () => childController.loadUrl(urlRequest: any(named: 'urlRequest')),
      ).thenAnswer((_) async {
        final nativeId = engine.nativeSessionIds.last;
        engine.nativeNavigationStarted(nativeId);
        engine.nativeNavigationCompleted(nativeId);
      });
      final opened = await engine.tabs(
        session,
        action: 'open',
        url: Uri.parse('https://child.example/'),
      );
      final childId = (opened['new_tab_ids'] as List).single as String;
      expect(opened['tab_count'], 2);
      await engine.tabs(
        session,
        action: 'close',
        tabId: before['active_tab_id'] as String,
      );
      expect(engine.tabMetadata(session.id)['active_tab_id'], childId);
      expect(
        engine.currentLiveTabSelection(session.id)?.session.id,
        session.id,
      );
      expect(
        engine.currentLiveTabSelection(session.id)?.session.currentUrl,
        Uri.parse('https://child.example/'),
      );
      expect(engine.nativeSessionIds, hasLength(1));
      await engine.tabs(session, action: 'close', tabId: childId);
      expect(engine.nativeSessionIds, isEmpty);
      // The retained root lease can create a fresh physical view after its
      // last tab closes; cloning settings never calls the retired controller.
      final reopened = await engine.tabs(
        session,
        action: 'open',
        url: Uri.parse('https://reopened.example/'),
      );
      expect(reopened['tab_count'], 1);
      final debtId = engine.nativeSessionIds.single;
      when(() => childView.dispose()).thenAnswer((_) async {
        throw StateError('exact child disposal held');
      });
      await expectLater(
        engine.closeSession(session.id),
        throwsA(isA<BrowserTabCleanupException>()),
      );
      expect(engine.nativeSessionIds, [debtId]);
      when(() => childView.dispose()).thenAnswer((_) async {});
      await engine.closeSession(session.id);
      expect(engine.nativeSessionIds, isEmpty);
      verify(() => childView.dispose()).called(3);
    },
  );

  test(
    'new open reclaims exact retired owner across engine instances',
    () async {
      var clears = 0;
      final old = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        persistentSignIn: () async => false,
        clearCookies: () async {
          if (++clears == 1) throw StateError('held cookie close');
        },
      );
      final first = BrowserSession.create(id: 'dead-run', runId: 1);
      old.attachController(first, _Controller());
      await expectLater(old.closeSession(first.id), throwsA(isA<StateError>()));
      final view = _Headless();
      when(() => view.run()).thenThrow(PlatformException(code: 'test_startup'));
      when(() => view.dispose()).thenAnswer((_) async {});
      var created = false;
      final next = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        persistentSignIn: () async => true,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        headlessViewFactory: () {
          created = true;
          return view;
        },
      );
      addTearDown(() async {
        await next.dispose();
        await old.dispose();
      });
      await next.openUrl(
        sessionId: 'fresh-run',
        runId: 2,
        url: Uri.parse('https://example.com'),
      );
      expect(
        created,
        isTrue,
        reason: 'Retired cookie owner must be closed first',
      );
      expect(clears, 2);
    },
  );

  test(
    'hung native close keeps its exact lease until a later open joins it',
    () async {
      final gate = Completer<void>();
      final view = _Headless();
      when(() => view.dispose()).thenAnswer((_) => gate.future);
      final old = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        persistentSignIn: () async => true,
      );
      old.attachController(
        BrowserSession.create(id: 'hung-native', runId: 1),
        _Controller(),
        ownedView: view,
      );
      final close = old.closeSession('hung-native');
      var created = false;
      final nextView = _Headless();
      when(
        () => nextView.run(),
      ).thenThrow(PlatformException(code: 'controlled_startup'));
      when(() => nextView.dispose()).thenAnswer((_) async {});
      final next = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        reclaimTimeout: const Duration(milliseconds: 50),
        persistentSignIn: () async => true,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        headlessViewFactory: () {
          created = true;
          return nextView;
        },
      );
      addTearDown(() async {
        if (!gate.isCompleted) gate.complete();
        await close;
        await next.dispose();
        await old.dispose();
      });
      final blocked = await next.openUrl(
        sessionId: 'next-native',
        runId: 2,
        url: Uri.parse('https://example.com'),
      );
      expect(blocked.errorType, 'browser_session_busy');
      expect(created, isFalse, reason: 'Timed-out close is still unknown');
      gate.complete();
      await close;
      await next.openUrl(
        sessionId: 'next-native',
        runId: 2,
        url: Uri.parse('https://example.com'),
      );
      expect(created, isTrue);
    },
  );

  test('new open never steals a live Android owner', () async {
    final old = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
      persistentSignIn: () async => true,
    );
    old.attachController(
      BrowserSession.create(id: 'live-run', runId: 1),
      _Controller(),
    );
    var created = false;
    final next = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
      hostLookup: (_) async => [InternetAddress('93.184.216.34')],
      headlessViewFactory: () {
        created = true;
        return _Headless();
      },
    );
    addTearDown(() async {
      await old.dispose();
      await next.dispose();
    });
    final result = await next.openUrl(
      sessionId: 'fresh-run',
      runId: 2,
      url: Uri.parse('https://example.com'),
    );
    expect(result.errorType, 'browser_session_busy');
    expect(created, isFalse);
  });

  test('native startup failure disposes the allocated browser view', () async {
    final view = _Headless();
    when(
      () => view.run(),
    ).thenThrow(PlatformException(code: 'native_startup_failed'));
    when(() => view.dispose()).thenAnswer((_) async {});
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
      headlessViewFactory: () => view,
      persistentSignIn: () async => true,
      hostLookup: (_) async => [InternetAddress('93.184.216.34')],
    );
    addTearDown(engine.dispose);
    final result = await engine.openUrl(
      sessionId: 'startup',
      runId: 1,
      url: Uri.parse('https://example.com'),
    );
    expect(result.errorType, 'browser_engine_unavailable');
    verify(() => view.dispose()).called(1);
  });

  test(
    '32 empty staged downloads refuse a 33rd before HTTP or physical stage',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'bounded-downloads.',
      );
      var requests = 0;
      final dio = _DownloadDio();
      when(
        () => dio.getUri<ResponseBody>(
          any(),
          options: any(named: 'options'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer((_) async {
        requests++;
        return Response<ResponseBody>(
          requestOptions: RequestOptions(path: 'https://example.com/file'),
          statusCode: 200,
          data: ResponseBody(const Stream<Uint8List>.empty(), 200),
        );
      });
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        downloadClientFactory: () => dio,
        downloadCookiesForUrl: (_) async => [],
        downloadDirectoryForTesting: (_) async => directory,
      );
      final session = BrowserSession.create(
        id: 'bounded-empty-downloads',
        runId: 1,
        currentUrl: Uri.parse('https://example.com/'),
      );
      engine.attachController(session, _Controller());
      addTearDown(() async {
        await engine.dispose();
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      Future<void> save() => engine.saveDownloadForTesting(
        session.id,
        DownloadStartRequest(
          contentLength: 0,
          url: WebUri('https://example.com/file'),
        ),
      );
      for (var i = 0; i < 32; i++) {
        await save();
      }
      expect(await directory.list().length, 32);
      final files = await engine.takeDownloads(session.id);
      expect(files, hasLength(32));
      await expectLater(
        Future<void>.sync(save),
        throwsA(
          isA<BrowserSessionException>().having(
            (error) => error.errorType,
            'errorType',
            'browser_download_file_limit',
          ),
        ),
      );
      expect(requests, 32);
      expect(await directory.list().length, 32);
      await engine.acknowledgeDownload(session.id, files.first.path);
      await save();
      expect(requests, 33);
      expect(await directory.list().length, 32);
    },
  );

  test(
    'retired download joins held cancel and retains exact stage failure for trusted retry',
    () async {
      final directory = await Directory.systemTemp.createTemp('cleanup-debt.');
      final overrides = _StageOverrides(directory.path)..refuseDelete = true;
      addTearDown(() async {
        await overrides.closeFixtureHandles();
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      await IOOverrides.runWithIOOverrides(() async {
        final enteredCancel = Completer<void>(),
            releaseCancel = Completer<void>();
        var bodyListened = false;
        final body = StreamController<Uint8List>(
          onListen: () {
            bodyListened = true;
          },
          onCancel: () async {
            enteredCancel.complete();
            await releaseCancel.future;
          },
        );
        final dio = _DownloadDio();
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
            data: ResponseBody(body.stream, 200),
          ),
        );
        final engine = InAppWebViewBrowserSessionEngine.testing(
          platform: TargetPlatform.android,
          hostLookup: (_) async => [InternetAddress('93.184.216.34')],
          downloadClientFactory: () => dio,
          downloadCookiesForUrl: (_) async => [],
          downloadDirectoryForTesting: (_) async => directory,
        );
        InAppWebViewBrowserSessionEngine? reconstructed;
        addTearDown(() async {
          if (!releaseCancel.isCompleted) releaseCancel.complete();
          overrides.refuseDelete = false;
          try {
            await engine.dispose();
          } finally {
            await reconstructed?.dispose();
            await overrides.closeFixtureHandles();
            if (!bodyListened) body.stream.listen((_) {});
            await body.close();
          }
        });
        final session = BrowserSession.create(
          id: 'exact-download-debt',
          runId: 1,
          currentUrl: Uri.parse('https://example.com/'),
        );
        engine.attachController(session, _Controller());
        final work = engine.saveDownloadForTesting(
          session.id,
          DownloadStartRequest(
            contentLength: 3,
            url: WebUri('https://example.com/file'),
          ),
        );
        final workFailure = expectLater(
          work,
          throwsA(isA<BrowserSessionException>()),
        );
        body.add(Uint8List.fromList([1, 2, 3]));
        await overrides.written.future;
        var closed = false;
        final closing = engine.closeSession(session.id).whenComplete(() {
          closed = true;
        });
        final closeFailure = expectLater(
          closing,
          throwsA(isA<FileSystemException>()),
        );
        await enteredCancel.future;
        expect(closed, false);
        final fresh = InAppWebViewBrowserSessionEngine.testing(
          platform: TargetPlatform.android,
        );
        reconstructed = fresh;
        final other = BrowserSession.create(
          id: 'must-not-reuse-lease',
          runId: 2,
          currentUrl: Uri.parse('https://example.com/'),
        );
        expect(
          () => fresh.attachController(other, _Controller()),
          throwsStateError,
        );
        releaseCancel.complete();
        await workFailure;
        await closeFailure;
        expect(
          overrides.closedHandles,
          1,
          reason: 'FD cleanup still executes after stage refusal',
        );
        expect(await directory.list().length, 1);
        expect(
          () => fresh.attachController(other, _Controller()),
          throwsStateError,
        );
        overrides.refuseDelete = false;
        await fresh
            .closeAllSessions(); // Reconstructed facade joins exact retired owner.
        expect(await directory.exists(), false);
        fresh.attachController(other, _Controller());
        await fresh.dispose();
        await engine.dispose();
        await body.close();
      }, overrides);
      if (await directory.exists()) await directory.delete(recursive: true);
    },
  );

  test(
    'failed original stream cancel remains unknown while independent FD and stage cleanup run',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'unknown-stream.',
      );
      final overrides = _StageOverrides(directory.path);
      addTearDown(() async {
        await overrides.closeFixtureHandles();
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      await IOOverrides.runWithIOOverrides(() async {
        var cancellations = 0;
        final body = StreamController<Uint8List>(
          onCancel: () async {
            cancellations++;
            throw StateError('unsettled stream cleanup');
          },
        );
        final dio = _DownloadDio();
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
            data: ResponseBody(body.stream, 200),
          ),
        );
        final engine = InAppWebViewBrowserSessionEngine.testing(
          platform: TargetPlatform.windows,
          hostLookup: (_) async => [InternetAddress('93.184.216.34')],
          downloadClientFactory: () => dio,
          downloadCookiesForUrl: (_) async => [],
          downloadDirectoryForTesting: (_) async => directory,
        );
        final session = BrowserSession.create(
          id: 'unknown-stream-owner',
          runId: 1,
          currentUrl: Uri.parse('https://example.com/'),
        );
        engine.attachController(session, _Controller());
        final work = engine.saveDownloadForTesting(
          session.id,
          DownloadStartRequest(
            contentLength: 3,
            url: WebUri('https://example.com/file'),
          ),
        );
        final workFailure = expectLater(
          work,
          throwsA(isA<BrowserSessionException>()),
        );
        body.add(Uint8List.fromList([1, 2, 3]));
        await overrides.written.future;
        await expectLater(engine.closeSession(session.id), throwsStateError);
        await workFailure;
        expect(overrides.closedHandles, 1);
        expect(await directory.list().length, 0);
        await expectLater(engine.closeSession(session.id), throwsStateError);
        expect(
          cancellations,
          1,
          reason: 'no-op second iterator cancel cannot erase failure',
        );
        await expectLater(engine.dispose(), throwsStateError);
      }, overrides);
      await directory.delete(recursive: true);
    },
  );

  test(
    'failed body cancellation still disposes the exact native headless view',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'native-body-debt.',
      );
      final overrides = _StageOverrides(directory.path);
      addTearDown(() async {
        await overrides.closeFixtureHandles();
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      await IOOverrides.runWithIOOverrides(() async {
        var cancellations = 0;
        final body = StreamController<Uint8List>(
          onCancel: () async {
            cancellations++;
            throw StateError('synthetic body cancellation refusal');
          },
        );
        final view = _Headless(), controller = _Controller();
        when(() => view.run()).thenAnswer((_) async {});
        when(() => view.webViewController).thenReturn(controller);
        when(() => view.dispose()).thenAnswer((_) async {});
        when(
          () => controller.getUrl(),
        ).thenAnswer((_) async => WebUri('https://example.com/'));
        when(() => controller.canGoBack()).thenAnswer((_) async => false);
        when(() => controller.canGoForward()).thenAnswer((_) async => false);
        final dio = _DownloadDio();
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
            data: ResponseBody(body.stream, 200),
          ),
        );
        final engine = InAppWebViewBrowserSessionEngine.testing(
          platform: TargetPlatform.windows,
          hostLookup: (_) async => [InternetAddress('93.184.216.34')],
          persistentSignIn: () async => true,
          headlessViewFactory: () => view,
          downloadClientFactory: () => dio,
          downloadCookiesForUrl: (_) async => [],
          downloadDirectoryForTesting: (_) async => directory,
        );
        when(
          () => controller.loadUrl(urlRequest: any(named: 'urlRequest')),
        ).thenAnswer(
          (_) async => engine.nativeNavigationCompleted('native-debt'),
        );
        final opened = await engine.openUrl(
          sessionId: 'native-debt',
          runId: 1,
          url: Uri.parse('https://example.com/'),
        );
        expect(opened.status, BrowserNavigationStatus.completed);
        final work = engine.saveDownloadForTesting(
          'native-debt',
          DownloadStartRequest(
            contentLength: 3,
            url: WebUri('https://example.com/file'),
          ),
        );
        final rejected = expectLater(
          work,
          throwsA(isA<BrowserSessionException>()),
        );
        try {
          body.add(Uint8List.fromList([1, 2, 3]));
          await overrides.written.future;
          await expectLater(
            engine.closeSession('native-debt'),
            throwsA(
              isA<BrowserTabCleanupException>().having(
                (e) => e.failures.values.single,
                'exact physical cleanup failure',
                isA<StateError>(),
              ),
            ),
          );
          await rejected;
          verify(() => view.dispose()).called(1);
          expect(overrides.closedHandles, 1);
          expect(await directory.list().length, 0);
          await expectLater(
            engine.closeSession('native-debt'),
            throwsA(
              isA<BrowserTabCleanupException>().having(
                (e) => e.failures.values.single,
                'exact physical cleanup failure',
                isA<StateError>(),
              ),
            ),
          );
          verifyNever(() => view.dispose());
          expect(
            cancellations,
            1,
            reason: 'native revocation cannot launder unknown body cleanup',
          );
        } finally {
          await rejected;
          await expectLater(
            engine.dispose(),
            throwsA(
              isA<BrowserTabCleanupException>().having(
                (e) => e.failures.values.single,
                'exact physical cleanup failure',
                isA<StateError>(),
              ),
            ),
          );
        }
      }, overrides);
    },
  );

  test(
    'Stop joins held native cookie read before lease or profile cleanup',
    () async {
      final entered = Completer<void>(), release = Completer<List<Cookie>>();
      final directory = await Directory.systemTemp.createTemp('held-cookie.');
      var cleared = 0, directoryLookups = 0;
      final dio = _DownloadDio();
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        persistentSignIn: () async => false,
        clearCookies: () async {
          cleared++;
        },
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        downloadClientFactory: () => dio,
        downloadCookiesForUrl: (_) {
          entered.complete();
          return release.future;
        },
        downloadDirectoryForTesting: (_) async {
          directoryLookups++;
          return directory;
        },
      );
      final next = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete([]);
        await engine.dispose();
        await next.dispose();
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      final session = BrowserSession.create(
        id: 'held-cookie-owner',
        runId: 1,
        currentUrl: Uri.parse('https://example.com'),
      );
      final other = BrowserSession.create(
        id: 'held-cookie-next',
        runId: 2,
        currentUrl: Uri.parse('https://example.com'),
      );
      engine.attachController(session, _Controller());
      final work = engine.saveDownloadForTesting(
        session.id,
        DownloadStartRequest(
          contentLength: 0,
          url: WebUri('https://example.com/file'),
        ),
      );
      final cancelled = expectLater(
        work,
        throwsA(isA<BrowserSessionException>()),
      );
      await entered.future;
      var closed = false;
      final closing = engine.closeSession(session.id).then((_) {
        closed = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(closed, false);
      expect(cleared, 0);
      expect(
        () => next.attachController(other, _Controller()),
        throwsStateError,
      );
      release.complete([]);
      await cancelled;
      await closing;
      expect(cleared, 1);
      expect(directoryLookups, 0);
      expect(await directory.list().length, 0);
      verifyNever(
        () => dio.getUri<ResponseBody>(
          any(),
          options: any(named: 'options'),
          cancelToken: any(named: 'cancelToken'),
        ),
      );
      next.attachController(other, _Controller());
      await next.closeSession(other.id);
    },
  );

  for (final persistent in [true, false]) {
    test(
      'Android cookie lease respects persistent sign-in $persistent',
      () async {
        var clears = 0;
        final engine = InAppWebViewBrowserSessionEngine.testing(
          platform: TargetPlatform.android,
          persistentSignIn: () async => persistent,
          clearCookies: () async => clears++,
        );
        final session = BrowserSession.create(
          id: 'cookie-$persistent',
          runId: 1,
          currentUrl: Uri.parse('https://example.com/'),
        );
        engine.attachController(session, _Controller());
        await engine.closeSession(session.id);
        expect(clears, persistent ? 0 : 1);
      },
    );
  }

  for (final teardown in ['close', 'dispose']) {
    test('pending native startup is fenced and joined on $teardown', () async {
      final entered = Completer<void>(), release = Completer<void>();
      final view = _Headless();
      when(() => view.run()).thenAnswer((_) async {
        entered.complete();
        await release.future;
      });
      when(() => view.dispose()).thenAnswer((_) async {});
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        persistentSignIn: () async => true,
        headlessViewFactory: () => view,
      );
      final opened = engine.openUrl(
        sessionId: 'pending',
        runId: 1,
        url: Uri.parse('https://example.com'),
      );
      await entered.future;
      var settled = false;
      final closed =
          (teardown == 'close'
                  ? engine.closeSession('pending')
                  : engine.dispose())
              .then((_) {
                settled = true;
              });
      await Future<void>.delayed(Duration.zero);
      expect(settled, false);
      release.complete();
      expect((await opened).errorType, 'browser_session_closed');
      await closed;
      verify(() => view.dispose()).called(1);
      // Exclusive cookie authority is released only after native startup settled.
      final next = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(
        id: 'next',
        runId: 2,
        currentUrl: Uri.parse('https://example.com'),
      );
      next.attachController(session, _Controller());
      await next.closeSession(session.id);
      await next.dispose();
      if (teardown == 'close') await engine.dispose();
    });
  }

  test(
    'close during pre-start DNS prevents allocation after late resolution',
    () async {
      final lookup = Completer<List<InternetAddress>>();
      var views = 0;
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.windows,
        hostLookup: (_) => lookup.future,
        headlessViewFactory: () {
          views++;
          throw StateError('unexpected allocation');
        },
      );
      final opened = engine.openUrl(
        sessionId: 'dns',
        runId: 1,
        url: Uri.parse('https://example.com'),
      );
      final closed = engine.closeSession('dns');
      lookup.complete([InternetAddress('93.184.216.34')]);
      expect((await opened).errorType, 'browser_session_closed');
      await closed;
      expect(views, 0);
      await engine.dispose();
    },
  );

  test(
    'failed native rollback preserves primary error and exact retry lease',
    () async {
      final view = _Headless();
      var disposals = 0;
      when(() => view.run()).thenThrow(
        const BrowserSessionException(
          status: BrowserNavigationStatus.failed,
          errorType: 'primary_startup_failure',
        ),
      );
      when(() => view.dispose()).thenAnswer((_) async {
        disposals++;
        if (disposals == 1) throw const FormatException('cleanup failed');
      });
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        headlessViewFactory: () => view,
      );
      final next = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(
        id: 'after-rollback',
        runId: 2,
        currentUrl: Uri.parse('https://example.com'),
      );
      addTearDown(() async {
        await engine.dispose();
        await next.dispose();
      });
      final failed = await engine.openUrl(
        sessionId: 'rollback',
        runId: 1,
        url: Uri.parse('https://example.com'),
      );
      expect(failed.errorType, 'primary_startup_failure');
      expect(
        () => next.attachController(session, _Controller()),
        throwsA(isA<StateError>()),
      );
      await engine.closeSession('rollback');
      expect(disposals, 2);
      next.attachController(session, _Controller());
      await next.closeSession(session.id);
      await next.dispose();
      await engine.dispose();
    },
  );

  test(
    'held native rollback retains lease until actual dispose settles',
    () async {
      final entered = Completer<void>(), release = Completer<void>();
      final view = _Headless();
      when(() => view.run()).thenThrow(
        const BrowserSessionException(
          status: BrowserNavigationStatus.failed,
          errorType: 'primary_startup_failure',
        ),
      );
      when(() => view.dispose()).thenAnswer((_) async {
        entered.complete();
        await release.future;
      });
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        headlessViewFactory: () => view,
      );
      final next = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final session = BrowserSession.create(
        id: 'after-held-rollback',
        runId: 2,
        currentUrl: Uri.parse('https://example.com'),
      );
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await engine.dispose();
        await next.dispose();
      });
      final opening = engine.openUrl(
        sessionId: 'held-rollback',
        runId: 1,
        url: Uri.parse('https://example.com'),
      );
      await entered.future;
      var closed = false;
      final closing = engine
          .closeSession('held-rollback')
          .then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, false);
      expect(
        () => next.attachController(session, _Controller()),
        throwsA(isA<StateError>()),
      );
      release.complete();
      expect((await opening).errorType, 'primary_startup_failure');
      await closing;
      next.attachController(session, _Controller());
      await next.closeSession(session.id);
      await next.dispose();
      await engine.dispose();
    },
  );

  test(
    'failed cookie cleanup keeps exact lease and retries without view access',
    () async {
      var clears = 0;
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        persistentSignIn: () async => false,
        clearCookies: () async {
          clears++;
          if (clears == 1) throw StateError('cookie cleanup failed');
        },
      );
      final next = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
      );
      final first = BrowserSession.create(
        id: 'cookie-debt',
        runId: 1,
        currentUrl: Uri.parse('https://example.com'),
      );
      final second = BrowserSession.create(
        id: 'after-cookie-debt',
        runId: 2,
        currentUrl: Uri.parse('https://example.com'),
      );
      engine.attachController(first, _Controller());
      await expectLater(
        engine.closeSession(first.id),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        engine.inspect(first, maxTextChars: 2000),
        throwsA(isA<BrowserSessionException>()),
      );
      expect(
        () => next.attachController(second, _Controller()),
        throwsA(isA<StateError>()),
      );
      await engine.closeSession(first.id);
      expect(clears, 2);
      next.attachController(second, _Controller());
      await next.closeSession(second.id);
      await next.dispose();
      await engine.dispose();
    },
  );

  test(
    'new facade recovers exact retired cookie debt without re-reading old policy',
    () async {
      var reads = 0, clears = 0;
      var retired = false;
      final old = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        persistentSignIn: () async {
          reads++;
          if (retired) throw StateError('retired preference facade');
          return false;
        },
        clearCookies: () async {
          clears++;
          if (clears <= 2) throw StateError('cookie cleanup unavailable');
        },
      );
      final owner = BrowserSession.create(
        id: 'retired-cookie-owner',
        runId: 1,
        currentUrl: Uri.parse('https://example.com'),
      );
      old.attachController(owner, _Controller());
      await expectLater(old.dispose(), throwsA(isA<StateError>()));
      retired = true;
      final rebuilt = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        clearCookies: () async => throw StateError('must use original owner'),
      );
      final fresh = BrowserSession.create(
        id: 'new-cookie-owner',
        runId: 2,
        currentUrl: Uri.parse('https://example.com'),
      );
      expect(
        () => rebuilt.attachController(fresh, _Controller()),
        throwsA(isA<StateError>()),
      );
      await expectLater(rebuilt.closeAllSessions(), throwsA(isA<StateError>()));
      expect(
        () => rebuilt.attachController(fresh, _Controller()),
        throwsA(isA<StateError>()),
      );
      await rebuilt.closeAllSessions();
      expect(clears, 3);
      expect(reads, 1);
      rebuilt.attachController(fresh, _Controller());
      await rebuilt.closeSession(fresh.id);
      await rebuilt.dispose();
    },
  );

  test('native live projection uses exact root tab membership', () async {
    registerFallbackValue(ScreenshotConfiguration());
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
    );
    addTearDown(engine.dispose);
    final parent = _Controller();
    final child = _Controller();
    final foreign = _Controller();
    for (final controller in [parent, child, foreign]) {
      when(
        () => controller.takeScreenshot(
          screenshotConfiguration: any(named: 'screenshotConfiguration'),
        ),
      ).thenAnswer((_) async => null);
    }
    engine.attachController(
      BrowserSession.create(id: 'parent', runId: 1),
      parent,
    );
    engine.attachController(
      BrowserSession.create(id: 'child', runId: 1),
      child,
    );
    engine.attachController(
      BrowserSession.create(id: 'foreign', runId: 1),
      foreign,
    );
    final tabs = BrowserTabController<Object>(
      runId: 1,
      sessionId: 'parent',
      closePage: (_) async {},
    );
    tabs.admit(engine.activeLiveTabIdentity('parent')!);
    final childTab = tabs.admit(engine.activeLiveTabIdentity('child')!);
    final original = engine.activeLiveTabIdentity('parent');
    engine.activateLiveTab('parent', 'child', tabs: tabs);
    expect(engine.activeLiveTabIdentity('parent'), isNot(same(original)));
    await engine.captureLiveThumbnail('parent');
    verify(
      () => child.takeScreenshot(
        screenshotConfiguration: any(named: 'screenshotConfiguration'),
      ),
    ).called(1);
    verifyNever(
      () => parent.takeScreenshot(
        screenshotConfiguration: any(named: 'screenshotConfiguration'),
      ),
    );
    expect(
      () => engine.activateLiveTab('parent', 'foreign', tabs: tabs),
      throwsA(isA<BrowserSessionException>()),
    );
    await tabs.close(childTab.id);
    expect(engine.activeLiveTabIdentity('parent'), same(original));
    expect(
      () => engine.activateLiveTab('parent', 'child', tabs: tabs),
      throwsA(isA<BrowserSessionException>()),
    );
    final selected = engine.activeLiveTabIdentity('parent');
    engine.activateLiveTab('parent', 'parent', tabs: tabs);
    expect(engine.activeLiveTabIdentity('parent'), isNot(same(original)));
    expect(engine.activeLiveTabIdentity('parent'), isNot(same(selected)));
    await engine.captureLiveThumbnail('parent');
    verify(
      () => parent.takeScreenshot(
        screenshotConfiguration: any(named: 'screenshotConfiguration'),
      ),
    ).called(1);
    await engine.closeSession('parent');
    expect(engine.activeLiveTabIdentity('parent'), isNull);
  });

  // A live tile's twice-a-second preview asked for a full-resolution PNG and
  // decoded it in pure Dart on the UI isolate, which is slow for a phone-sized
  // frame, so scrolling froze everywhere.
  test('live preview asks the platform for a scaled JPEG', () async {
    registerFallbackValue(ScreenshotConfiguration());
    final frame = image.Image(width: 1440, height: 3200);
    for (final pixel in frame) {
      pixel
        ..r = pixel.x * 255 ~/ 1440
        ..g = pixel.y * 255 ~/ 3200
        ..b = 96;
    }
    final phoneFrame = Uint8List.fromList(image.encodeJpg(frame));
    final controller = _Controller();
    when(
      () => controller.takeScreenshot(
        screenshotConfiguration: any(named: 'screenshotConfiguration'),
      ),
    ).thenAnswer((_) async => phoneFrame);
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
      clearCookies: () async {},
    );
    addTearDown(engine.dispose);
    final session = BrowserSession.create(
      id: 'live-preview',
      runId: 1,
      currentUrl: Uri.parse('https://example.com/'),
    );
    engine.attachController(session, controller);

    final preview = await engine.captureLiveThumbnail(session.id);

    final requested =
        verify(
              () => controller.takeScreenshot(
                screenshotConfiguration: captureAny(
                  named: 'screenshotConfiguration',
                ),
              ),
            ).captured.single
            as ScreenshotConfiguration?;
    expect(requested?.compressFormat, CompressFormat.JPEG);
    expect(requested?.snapshotWidth, liveThumbnailSnapshotWidth);
    expect(preview, isNotNull);
    expect(preview!.length, lessThanOrEqualTo(60 * 1024));
    expect(image.decodeJpg(preview)!.width, 480);
  });

  test('WebView maps v2 action codes from a fake controller', () async {
    final controller = _Controller();
    _mockActionCdp(controller);
    when(
      () => controller.evaluateJavascript(
        source: any(named: 'source'),
        contentWorld: any(named: 'contentWorld'),
      ),
    ).thenAnswer(
      (_) async => {
        'ok': false,
        'code': 'COVERED',
        'detail': {'coveredName': 'Cookies'},
        'beforeRev': 1,
        'afterRev': 1,
        'url': 'https://example.com/',
        'navigated': false,
        'changedRefs': <String>[],
      },
    );
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
    );
    final session = BrowserSession.create(
      id: 'v2',
      runId: 1,
      currentUrl: Uri.parse('https://example.com/'),
    );
    engine.attachController(session, controller);
    addTearDown(engine.dispose);
    final outcome = await engine.act(
      session,
      BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
    );
    expect(outcome.code, BrowserActionCode.covered);
    expect(outcome.detail, containsPair('coveredName', 'Cookies'));
  });

  test('WebView2 cleanup cannot replace a finished input result', () async {
    final controller = _Controller();
    var releases = 0;
    when(
      () => controller.callDevToolsProtocolMethod(
        methodName: any(named: 'methodName'),
        parameters: any(named: 'parameters'),
      ),
    ).thenAnswer((invocation) async {
      final method = invocation.namedArguments[#methodName];
      final args = invocation.namedArguments[#parameters] as Map;
      if (method == 'Page.getFrameTree') {
        return {
          'frameTree': {
            'frame': {'id': 'main'},
          },
        };
      }
      if (method == 'Page.createIsolatedWorld') {
        return {'executionContextId': 42};
      }
      if (method == 'Runtime.releaseObject') {
        releases++;
        throw PlatformException(code: 'fixture_release_failed');
      }
      if (method == 'Runtime.evaluate') {
        final expression = args['expression'] as String;
        if (expression.contains('inputTarget')) {
          return {
            'result': {'objectId': 'pinned'},
          };
        }
        final value = expression.contains('prepareInput')
            ? {
                'code': 'OK',
                'ticket': 1,
                'route': 'native',
                'point': {'x': 22, 'y': 44},
              }
            : expression.contains('finishInput')
            ? {
                'ok': true,
                'code': 'OK',
                'input': 'native',
                'beforeRev': 1,
                'afterRev': 2,
                'url': 'https://example.com/',
                'navigated': false,
                'changedRefs': <String>[],
              }
            : {'code': 'OK'};
        return {
          'result': {'value': value},
        };
      }
      return <String, dynamic>{};
    });
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
    );
    final session = BrowserSession.create(
      id: 'cleanup-result',
      runId: 1,
      currentUrl: Uri.parse('https://example.com/'),
    );
    engine.attachController(session, controller);
    addTearDown(engine.dispose);
    final outcome = await engine.act(
      session,
      BrowserActionRequest(
        doc: 'a' * 32,
        ref: 'e1',
        action: 'fill',
        text: 'safe text',
      ),
    );
    expect(outcome.code, BrowserActionCode.ok);
    expect(outcome.input, 'native');
    expect(releases, 1);
  });

  test('snapshot waits for the new page agent after navigation', () async {
    final controller = _Controller();
    var attempts = 0;
    when(
      () => controller.evaluateJavascript(
        source: any(named: 'source'),
        contentWorld: any(named: 'contentWorld'),
      ),
    ).thenAnswer((invocation) async {
      expect(
        invocation.namedArguments[#source],
        contains(BrowserPageAgentScript.absentSentinel),
      );
      attempts++;
      if (attempts < 3) return BrowserPageAgentScript.absentSentinel;
      return {
        'doc': 'a' * 32,
        'rev': 1,
        'url': 'https://example.com/next',
        'title': 'Next page',
        'viewport': {
          'w': 400,
          'h': 600,
          'dpr': 1,
          'scrollX': 0,
          'scrollY': 0,
          'scrollHeight': 600,
        },
        'nodes': <Object>[],
        'frames': <Object>[],
        'scrollRoots': <Object>[],
        'text': 'Next page',
        'truncated': false,
        'offset': 0,
      };
    });
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
    );
    final session = BrowserSession.create(
      id: 'retry-snapshot',
      runId: 1,
      currentUrl: Uri.parse('https://example.com/next'),
    );
    engine.attachController(session, controller);
    addTearDown(engine.dispose);
    expect((await engine.snapshot(session)).title, 'Next page');
    expect(attempts, 3);
  });

  test('absent action agent is never retried', () async {
    final controller = _Controller();
    _mockActionCdp(controller);
    var attempts = 0;
    when(
      () => controller.evaluateJavascript(
        source: any(named: 'source'),
        contentWorld: any(named: 'contentWorld'),
      ),
    ).thenAnswer((_) async {
      attempts++;
      return BrowserPageAgentScript.absentSentinel;
    });
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
    );
    final session = BrowserSession.create(
      id: 'no-action-retry',
      runId: 1,
      currentUrl: Uri.parse('https://example.com/'),
    );
    engine.attachController(session, controller);
    addTearDown(engine.dispose);
    final outcome = await engine.act(
      session,
      BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
    );
    expect(outcome.code, BrowserActionCode.timeout);
    expect(attempts, 1);
  });

  test('absent page agent stops after twelve retries', () async {
    final controller = _Controller();
    var attempts = 0;
    when(
      () => controller.evaluateJavascript(
        source: any(named: 'source'),
        contentWorld: any(named: 'contentWorld'),
      ),
    ).thenAnswer((_) async {
      attempts++;
      return BrowserPageAgentScript.absentSentinel;
    });
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
    );
    final session = BrowserSession.create(
      id: 'retry-cap',
      runId: 1,
      currentUrl: Uri.parse('https://example.com/'),
    );
    engine.attachController(session, controller);
    addTearDown(engine.dispose);
    await expectLater(
      engine.extract(session),
      throwsA(
        isA<BrowserSessionException>().having(
          (error) => error.errorType,
          'errorType',
          'browser_page_bridge_unavailable',
        ),
      ),
    );
    expect(attempts, 13);
  });

  test('read-only page call retries a torn-down context', () async {
    final controller = _Controller();
    var attempts = 0;
    when(
      () => controller.evaluateJavascript(
        source: any(named: 'source'),
        contentWorld: any(named: 'contentWorld'),
      ),
    ).thenAnswer((_) async {
      attempts++;
      if (attempts == 1) {
        throw PlatformException(code: 'execution_context_destroyed');
      }
      return <String, Object?>{'text': 'Ready'};
    });
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
    );
    final session = BrowserSession.create(
      id: 'torn-context',
      runId: 1,
      currentUrl: Uri.parse('https://example.com/'),
    );
    engine.attachController(session, controller);
    addTearDown(engine.dispose);
    expect((await engine.extract(session))['text'], 'Ready');
    expect(attempts, 2);
  });

  test('WebView native page event carries address and history', () async {
    final controller = _Controller();
    when(() => controller.getTitle()).thenAnswer((_) async => 'Next page');
    when(() => controller.canGoBack()).thenAnswer((_) async => true);
    when(() => controller.canGoForward()).thenAnswer((_) async => false);
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
    );
    final session = BrowserSession.create(
      id: 'native-event',
      runId: 1,
      currentUrl: Uri.parse('https://example.com/'),
    );
    engine.attachController(session, controller);
    addTearDown(engine.dispose);
    final next = engine.liveNavigations.first;
    engine.nativeLiveNavigationObserved(
      session.id,
      url: Uri.parse('https://example.com/next?secret=value'),
    );
    final event = await next;
    expect(event.url.path, '/next');
    expect(event.title, 'Next page');
    expect(event.canGoBack, isTrue);
  });

  test(
    'WebView reports a lost action response as unknown without retry',
    () async {
      final controller = _Controller();
      _mockActionCdp(controller);
      when(
        () => controller.evaluateJavascript(
          source: any(named: 'source'),
          contentWorld: any(named: 'contentWorld'),
        ),
      ).thenAnswer((_) async => null);
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.windows,
      );
      final session = BrowserSession.create(
        id: 'unknown',
        runId: 1,
        currentUrl: Uri.parse('https://example.com/'),
      );
      engine.attachController(session, controller);
      addTearDown(engine.dispose);
      final outcome = await engine.act(
        session,
        BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
      );
      expect(outcome.code, BrowserActionCode.timeout);
      verify(
        () => controller.evaluateJavascript(
          source: any(named: 'source'),
          contentWorld: any(named: 'contentWorld'),
        ),
      ).called(1);
    },
  );

  test(
    'WebView holds confirm and refuses popup without parent replay',
    () async {
      final controller = _Controller();
      when(
        () => controller.loadUrl(urlRequest: any(named: 'urlRequest')),
      ).thenAnswer((_) async {});
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.windows,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      final session = BrowserSession.create(
        id: 'dialog',
        runId: 1,
        currentUrl: Uri.parse('https://example.com/'),
      );
      engine.attachController(session, controller);
      addTearDown(engine.dispose);
      final pending = engine.nativeConfirmRequested(session.id, 'Continue?');
      await Future<void>.delayed(Duration.zero);
      expect((await engine.pendingDialog(session))['type'], 'confirm');
      expect(await engine.answerDialog(session, accept: false), isTrue);
      expect(await pending, isFalse);
      final popup = await engine.nativePopupRequested(
        session.id,
        Uri.parse('https://other.example/new'),
      );
      expect(popup, isFalse);
      verifyNever(
        () => controller.loadUrl(urlRequest: any(named: 'urlRequest')),
      );
    },
  );

  for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
    test('$platform checks DNS before allocating its WebView', () async {
      var lookups = 0;
      var views = 0;
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: platform,
        headlessViewFactory: () {
          views++;
          throw StateError('native_view_unavailable_in_unit_test');
        },
        hostLookup: (_) async {
          lookups++;
          return [InternetAddress('192.168.1.2')];
        },
      );
      final result = await engine.openUrl(
        sessionId: 'apple',
        runId: 1,
        url: Uri.parse('https://example.com'),
      );
      expect(result.status, BrowserNavigationStatus.blocked);
      expect(result.errorType, 'blocked_url_host');
      expect(lookups, 1);
      expect(views, 0);
    });

    test('$platform checks both frame types against private DNS', () async {
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: platform,
        hostLookup: (_) async => [InternetAddress('10.0.0.2')],
      );
      for (final mainFrame in [true, false]) {
        expect(
          await engine.navigationBlockError(
            Uri.parse('https://public.example/frame'),
            isMainFrame: mainFrame,
          ),
          'blocked_url_host',
        );
        expect(
          await engine.navigationBlockError(
            Uri.parse('file:///private/a'),
            isMainFrame: mainFrame,
          ),
          'unsupported_url_scheme',
        );
      }
      expect(
        await engine.navigationBlockError(
          Uri.parse('about:blank'),
          isMainFrame: true,
          initialDocument: true,
        ),
        isNull,
      );
      expect(
        await engine.navigationBlockError(
          Uri.parse('data:text/plain,hello'),
          isMainFrame: false,
          initialDocument: true,
        ),
        'unsupported_url_scheme',
      );
    });

    test(
      '$platform rejects local names even with a public DNS answer',
      () async {
        final engine = InAppWebViewBrowserSessionEngine.testing(
          platform: platform,
          hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        );
        expect(
          await engine.navigationBlockError(
            Uri.parse('https://printer.local/'),
            isMainFrame: false,
          ),
          'blocked_url_host',
        );
        expect(
          await engine.navigationBlockError(
            Uri.parse('https://example.com/'),
            isMainFrame: true,
          ),
          isNull,
        );
      },
    );

    for (final persistent in [true, false]) {
      test('$platform persistent store flag is $persistent', () {
        final settings = browserWebViewSettings(
          platform,
          persistent: persistent,
        );
        expect(settings.incognito, !persistent);
        expect(settings.contentBlockers, isNotEmpty);
        expect(settings.useShouldOverrideUrlLoading, isTrue);
        expect(settings.useOnDownloadStart, isTrue);
        expect(settings.useShouldInterceptRequest, isFalse);
        expect(browserBootstrapData(platform)?.data, isEmpty);
        expect(
          browserViewport(platform),
          platform == TargetPlatform.iOS
              ? const Size(390, 844)
              : const Size(1280, 900),
        );
      });
    }

    test('$platform download cookies stay in the selected store', () async {
      var cookieReads = 0;
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: platform,
        downloadCookiesForUrl: (url) async {
          cookieReads++;
          expect(url.host, 'example.com');
          return [Cookie(name: 'session', value: 'private')];
        },
      );
      final url = Uri.parse('https://example.com/download');
      expect(
        await engine.downloadCookiesForTesting(url, persistent: false),
        isEmpty,
      );
      expect(cookieReads, 0);
      expect(
        await engine.downloadCookiesForTesting(url, persistent: true),
        hasLength(1),
      );
      expect(cookieReads, 1);
    });

    test('$platform download saves to the workspace staging path', () async {
      final directory = Directory(
        'build/apple-browser-download-test/${platform.name}',
      );
      final dio = _DownloadDio();
      when(
        () => dio.getUri<ResponseBody>(
          any(),
          options: any(named: 'options'),
          cancelToken: any(named: 'cancelToken'),
        ),
      ).thenAnswer((invocation) async {
        final options = invocation.namedArguments[#options] as Options;
        expect(options.headers?['Cookie'], 'session=valid');
        expect(options.followRedirects, isFalse);
        return Response<ResponseBody>(
          requestOptions: RequestOptions(path: 'https://example.com/file'),
          statusCode: 200,
          headers: Headers.fromMap({
            Headers.contentTypeHeader: ['text/plain'],
          }),
          data: ResponseBody(Stream.value(Uint8List.fromList([1, 2, 3])), 200),
        );
      });
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: platform,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        downloadClientFactory: () => dio,
        downloadDirectoryForTesting: (_) async => directory,
        downloadCookiesForUrl: (_) async => [
          Cookie(name: 'session', value: 'valid'),
        ],
      );
      final session = BrowserSession.create(
        id: 'download-${platform.name}',
        runId: 1,
        currentUrl: Uri.parse('https://example.com/'),
      );
      engine.attachController(session, _Controller());
      addTearDown(() async {
        await engine.dispose();
        if (await directory.exists()) await directory.delete(recursive: true);
      });
      await engine.saveDownloadForTesting(
        session.id,
        DownloadStartRequest(
          contentLength: 3,
          url: WebUri('https://example.com/file'),
          suggestedFilename: 'file.txt',
        ),
      );
      final saved = (await engine.takeDownloads(session.id)).single;
      expect(saved.path, startsWith(directory.path));
      expect(saved.name, 'file.txt');
      expect(await File(saved.path).readAsBytes(), [1, 2, 3]);
      await engine.acknowledgeDownload(session.id, saved.path);
      expect(await File(saved.path).exists(), isFalse);
    });

    test('$platform forgets cookies and WebKit website data', () async {
      var cookiesCleared = 0;
      var websiteDataCleared = 0;
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: platform,
        clearCookies: () async {
          cookiesCleared++;
        },
        clearAppleWebsiteData: () async {
          websiteDataCleared++;
        },
      );
      await engine.forgetAllData();
      expect(cookiesCleared, 1);
      expect(websiteDataCleared, 1);
    });

    test('$platform forgets only matching website records', () async {
      final deletedDomains = <String>[];
      final removedRecords = <WebsiteDataRecord>[];
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: platform,
        deleteAppleSiteCookies: (domain) async {
          deletedDomains.add(domain);
        },
        fetchAppleWebsiteData: () async => [
          WebsiteDataRecord(displayName: 'example.com'),
          WebsiteDataRecord(displayName: 'cdn.example.com'),
          WebsiteDataRecord(displayName: 'example.com.evil.test'),
        ],
        removeAppleWebsiteData: (records) async {
          removedRecords.addAll(records);
        },
      );
      await engine.forgetSiteCookies('example.com', ['example.com']);
      expect(deletedDomains, ['example.com']);
      expect(removedRecords.map((record) => record.displayName), [
        'example.com',
        'cdn.example.com',
      ]);
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.windows]) {
    for (final action in ['click', 'followLink', 'fill', 'submit']) {
      test('$platform denies $action before any page evaluation', () async {
        final controller = _Controller();
        var evaluations = 0;
        when(
          () => controller.evaluateJavascript(
            source: any(named: 'source'),
            contentWorld: any(named: 'contentWorld'),
          ),
        ).thenAnswer((_) async {
          evaluations++;
          return {'ok': false, 'appliedCount': 1};
        });
        when(
          () => controller.getUrl(),
        ).thenAnswer((_) async => WebUri('https://example.com/form'));
        when(() => controller.canGoBack()).thenAnswer((_) async => false);
        when(() => controller.canGoForward()).thenAnswer((_) async => false);
        final engine = InAppWebViewBrowserSessionEngine.testing(
          platform: platform,
          clearCookies: () async {},
        );
        final session = BrowserSession.create(
          id: 'action',
          runId: 1,
          currentUrl: Uri.parse('https://example.com/form'),
        );
        engine.attachController(session, controller);
        addTearDown(engine.dispose);
        final draft = BrowserActionDraft(
          id: 'approved',
          sessionId: session.id,
          kind: action == 'fill'
              ? BrowserActionKind.fillDraft
              : BrowserActionKind.submitDraft,
          createdAt: DateTime.now(),
          expiresAt: DateTime.now().add(const Duration(minutes: 5)),
          targetElementId: 'replaced-target',
          fieldValues: const {'replaced-target': 'private-value'},
          fieldSensitivity: const {
            'replaced-target': BrowserFormFieldSensitivity.safe,
          },
        );
        final result = await switch (action) {
          'click' => engine.click(session, elementId: 'replaced-target'),
          'followLink' => engine.followLink(session, elementId: 'forged-href'),
          'fill' => engine.applyFillDraft(session, draft),
          _ => engine.executeSubmitDraft(session, draft),
        };
        expect(evaluations, 0);
        expect(result.status, BrowserNavigationStatus.blocked);
        expect(
          result.errorType,
          action == 'submit'
              ? 'browser_submit_payload_unverifiable'
              : 'browser_engine_unavailable',
        );
      });
    }
  }

  for (final operation in ['back', 'forward', 'open']) {
    for (final native in [
      null,
      'http://example.com/form',
      'https://example.com:444/form',
      'https://other.example/form',
      'race',
      'url-race',
      'history-race',
      'target-race',
      'stable',
    ]) {
      if (native == 'target-race' && operation != 'open') continue;
      if (native == 'history-race' && operation == 'open') continue;
      test(
        '$operation checks native URL and navigation state: $native',
        () async {
          final controller = _Controller();
          late InAppWebViewBrowserSessionEngine engine;
          var actions = 0;
          var race = native == 'race';
          var reads = 0;
          engine = InAppWebViewBrowserSessionEngine.testing(
            platform: TargetPlatform.windows,
            hostLookup: (host) async {
              if (native == 'target-race' && host == 'new.example') {
                engine.nativeNavigationStarted('nav');
              }
              if (race) {
                race = false;
                engine.nativeNavigationStarted('nav');
              }
              return [InternetAddress('93.184.216.34')];
            },
          );
          final session = BrowserSession.create(
            id: 'nav',
            runId: 1,
            currentUrl: Uri.parse('https://example.com/form'),
          );
          engine.attachController(session, controller);
          addTearDown(engine.dispose);
          when(() => controller.getUrl()).thenAnswer((_) async {
            reads++;
            if (native == 'url-race' && reads == 2) {
              return WebUri('https://other.example/');
            }
            return native == null
                ? null
                : WebUri(
                    native.contains('race') || native == 'stable'
                        ? 'https://example.com/form'
                        : native,
                  );
          });
          Future<bool> canNavigate() async {
            if (native == 'history-race') engine.nativeNavigationStarted('nav');
            return true;
          }

          when(() => controller.canGoBack()).thenAnswer((_) => canNavigate());
          when(
            () => controller.canGoForward(),
          ).thenAnswer((_) => canNavigate());
          Future<void> navigate() async {
            actions++;
            engine.nativeNavigationStarted('nav');
            engine.nativeNavigationCompleted('nav');
          }

          when(() => controller.goBack()).thenAnswer((_) => navigate());
          when(() => controller.goForward()).thenAnswer((_) => navigate());
          when(
            () => controller.loadUrl(urlRequest: any(named: 'urlRequest')),
          ).thenAnswer((_) => navigate());
          final result = await switch (operation) {
            'back' => engine.goBack(session),
            'forward' => engine.goForward(session),
            _ => engine.openUrl(
              sessionId: 'nav',
              runId: 1,
              url: Uri.parse('https://new.example/'),
            ),
          };
          final admitted =
              native == 'stable' ||
              native == 'http://example.com/form' ||
              native == 'https://example.com:444/form' ||
              native == 'https://other.example/form';
          expect(actions, admitted ? 1 : 0);
          expect(
            result.status,
            admitted
                ? BrowserNavigationStatus.completed
                : BrowserNavigationStatus.blocked,
          );
        },
      );
    }
  }

  test(
    'blocked approved drafts reach service and close releases Android lease',
    () async {
      final engine = _AdmittedEngine();
      final service = AgentBrowserSessionService(engine: engine);
      addTearDown(engine.dispose);
      final opened = await service.openUrl(
        runId: 1,
        url: 'https://example.com',
      );
      final fill = service.createFillDraft(
        runId: 1,
        sessionId: opened.sessionId,
        fieldValues: const {'target': 'private-value'},
        fieldSensitivity: const {'target': BrowserFormFieldSensitivity.safe},
      );
      final submit = service.createSubmitDraft(
        runId: 1,
        sessionId: opened.sessionId,
        targetElementId: 'target',
      );
      final results = [
        await service.applyFillDraft(
          runId: 1,
          draftId: fill.id,
          externalActionConfirmed: true,
        ),
        await service.executeSubmitDraft(
          runId: 1,
          draftId: submit.id,
          externalActionConfirmed: true,
        ),
        await service.click(
          runId: 1,
          sessionId: opened.sessionId,
          elementId: 'target',
        ),
        await service.followLink(
          runId: 1,
          sessionId: opened.sessionId,
          elementId: 'target',
        ),
      ];
      for (var index = 0; index < results.length; index++) {
        final result = results[index];
        expect(result.status, BrowserNavigationStatus.blocked);
        expect(
          result.errorType,
          index == 1
              ? 'browser_submit_payload_unverifiable'
              : 'browser_engine_unavailable',
        );
      }
      verifyNever(
        () => engine.controller.evaluateJavascript(
          source: any(named: 'source'),
          contentWorld: any(named: 'contentWorld'),
        ),
      );
      await service.closeSession(opened.sessionId);
      // A second engine shares the production Android lease.
      final next = _AdmittedEngine();
      addTearDown(next.dispose);
      final nextService = AgentBrowserSessionService(engine: next);
      expect(
        (await nextService.openUrl(
          runId: 2,
          url: 'https://example.com',
        )).isSuccess,
        isTrue,
      );
      await nextService.dispose();
    },
  );

  setUpAll(() {
    registerFallbackValue(ContentWorld.PAGE);
    registerFallbackValue(URLRequest(url: WebUri('https://example.com')));
    registerFallbackValue(Uri.parse('https://example.com/'));
    registerFallbackValue(Options());
  });

  group('BrowserSubresourcePolicy', () {
    test('blocks private literals without DNS', () async {
      var lookupCount = 0;
      final policy = BrowserSubresourcePolicy(
        hostLookup: (host) async {
          lookupCount++;
          return [InternetAddress('93.184.216.34')];
        },
      );

      expect(
        await policy.shouldBlock(Uri.parse('http://127.0.0.1/image.png')),
        isTrue,
      );
      expect(lookupCount, 0);
    });

    test('blocks private DNS answers and caches each host decision', () async {
      var lookupCount = 0;
      final policy = BrowserSubresourcePolicy(
        hostLookup: (host) async {
          lookupCount++;
          return [InternetAddress('192.168.1.20')];
        },
      );

      expect(
        await policy.shouldBlock(
          Uri.parse('https://assets.example.test/image.png'),
        ),
        isTrue,
      );
      expect(
        await policy.shouldBlock(
          Uri.parse('https://assets.example.test/styles.css'),
        ),
        isTrue,
      );
      expect(lookupCount, 1);
    });

    test('allows public hosts and non-network resources', () async {
      var lookupCount = 0;
      final policy = BrowserSubresourcePolicy(
        hostLookup: (host) async {
          lookupCount++;
          return [InternetAddress('93.184.216.34')];
        },
      );

      expect(
        await policy.shouldBlock(Uri.parse('https://cdn.example.test/app.js')),
        isFalse,
      );
      expect(
        await policy.shouldBlock(Uri.parse('data:text/plain,local')),
        isFalse,
      );
      expect(lookupCount, 1);
    });

    test('matches navigation behavior when DNS lookup fails', () async {
      final policy = BrowserSubresourcePolicy(
        hostLookup: (host) async =>
            throw const SocketException('lookup failed'),
      );

      expect(
        await policy.shouldBlock(
          Uri.parse('https://unresolved.example.test/image.png'),
        ),
        isFalse,
      );
    });
  });

  group('BrowserSessionAdmission', () {
    test('serialized sessions refuse overlap until the lease is released', () {
      final admission = BrowserSessionAdmission(serializeSessions: true);

      expect(admission.tryAcquire('session-a'), isTrue);
      expect(admission.tryAcquire('session-b'), isFalse);
      expect(admission.activeSessionId, 'session-a');

      admission.release('session-a');

      expect(admission.tryAcquire('session-b'), isTrue);
      expect(admission.activeSessionId, 'session-b');
    });

    test('releasing a non-owner cannot unlock the active session', () {
      final admission = BrowserSessionAdmission(serializeSessions: true);

      expect(admission.tryAcquire('session-a'), isTrue);
      admission.release('session-b');

      expect(admission.tryAcquire('session-b'), isFalse);
      expect(admission.activeSessionId, 'session-a');
    });

    test('unserialized platforms allow concurrent sessions', () {
      final admission = BrowserSessionAdmission(serializeSessions: false);

      expect(admission.tryAcquire('session-a'), isTrue);
      expect(admission.tryAcquire('session-b'), isTrue);
      expect(admission.activeSessionId, isNull);
    });
  });
}

// Supplies only a successful native open; all service actions use the real engine.
class _AdmittedEngine extends InAppWebViewBrowserSessionEngine {
  _AdmittedEngine()
    : super.testing(
        platform: TargetPlatform.android,
        clearCookies: () async {},
      );

  final controller = _Controller();

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    final session = BrowserSession.create(
      id: sessionId,
      runId: runId,
      currentUrl: url,
    );
    attachController(session, controller);
    return BrowserNavigationResult.completed(session: session);
  }
}
