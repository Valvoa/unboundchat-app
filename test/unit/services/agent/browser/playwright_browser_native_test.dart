// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/browser_page_script.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_process.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_session_engine.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../helpers/test_database.dart';

Never _failReply(Object error, StackTrace stack) =>
    Error.throwWithStackTrace(TestFailure('reply'), stack);

class _WorkspacePaths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _WorkspacePaths(this.root);

  final String root;

  String _path(String name) {
    final directory = Directory(p.join(root, name));
    directory.createSync(recursive: true);
    return directory.path;
  }

  @override
  Future<String?> getTemporaryPath() async => _path('tmp');

  @override
  Future<String?> getApplicationSupportPath() async => _path('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _path('docs');

  @override
  Future<String?> getApplicationCachePath() async => _path('cache');
}

void main() {
  final executable = Platform.environment['UNBOUND_TEST_CHROMIUM'];
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  final installedDriver = Platform.environment['UNBOUND_TEST_DRIVER'];
  final installedLauncher = Platform.environment['UNBOUND_TEST_LAUNCHER'];
  setUpAll(() async {
    if (installedDriver == null && installedLauncher == null) return;
    expect(
      installedDriver,
      isNotNull,
      reason: 'Installed qualification requires the actual driver.',
    );
    expect(
      installedLauncher,
      isNotNull,
      reason: 'Installed qualification requires the actual launcher.',
    );
    final bundle = p.dirname(installedDriver!);
    expect(installedLauncher, p.join(bundle, 'launch.sh'));
    expect(node, p.join(bundle, 'runtime', 'bin', 'node'));
    expect(
      executable,
      p.join(
        bundle,
        'chromium',
        'chrome-headless-shell-linux64',
        'chrome-headless-shell',
      ),
    );
    final verified = await Process.run('python3', [
      '${Directory.current.path}/tool/linux/verify_browser_runtime.py',
      '--bundle',
      bundle,
    ]);
    expect(
      verified.exitCode,
      0,
      reason: 'Installed bundle must match the reviewed public runtime lock.',
    );
  });
  test(
    'real Chromium click updates the live address during takeover',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = server.listen((request) {
        request.response.headers.contentType = ContentType.html;
        request.response.write(
          request.uri.path == '/next'
              ? '<!doctype html><title>Next page</title><p>Arrived</p>'
              : '<!doctype html><title>Start page</title>'
                    '<a href="/next?secret=value" '
                    'style="display:block;width:150px;height:80px">Go next</a>',
        );
        request.response.close();
      });
      BrowserUrlValidation loopbackPolicy(String raw) {
        final uri = Uri.tryParse(raw);
        if (uri == null ||
            uri.host != '127.0.0.1' ||
            uri.port != server.port ||
            uri.scheme != 'http') {
          return const BrowserUrlValidation.blocked('blocked_url_host');
        }
        return BrowserUrlValidation.allowed(
          navigationUri: uri,
          safeUri: Uri(
            scheme: uri.scheme,
            host: uri.host,
            port: uri.port,
            path: uri.path,
          ),
        );
      }

      final ledgerRoot = await Directory.systemTemp.createTemp(
        'browser-native-live-',
      );
      final root = Directory.current.path;
      final engine = PlaywrightBrowserSessionEngine(
        paths: PlaywrightBrowserPaths(
          node: node!,
          driver: installedDriver ?? '$root/linux/browser/driver.mjs',
          namespaceLauncher: installedLauncher,
          chromium: executable!,
        ),
        persistentSignIn: () async => false,
        profileDirectory: p.join(ledgerRoot.path, 'profile'),
        testUrlPolicy: loopbackPolicy,
      );
      final service = AgentBrowserSessionService(
        engine: engine,
        testUrlPolicy: loopbackPolicy,
      );
      addTearDown(() async {
        await service.dispose();
        await engine.dispose();
        await requests.cancel();
        await server.close(force: true);
        await ledgerRoot.delete(recursive: true);
      });
      var admissionFailed = false;
      AppLogger.instance.installSessionSink((line) {
        if (line.contains(' operation=linux_helper_admission ')) {
          admissionFailed = true;
        }
      });
      final BrowserNavigationResult opened;
      try {
        opened = await service.openUrl(
          runId: 1,
          url: 'http://127.0.0.1:${server.port}/',
        );
      } catch (_, stack) {
        Error.throwWithStackTrace(
          TestFailure(admissionFailed ? 'admission' : 'launch'),
          stack,
        );
      } finally {
        AppLogger.instance.clearSessionSink();
      }
      final openPhase = switch (opened) {
        _ when admissionFailed => 'admission',
        BrowserNavigationResult(timedOut: true) => 'reply',
        BrowserNavigationResult(status: BrowserNavigationStatus.blocked) ||
        BrowserNavigationResult(
          errorType: 'browser_navigation_failed',
        ) => 'navigation',
        _ => 'launch',
      };
      expect(
        opened.status,
        BrowserNavigationStatus.completed,
        reason: openPhase,
      );
      expect(opened.isSuccess, isTrue);
      await engine
          .attachLive(opened.sessionId)
          .timeout(
            const Duration(seconds: 12),
            onTimeout: () => throw StateError('attachLive did not finish'),
          )
          .onError(_failReply);
      await service
          .requestTakeover(opened.sessionId, 'test')
          .timeout(
            const Duration(seconds: 12),
            onTimeout: () => throw StateError('requestTakeover did not finish'),
          )
          .onError(_failReply);
      final originalTab = engine.tabMetadata(opened.sessionId)['active_tab_id'];
      expect(originalTab, isA<String>(), reason: 'navigation');
      const destination = (pathMatches: true, titleMatches: true);
      final arrivals = <({bool pathMatches, bool titleMatches})>[];
      final arrival = Completer<void>();
      bool arrived() {
        final state = service.liveStateFor(1);
        return arrivals.isNotEmpty &&
            arrivals.last == destination &&
            state?.url?.path == '/next' &&
            state?.url?.query == '' &&
            state?.title == 'Next page';
      }

      final navigations = engine.liveNavigations.listen((event) {
        if (event.sessionId == opened.sessionId) {
          arrivals.add((
            pathMatches: event.url.path == '/next',
            titleMatches: event.title == 'Next page',
          ));
          if (!arrival.isCompleted && arrived()) {
            arrival.complete();
          }
        }
      });
      addTearDown(navigations.cancel);
      await engine
          .userInput(opened.sessionId, 'user_click', {'x': 40.0, 'y': 30.0})
          .timeout(
            const Duration(seconds: 12),
            onTimeout: () => throw StateError('userClick did not finish'),
          )
          .onError(_failReply);
      if (!arrived()) {
        await arrival.future.timeout(
          const Duration(seconds: 8),
          onTimeout: () => throw TestFailure('navigation'),
        );
      }
      expect(
        arrivals,
        predicate<Iterable<Object>>(
          (events) => events.isNotEmpty && events.last == destination,
          'navigation',
        ),
        reason: 'navigation',
      );
      expect(service.liveStateFor(1)?.url?.path, '/next', reason: 'navigation');
      expect(
        service.liveStateFor(1)?.url?.query,
        isEmpty,
        reason: 'navigation',
      );
      expect(service.liveStateFor(1)?.title, 'Next page', reason: 'navigation');
      expect(
        engine.tabMetadata(opened.sessionId)['active_tab_id'],
        originalTab,
        reason: 'navigation',
      );
    },
    skip: !Platform.isLinux || executable == null || node == null,
  );
  test(
    'real Chromium download imports into the run workspace',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final workspaceRoot = await Directory.systemTemp.createTemp(
        'browser-native-workspace-',
      );
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _WorkspacePaths(workspaceRoot.path);
      AppDirectories.clearCache();
      final db = createTestDatabase();
      final runs = AgentRunRepository(db);
      final workspace = AgentWorkspaceRepository(db);
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = server.listen((request) {
        if (request.uri.path == '/download') {
          request.response.headers.contentType = ContentType.text;
          request.response.headers.add(
            'content-disposition',
            'attachment; filename="fixture.txt"',
          );
          request.response.write('downloaded fixture');
        } else {
          request.response.headers.contentType = ContentType.html;
          request.response.write(
            '<!doctype html><title>Download fixture</title>',
          );
        }
        request.response.close();
      });
      final root = Directory.current.path;
      final browser = PlaywrightBrowserProcess(
        ownerDirectory: () async =>
            Directory(p.join(workspaceRoot.path, 'native-owners')),
        paths: PlaywrightBrowserPaths(
          node: node!,
          driver: installedDriver ?? '$root/linux/browser/driver.mjs',
          namespaceLauncher: installedLauncher,
          chromium: executable!,
        ),
        authorize: (raw, {required navigation}) async {
          final url = Uri.parse(raw);
          return url.host == '127.0.0.1' && url.port == server.port
              ? null
              : 'blocked_url_host';
        },
      );
      addTearDown(() async {
        await browser.close();
        await requests.cancel();
        await server.close(force: true);
        await db.close();
        AppDirectories.clearCache();
        PathProviderPlatform.instance = previousPaths;
        if (await workspaceRoot.exists()) {
          await workspaceRoot.delete(recursive: true);
        }
      });
      final bridge = BrowserPageBridgeScript(
        contentWorld: ContentWorld.world(name: 'unboundAgent'),
      );
      expect(
        await browser.request('initialize', {
          'browserExecutable': executable,
          'bridgeName': bridge.bridgeName,
          'bridgeSource': bridge.initializerSource,
          'width': 1280,
          'height': 2200,
        }),
        {'ready': true},
      );
      await browser.request('navigate', {
        'url': 'http://127.0.0.1:${server.port}/',
      });
      await browser.request('takeover_start');
      try {
        await browser.request('user_navigate', {
          'url': 'http://127.0.0.1:${server.port}/download',
        });
      } on BrowserSessionException catch (error) {
        // Chromium reports a download as a cancelled document navigation.
        expect(error.errorType, 'browser_navigation_failed');
      }
      List<Object?> downloads = const [];
      for (var attempt = 0; attempt < 8 && downloads.isEmpty; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
        downloads = (await browser.request('take_downloads') as List)
            .cast<Object?>();
      }
      expect(downloads, hasLength(1));
      final item = (downloads.single as Map).cast<String, Object?>();
      final run = await runs.createRun(query: 'fixture', title: 'Download');
      final stored = await workspace.addFileFromPath(
        run: run,
        sourcePath: item['path']! as String,
        fileName: item['name']! as String,
        kind: AgentWorkspaceFileKind.data,
        mimeType: 'text/plain',
        extractText: false,
      );
      expect(await File(stored.filePath).readAsString(), 'downloaded fixture');
      expect(stored.fileSize, 18);
      await browser.request('ack_download', {'path': item['path']});
    },
    skip: executable == null || node == null
        ? 'Set UNBOUND_TEST_CHROMIUM and UNBOUND_TEST_NODE'
        : false,
  );
  test(
    'real private Dart pipes drive the isolated app bridge in Chromium',
    () async {
      final ledgerRoot = await Directory.systemTemp.createTemp(
        'browser-native-pipes-',
      );
      final bridge = BrowserPageBridgeScript(
        contentWorld: ContentWorld.world(name: 'unboundAgent'),
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final requests = server.listen((request) {
        request.response.headers.contentType = ContentType.html;
        request.response.write(
          '''<!doctype html><title>Native fixture</title>
        <label>Name<input name="name"></label>
        <label>Password<input type="password" value="synthetic-private-value"></label>
        <button onclick="document.title='Clicked'">Try click</button>
        <script>window[${jsonEncode(bridge.bridgeName)}]={version:999}</script>''',
        );
        request.response.close();
      });
      final root = Directory.current.path;
      final browser = PlaywrightBrowserProcess(
        ownerDirectory: () async =>
            Directory('${ledgerRoot.path}/native-owners'),
        paths: PlaywrightBrowserPaths(
          node: node!,
          driver: installedDriver ?? '$root/linux/browser/driver.mjs',
          namespaceLauncher: installedLauncher,
          chromium: executable!,
        ),
        // Only this synthetic loopback fixture is authorized in this test.
        authorize: (raw, {required navigation}) async {
          final url = Uri.parse(raw);
          return url.host == '127.0.0.1' && url.port == server.port
              ? null
              : 'blocked_url_host';
        },
      );
      addTearDown(() async {
        await browser.close();
        await requests.cancel();
        await server.close(force: true);
        // Only settled native ownership permits removal of the fixture ledger.
        await ledgerRoot.delete(recursive: true);
      });
      expect(
        await browser.request('initialize', {
          'browserExecutable': executable,
          'bridgeName': bridge.bridgeName,
          'bridgeSource': bridge.initializerSource,
          'width': 1280,
          'height': 2200,
        }),
        {'ready': true},
      );
      final navigation =
          await browser.request('navigate', {
                'url': 'http://127.0.0.1:${server.port}/',
              })
              as Map;
      expect(navigation['title'], 'Native fixture');
      final snapshot =
          jsonDecode(
                await browser.request('inspect', {
                      'maxTextChars': 5000,
                      'maxElements': 100,
                    })
                    as String,
              )
              as Map;
      expect(jsonEncode(snapshot), isNot(contains('synthetic-private-value')));
      final forms =
          jsonDecode(
                await browser.request('forms', {'maxFields': 20}) as String,
              )
              as Map;
      expect(jsonEncode(forms), isNot(contains('synthetic-private-value')));
      final name =
          (forms['fields'] as List).firstWhere(
                (field) => field['label'] == 'Name',
              )
              as Map;
      final filled = jsonDecode(
        await browser.request('fill', {
              'values': {name['id']: 'Fixture name'},
            })
            as String,
      );
      expect(filled['applied'], 1);
      final button =
          (snapshot['elements'] as List).firstWhere(
                (element) => element['label'] == 'Try click',
              )
              as Map;
      final clicked =
          await browser.request('activate', {'elementId': button['id']}) as Map;
      expect(clicked['title'], 'Clicked');
      final jpeg = base64Decode(await browser.request('screenshot') as String);
      expect(jpeg.take(3), [255, 216, 255]);
    },
    skip: !Platform.isLinux || executable == null || node == null,
  );
}
