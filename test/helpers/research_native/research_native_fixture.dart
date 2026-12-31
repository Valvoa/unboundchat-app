// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_session_engine.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/playwright_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/code_sandbox_process_owner.dart';

import 'package:unboundchat/services/agent/code/webview_code_sandbox.dart';

import 'package:unboundchat/core/async/bounded.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

import '../research_evaluation/evaluation_deadlines.dart';
import 'captured_browser_fixture.dart';
import 'research_native_inputs.dart';

/// Real Chromium execution at existing production seams, with synthetic public
/// pages admitted only at this fixture's one loopback origin. No provider APIs.
/// Native body means shipped WebView JavaScript, not physical Android evidence.
class ResearchNativeFixture {
  ResearchNativeFixture._(
    this.root,
    this.server,
    this._requests,
    this.node,
    this.chromium,
    this.repoRoot,
  );

  final Directory root;
  final HttpServer server;
  final StreamSubscription<HttpRequest> _requests;
  final String node;
  final String chromium;
  final String repoRoot;
  final _codeOwners = <CodeSandboxProcessOwner>[];
  final _engines = <PlaywrightBrowserSessionEngine>[];
  final _services = <AgentBrowserSessionService>[];
  final _stopped = Completer<void>();
  final _runs = <Future<CodeRunResult>>{};
  final pages = <String, String>{};
  bool offline = false;
  bool _closed = false;
  Future<void>? _closing;
  int requestCount = 0;
  final requestCounts = <String, int>{};

  static bool get available =>
      Platform.isLinux &&
      Platform.environment['UNBOUND_RESEARCH_TEST_NODE'] != null &&
      Platform.environment['UNBOUND_RESEARCH_TEST_CHROMIUM'] != null;

  static Future<ResearchNativeFixture> create({String? repositoryRoot}) async {
    final node = Platform.environment['UNBOUND_RESEARCH_TEST_NODE'];
    final chromium = Platform.environment['UNBOUND_RESEARCH_TEST_CHROMIUM'];
    if (node == null || chromium == null) {
      throw StateError(
        'Set UNBOUND_RESEARCH_TEST_NODE and UNBOUND_RESEARCH_TEST_CHROMIUM',
      );
    }
    final repo = repositoryRoot ?? Directory.current.path;
    for (final path in [
      node,
      chromium,
      '${researchPlaywrightDirectory(repo)}/index.mjs',
    ]) {
      if (!await File(path).exists()) {
        throw StateError('Native fixture path unavailable');
      }
    }
    final root = await createOwnedBrowserFixtureDirectory(
      'ub-research-native-',
    );
    try {
      final browserNode = Platform.environment['UNBOUND_TEST_NODE'];
      final browserChrome = Platform.environment['UNBOUND_TEST_CHROMIUM'];
      final browserLauncher = Platform.environment['UNBOUND_TEST_LAUNCHER'];
      if (browserNode != null &&
          browserChrome != null &&
          browserLauncher != null) {
        final browser = Directory('${root.path}/reviewed-browser');
        await browser.create();
        for (final name in [
          'driver.mjs',
          'download_streams.mjs',
          'tabs.mjs',
          'native_actions.mjs',
          'upload_transport.mjs',
          'chromium.sh',
          'launch.sh',
        ]) {
          await File('$repo/linux/browser/$name').copy('${browser.path}/$name');
        }
        await File(
          '$repo/test/helpers/research_native/captured_browser_launcher.py',
        ).copy('${browser.path}/node-entry.py');
        await File('${browser.path}/chromium-entry.py').writeAsString(
          '#!/usr/bin/python3\nimport os,sys\nos.execv(${jsonEncode(browserChrome)},[${jsonEncode(browserChrome)},*sys.argv[1:]])\n',
        );
        await File('${browser.path}/runtime.json').writeAsString(
          jsonEncode({
            'node': browserNode,
            'namespace_launcher': browserLauncher,
            'capture_directory': Platform
                .environment['UNBOUND_TEST_CAPTURED_BROWSER_OWNER_CAPTURE_DIR'],
          }),
        );
        await File('${browser.path}/pids.jsonl').writeAsString('');
        await Directory('${browser.path}/node_modules').create();
        await Link(
          '${browser.path}/node_modules/playwright-core',
        ).create(researchPlaywrightDirectory(repo));
        if (await File(browserLauncher).readAsString() !=
            await File('${browser.path}/launch.sh').readAsString()) {
          throw StateError('Reviewed browser launcher changed');
        }
        final permission = await Process.run('chmod', [
          '700',
          '${browser.path}/node-entry.py',
          '${browser.path}/chromium-entry.py',
          '${browser.path}/chromium.sh',
        ]);
        if (permission.exitCode != 0) {
          throw StateError('Reviewed browser bootstrap mode unavailable');
        }
      }
    } on Object {
      await root.delete(recursive: true);
      rethrow;
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    late final ResearchNativeFixture fixture;
    final requests = server.listen((request) async {
      fixture.requestCount++;
      fixture.requestCounts.update(
        request.uri.path,
        (n) => n + 1,
        ifAbsent: () => 1,
      );
      if (fixture.offline) {
        final socket = await request.response.detachSocket();
        socket.destroy();
        return;
      }
      request.response.headers.contentType = ContentType.html;
      final html = fixture.pages[request.uri.path];
      request.response.statusCode = html == null ? 404 : 200;
      request.response.write(
        html ?? '<!doctype html><title>Missing fixture</title>',
      );
      await request.response.close();
    });
    fixture = ResearchNativeFixture._(
      root,
      server,
      requests,
      node,
      chromium,
      repo,
    );
    return fixture;
  }

  Uri url(String path) =>
      Uri(scheme: 'http', host: '127.0.0.1', port: server.port, path: path);

  BrowserUrlValidation urlPolicy(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host != '127.0.0.1' ||
        uri.port != server.port ||
        uri.userInfo.isNotEmpty) {
      return const BrowserUrlValidation.blocked(
        'fixture_external_request_denied',
      );
    }
    return BrowserUrlValidation.allowed(
      navigationUri: uri,
      safeUri: uri.replace(query: '', fragment: ''),
    );
  }

  Future<void> _captureCodeOwner(CodeSandboxProcessOwner owner) async {
    _codeOwners.add(owner);
    if (_closed) {
      await owner.close();
      return;
    }
    final root = Platform.environment['UNBOUND_TEST_CODE_OWNER_CAPTURE_DIR'];
    if (root == null) return;
    final receipt = owner.receipt!;
    final cgroup = receipt['cgroup'] as String;
    final caps = {
      for (final name in ['memory.max', 'memory.swap.max', 'pids.max'])
        name: (await File('$cgroup/$name').readAsString()).trim(),
    };
    if (jsonEncode(caps) !=
        jsonEncode({
          'memory.max': '2147483648',
          'memory.swap.max': '0',
          'pids.max': '128',
        })) {
      throw StateError('Native code capture caps changed');
    }
    final marker = File('$root/${owner.nonce}-ready.json');
    final temporary = File('${marker.path}.writing');
    await temporary.writeAsString(
      jsonEncode({
        'proof': 'code-owner-ready',
        'receipt': receipt,
        'actualCaps': caps,
        'births': receipt['liveBirths'],
      }),
    );
    await temporary.rename(marker.path);
    final ack = File('$root/${owner.nonce}-ack.json');
    final limit = Stopwatch()..start();
    while (!await ack.exists()) {
      if (limit.elapsed > const Duration(seconds: 15)) {
        throw StateError('Native capture ACK absent.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final text = await ack.readAsString();
    if (text.length > 8192) throw StateError('Native code capture ACK bound');
    final accepted = jsonDecode(text) as Map;
    if (accepted['unit'] != receipt['unit']) {
      throw StateError('Native code capture ACK identity');
    }
    if (accepted['invocation'] != receipt['invocation']) {
      throw StateError('Native code capture ACK identity');
    }
    if (accepted['dev'] != receipt['dev']) {
      throw StateError('Native code capture ACK identity');
    }
    if (accepted['ino'] != receipt['ino']) {
      throw StateError('Native code capture ACK identity');
    }
    if (accepted['actualCaps'] is! Map ||
        (accepted['actualCaps'] as Map).length != caps.length ||
        caps.entries.any(
          (e) => (accepted['actualCaps'] as Map)[e.key] != e.value,
        )) {
      throw StateError('Native code capture ACK caps');
    }
    if (accepted['originalGuardianFdPinned'] != true) {
      throw StateError('Native code original FD not pinned');
    }
  }

  /// Shipped Linux execution/transport/deadline implementation.
  AgentCodeRpcSandbox get codeSandbox => linuxSandbox();

  AgentCodeRpcSandbox linuxSandbox({Duration Function()? rpcElapsedTime}) =>
      _OwnedSandbox(
        this,
        PlaywrightCodeSandbox(
          onOwnerReady: _captureCodeOwner,
          rpcElapsedTime: rpcElapsedTime,
          paths: PlaywrightCodePaths(
            node: node,
            chromium: chromium,
            helper: '$repoRoot/linux/browser/sandbox.mjs',
          ),
        ),
      );

  /// Guest code logs this to the real console as its first statement.
  static const guestEntry = "globalThis.console.log('guest-entered');";

  /// The same production helpers, started through an entry that writes a file
  /// when the browser reports [guestEntry]. Only running guest code does that.
  Future<({AgentCodeRpcSandbox sandbox, Directory entryRoot})>
  guestEntrySandbox({required bool nativeBody}) async {
    if (nativeBody) await nativeBodySandbox();
    final helperRoot = Directory(
      '${root.path}/${nativeBody ? 'native-normal' : 'linux-entry'}',
    );
    final entryRoot = Directory('${helperRoot.path}/entry');
    await entryRoot.create(recursive: true);
    var helper = Uri.file('$repoRoot/linux/browser/sandbox.mjs');
    if (nativeBody) {
      helper = Uri.file('${helperRoot.path}/body.mjs');
      await File('${helperRoot.path}/sandbox.mjs').rename(helper.toFilePath());
    } else {
      await File(
        '$repoRoot/linux/browser/code_process_owner.mjs',
      ).copy('${helperRoot.path}/code_process_owner.mjs');
    }
    // Both helpers import playwright-core, whose module object is shared.
    final playwright = nativeBody
        ? jsonEncode('${researchPlaywrightDirectory(repoRoot)}/index.js')
        : "createRequire(${jsonEncode('$helper')}).resolve('playwright-core')";
    final launcher = File('${helperRoot.path}/sandbox.mjs');
    await launcher.writeAsString('''
import {createRequire} from 'node:module';
import {writeFileSync} from 'node:fs';
const {chromium}=createRequire(import.meta.url)($playwright);
const launch=chromium.launch.bind(chromium);
chromium.launch=async options=>{
 const browser=await launch(options);
 const newContext=browser.newContext.bind(browser);
 browser.newContext=async settings=>{
  const context=await newContext(settings);
  context.on('console',message=>{
   if(message.text()==='guest-entered')writeFileSync(${jsonEncode('${entryRoot.path}/entered')},'');
  });
  return context;
 };
 return browser;
};
await import(${jsonEncode('$helper')});
''');
    return (
      sandbox: _OwnedSandbox(
        this,
        PlaywrightCodeSandbox(
          onOwnerReady: _captureCodeOwner,
          paths: PlaywrightCodePaths(
            node: node,
            chromium: chromium,
            helper: launcher.path,
          ),
        ),
      ),
      entryRoot: entryRoot,
    );
  }

  /// The single-cell tests need the owner's actual retirement before the
  /// sandbox resumes from close and joins the admitted tool call.
  Future<void> get cellRetired => _codeOwners.single.actualRetirement;

  /// Shipped native JavaScript with production Linux transport/deadline/RPC.
  /// The transport difference is explicit; native plugin startup is not tested.
  Future<AgentCodeRpcSandbox> nativeBodySandbox({
    bool crashRenderer = false,
    Duration Function()? rpcElapsedTime,
  }) async {
    if (_closed) throw StateError('Fixture closed');
    final suffix = crashRenderer ? 'crash' : 'normal';
    // The production guardian resolves its execution helper beside itself.
    // Give each fixture the unchanged guardian and its own sandbox entrypoint,
    // retaining the production ownership/retirement protocol for this body.
    final helperRoot = Directory('${root.path}/native-$suffix');
    await helperRoot.create(recursive: true);
    await File(
      '$repoRoot/linux/browser/code_process_owner.mjs',
    ).copy('${helperRoot.path}/code_process_owner.mjs');
    final config = File('${helperRoot.path}/native.json');
    await config.writeAsString(
      jsonEncode({
        'body': codeSandboxFunctionBody,
        'html': codeSandboxHtml,
        'playwrightModule': Uri.file(
          '${researchPlaywrightDirectory(repoRoot)}/index.mjs',
        ).toString(),
        'fault': crashRenderer ? 'renderer_crash' : null,
      }),
    );
    final launcher = File('${helperRoot.path}/sandbox.mjs');
    await launcher.writeAsString(
      'process.argv[2]=${jsonEncode(config.path)};\n'
      'await import(${jsonEncode(Uri.file('$repoRoot/test/helpers/research_native/native_body_driver.mjs').toString())});\n',
    );
    return _OwnedSandbox(
      this,
      PlaywrightCodeSandbox(
        onOwnerReady: _captureCodeOwner,
        rpcElapsedTime: rpcElapsedTime,
        paths: PlaywrightCodePaths(
          node: node,
          chromium: chromium,
          helper: launcher.path,
        ),
      ),
    );
  }

  PlaywrightBrowserSessionEngine browserEngine({String? driverPath}) {
    if (_closed) throw StateError('Fixture closed');
    final helper = Directory('${root.path}/reviewed-browser');
    if (!File('${helper.path}/node-entry.py').existsSync()) {
      throw StateError('Reviewed browser runtime unavailable');
    }
    if (driverPath != null) {
      File(driverPath).copySync('${helper.path}/driver.mjs');
    }
    final paths = capturedBrowserPaths(helper);
    final engine = PlaywrightBrowserSessionEngine(
      paths: paths,
      channelFactory: (authorize) => CapturedBrowserProcess(
        fixtureRoot: root,
        paths: paths,
        authorize: authorize,
      ),
      persistentSignIn: () async => false,
      profileDirectory: '${root.path}/profile-${_engines.length}',
      testUrlPolicy: urlPolicy,
    );
    _engines.add(engine);
    return engine;
  }

  AgentBrowserSessionService browserService(
    PlaywrightBrowserSessionEngine engine,
  ) {
    if (_closed) throw StateError('Fixture closed');
    final service = AgentBrowserSessionService(
      engine: engine,
      testUrlPolicy: urlPolicy,
    );
    _services.add(service);
    return service;
  }

  /// Actual capability implementations; the caller supplies the production
  /// permission service and repositories from its facade/kernel harness.
  List<AgentCapabilityExecutor> browserExecutors({
    required AgentRunRepository runs,
    required AgentPermissionService permissions,
    String? driverPath,
  }) {
    final service = browserService(browserEngine(driverPath: driverPath));
    return [
      for (final name in browserV2ToolNames)
        AgentBrowserV2Capability(name, service, runs, permissions),
    ];
  }

  Map<String, Object?> get qualification => {
    'platform': 'linux',
    'sandbox_transport': 'production_playwright',
    'native_body': 'production_webview_javascript',
    'browser': 'production_playwright',
    'physical_android': false,
    'provider_calls': 0,
  };

  Future<void> close() => _closing ??= _closeBounded();

  Future<void> _closeBounded() async {
    try {
      await bounded<void>(
        _close(),
        within: evaluationRetirementWait,
        onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
        fields: {'phase': LogValue.token('fixture_retirement')},
      );
    } finally {
      // A failed native join retains its files and actual owner futures, but
      // must not also retain this independent loopback listener.
      await _requests.cancel();
      await server.close(force: true);
    }
  }

  Future<void> _closeBrowsers() async {
    for (final service in _services) {
      await service.dispose();
    }
    for (final engine in _engines) {
      await engine.dispose();
    }
  }

  Future<void> _close() async {
    _closed = true;
    _stopped.complete();
    // Start every native close before joining work: one unknown owner cannot
    // prevent the other owners from receiving their stop signal.
    await Future.wait<void>([
      Future.wait(_runs.toList()).then<void>((_) {}),
      _closeBrowsers(),
      ..._codeOwners.map((owner) async {
        try {
          await owner.close();
        } finally {
          await owner.actualRetirement;
        }
      }),
    ]);
    await ensureCapturedBrowserRetired(root);
    await root.delete(recursive: true);
  }
}

/// Owns cancellation without replacing production result/deadline behavior.
class _OwnedSandbox implements AgentCodeRpcSandbox {
  _OwnedSandbox(this.fixture, this.delegate);
  final ResearchNativeFixture fixture;
  final AgentCodeRpcSandbox delegate;

  Future<CodeRunResult> _execute(
    CodeRunRequest request,
    CodeRpcHandler? handler,
    bool Function()? clockPaused,
  ) {
    if (fixture._closed) throw StateError('Fixture closed');
    final owned = CodeRunRequest(
      code: request.code,
      inputs: request.inputs,
      timeoutMs: request.timeoutMs,
      rpc: request.rpc,
      stdlibSource: request.stdlibSource,
      pdfSource: request.pdfSource,
      pdfWorkerSource: request.pdfWorkerSource,
      xlsxSource: request.xlsxSource,
      onExecutionControl: request.onExecutionControl,
      onWorkTimeout: request.onWorkTimeout,
      onAdmissionClosed: request.onAdmissionClosed,
      cancellationSignal: Future.any([
        fixture._stopped.future,
        if (request.cancellationSignal != null) request.cancellationSignal!,
      ]),
    );
    final running = handler == null
        ? delegate.run(owned)
        : delegate.runWithRpc(owned, handler, clockPaused: clockPaused!);
    fixture._runs.add(running);
    return running.whenComplete(() => fixture._runs.remove(running));
  }

  @override
  Future<CodeRunResult> run(CodeRunRequest request) =>
      _execute(request, null, null);

  @override
  Future<CodeRunResult> runWithRpc(
    CodeRunRequest request,
    CodeRpcHandler handler, {
    required bool Function() clockPaused,
  }) => _execute(request, handler, clockPaused);
}
