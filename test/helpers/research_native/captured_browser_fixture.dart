// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'research_native_inputs.dart';
import '../research_evaluation/evaluation_deadlines.dart';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_process.dart';

/// Read the driver's actual launch allowance so test observers cannot expire
/// before a permitted launch. Setup and retirement keep their existing budgets.
final Duration capturedBrowserObservationWait = () {
  final driver = File('linux/browser/driver.mjs').readAsStringSync();
  final launch = RegExp(
    r'const LAUNCH_TIMEOUT_MS = ([0-9_]+);',
  ).firstMatch(driver);
  if (launch == null) throw StateError('Browser launch budget unavailable');
  return Duration(
        milliseconds: int.parse(launch.group(1)!.replaceAll('_', '')),
      ) +
      evaluationFixtureWait +
      evaluationRetirementWait;
}();

/// Every executable/configuration input to this current derived bootstrap.
const capturedBrowserBootstrapFiles = {
  'driver.mjs',
  'driver-provenance.json',
  'download_streams.mjs',
  'tabs.mjs',
  'native_actions.mjs',
  'upload_transport.mjs',
  'chromium.sh',
  'launch.sh',
  'runtime.json',
  'node-entry.py',
  'chromium-entry.py',
  'route.json',
  'captured.html',
};

/// Current launcher keeps the original child identity and namespace contract.
PlaywrightBrowserPaths capturedBrowserPaths(Directory root) {
  final launcher = Platform.environment['UNBOUND_TEST_LAUNCHER'];
  final runtime =
      jsonDecode(File('${root.path}/runtime.json').readAsStringSync()) as Map;
  if (launcher == null ||
      runtime['namespace_launcher'] != launcher ||
      sha256.convert(File(launcher).readAsBytesSync()).toString() !=
          sha256
              .convert(File('${root.path}/launch.sh').readAsBytesSync())
              .toString()) {
    throw StateError(
      'Executed namespace launcher differs from pinned bootstrap',
    );
  }
  return PlaywrightBrowserPaths(
    node: '${root.path}/node-entry.py',
    driver: '${root.path}/driver.mjs',
    chromium: '${root.path}/chromium-entry.py',
    namespaceLauncher: launcher,
  );
}

/// A retained original birth is unresolved; a recycled PID is a different owner.
bool capturedBrowserHelperRetired(Map identity) {
  final pid = identity['helper_pid'] as int;
  final original = identity['helper_birth'] as String;
  try {
    final stat = File('/proc/$pid/stat').readAsStringSync();
    final birth = stat
        .substring(stat.lastIndexOf(')') + 1)
        .trim()
        .split(RegExp(r'\s+'))[19];
    return birth != original;
  } on FileSystemException catch (error) {
    if (error.osError?.errorCode == 2) return true;
    rethrow;
  }
}

final _capturedProcesses = <String, Set<CapturedBrowserProcess>>{};
var _nextCapturedChannel = 0;

/// Uses production admission and joins; an uncertain close retains the fixture.
class CapturedBrowserProcess extends PlaywrightBrowserProcess {
  factory CapturedBrowserProcess({
    required Directory fixtureRoot,
    required PlaywrightBrowserPaths paths,
    required BrowserRequestAuthorization authorize,
    Directory? ownedDirectory,
  }) {
    final base =
        ownedDirectory ??
        Directory('${fixtureRoot.path}/browser-native-owners');
    final ledger = Directory('${base.path}-channel-${++_nextCapturedChannel}');
    return CapturedBrowserProcess._(fixtureRoot, paths, authorize, ledger);
  }

  CapturedBrowserProcess._(
    this.fixtureRoot,
    PlaywrightBrowserPaths paths,
    BrowserRequestAuthorization authorize,
    Directory ownedLedger,
  ) : _ownedLedger = ownedLedger,
      super(
        paths: paths,
        authorize: authorize,
        ownerDirectory: () async => ownedLedger,
      ) {
    (_capturedProcesses[fixtureRoot.path] ??= {}).add(this);
  }
  final Directory _ownedLedger;
  final Directory fixtureRoot;
  bool settled = false;
  bool _stageObserved = false;
  Future<void>? _closing;

  @override
  Future<void> close() =>
      _closing ??= _closeWithObserver().whenComplete(() => _closing = null);

  Future<void> _closeWithObserver() async {
    late final List<FileSystemEntity> stages;
    try {
      stages = await _ownedLedger.exists()
          ? await _ownedLedger
                .list()
                .where(
                  (e) =>
                      e is Directory &&
                      e.path
                          .split('/')
                          .last
                          .startsWith('unbound-browser-stage-'),
                )
                .toList()
          : <FileSystemEntity>[];
    } finally {
      // Even an observer-read failure must join the actual production owner.
      await super.close();
    }
    settled = true;
    if (!_stageObserved && stages.isNotEmpty) {
      for (final stage in stages) {
        if (await stage.exists()) {
          throw StateError('Native browser stage remains after close');
        }
      }
      _stageObserved = true;
      final runtime = File('${fixtureRoot.path}/runtime.json');
      if (!await runtime.exists() ||
          (jsonDecode(await runtime.readAsString()) as Map)['variant'] !=
              'download') {
        return;
      }
      final requests = File('${fixtureRoot.path}/requests.jsonl');
      if (await requests.exists()) {
        for (final stage in stages) {
          await requests.writeAsString(
            '${jsonEncode({'kind': 'actual_native_download_directory_removed', 'path': stage.path, 'directory_role': 'original_owned_host_download_stage', 'authority': 'original production close joined before stage absence readback'})}\n',
            mode: FileMode.append,
          );
        }
      }
    }
  }
}

/// Refuses deletion when an actual production join or durable owner is unknown.
Future<void> ensureCapturedBrowserRetired(Directory root) async {
  if ((_capturedProcesses[root.path] ?? {}).any((p) => !p.settled)) {
    throw StateError('Browser close unsettled; fixture retained');
  }
  final ledgers = [
    Directory('${root.path}/browser-native-owners'),
    for (final process
        in _capturedProcesses[root.path] ?? <CapturedBrowserProcess>{})
      process._ownedLedger,
  ];
  for (final ledger in ledgers) {
    if (await ledger.exists()) {
      await for (final entry in ledger.list()) {
        if (entry is Directory &&
            entry.path.split('/').last.startsWith('unbound-browser-stage-')) {
          throw StateError('Browser stage remains; fixture retained');
        }
        if (entry is File &&
            RegExp(
              r'^slot-[0-9]+\.json$',
            ).hasMatch(entry.path.split('/').last)) {
          final record = jsonDecode(await entry.readAsString()) as Map;
          if (record['closed'] != true) {
            throw StateError(
              'Browser native owner unsettled; fixture retained',
            );
          }
        }
      }
    }
  }
  for (final relative in ['pids.jsonl', 'reviewed-browser/pids.jsonl']) {
    final pids = File('${root.path}/$relative');
    if (await pids.exists()) {
      for (final line in await pids.readAsLines()) {
        if (line.isNotEmpty &&
            !capturedBrowserHelperRetired(jsonDecode(line) as Map)) {
          throw StateError('Native browser birth remains; fixture retained');
        }
      }
    }
  }
  _capturedProcesses.remove(root.path);
}

/// Private /tmp is mounted over before Chromium starts; never stage here.
Future<Directory> createOwnedBrowserFixtureDirectory(String prefix) async {
  final parent = await Directory.systemTemp.resolveSymbolicLinks();
  if (parent == '/tmp' || parent.startsWith('/tmp/')) {
    throw StateError(
      'Controlled browser fixtures require disk TMPDIR outside private /tmp',
    );
  }
  final root = await Directory(parent).createTemp(prefix);
  final permission = await Process.run('chmod', ['700', root.path]);
  if (permission.exitCode != 0) {
    await root.delete(recursive: true);
    throw StateError('Private browser fixture mode unavailable');
  }
  return root;
}

/// Isolated controlled native browser replay. Each invocation owns its files;
/// historical override directories are immutable inputs, never output roots.
Future<Directory> createCapturedBrowserFixture({
  String variant = 'captured',
  String? overrideEnvironment,
}) async {
  const sourceSha =
      'a68504f428de9136814119f859bc10c48f509d324276a8f02106a9c375edb4d0';
  final repo = Directory.current.absolute.path;
  final templates =
      '$repo/test/helpers/research_native/captured_browser_templates';
  final metadata =
      jsonDecode(await File('$templates/provenance.json').readAsString())
          as Map;
  final row = (metadata['variants'] as List).cast<Map>().singleWhere(
    (r) => r['variant'] == variant,
  );
  final nodeInput = Platform.environment['UNBOUND_TEST_NODE'];
  final chromeInput = Platform.environment['UNBOUND_TEST_CHROMIUM'];
  final launcherInput = Platform.environment['UNBOUND_TEST_LAUNCHER'];
  if (nodeInput == null ||
      chromeInput == null ||
      launcherInput == null ||
      !launcherInput.startsWith('/') ||
      !nodeInput.startsWith('/') ||
      !chromeInput.startsWith('/')) {
    throw StateError(
      'Declare reviewed absolute UNBOUND_TEST_NODE, UNBOUND_TEST_CHROMIUM and UNBOUND_TEST_LAUNCHER',
    );
  }
  final node = await File(nodeInput).resolveSymbolicLinks();
  final chrome = await File(chromeInput).resolveSymbolicLinks();
  final chromeDir = File(chrome).parent.path;
  if (chrome.contains('/snap/') ||
      !await File('$chromeDir/icudtl.dat').exists()) {
    throw StateError(
      'Captured browser requires standalone Chromium; Snap is unsupported',
    );
  }
  final playwright = researchPlaywrightDirectory(repo);
  if (!await File('$playwright/index.mjs').exists()) {
    throw StateError('Locked playwright-core prerequisite unavailable');
  }
  final task =
      jsonDecode(
            await File(
              '$repo/test/fixtures/research_evaluation/sqlite_release_task.json',
            ).readAsString(),
          )
          as Map;
  final source = (task['source_routes'] as List).cast<Map>().singleWhere(
    (r) => r['url'] == 'https://www.sqlite.org/releaselog/3_46_0.html',
  );
  var bytes = utf8.encode(source['body'] as String);
  final override = overrideEnvironment == null
      ? null
      : Platform.environment[overrideEnvironment];
  if (override != null) {
    bytes = await File('$override/captured.html').readAsBytes();
    final original = await File('$override/driver.mjs').readAsString();
    if (sha256.convert(utf8.encode(original)).toString() !=
        row['parent_sha256']) {
      throw StateError('Manual controlled driver identity mismatch');
    }
    // The pinned portable derivative differs only as declared in provenance.
    // Never copy historical control, request, PID, download, or other outputs.
  }
  if (bytes.length != 6990 || sha256.convert(bytes).toString() != sourceSha) {
    throw StateError('Captured source identity mismatch');
  }
  final root = await createOwnedBrowserFixtureDirectory(
    'unbound-captured-$variant-',
  );
  addTearDown(() async {
    await ensureCapturedBrowserRetired(root);
    await root.delete(recursive: true);
    _capturedProcesses.remove(root.path);
  });
  Future<void> write(String name, Object content) async {
    final file = File('${root.path}/$name');
    if (content is List<int>) {
      await file.writeAsBytes(content);
    } else {
      await file.writeAsString(content as String);
    }
  }

  await write('captured.html', bytes);
  final derived = await Process.run('/usr/bin/python3', [
    '$repo/test/helpers/research_native/captured_browser_driver_derivation.py',
    '--repository',
    repo,
    '--variant',
    variant,
    '--output',
    root.path,
  ]);
  if (derived.exitCode != 0) {
    throw StateError('Current controlled driver derivation refused');
  }
  for (final name in [
    'download_streams.mjs',
    'tabs.mjs',
    'native_actions.mjs',
    'upload_transport.mjs',
    'chromium.sh',
    'launch.sh',
  ]) {
    final original = await File('$repo/linux/browser/$name').readAsBytes();
    if (sha256.convert(original).toString() !=
        ((metadata['current_derivation'] as Map)['unchanged_siblings']
            as Map)[name]) {
      throw StateError('Current controlled driver sibling changed');
    }
    await write(name, original);
  }
  if (sha256.convert(await File(launcherInput).readAsBytes()).toString() !=
      sha256
          .convert(await File('${root.path}/launch.sh').readAsBytes())
          .toString()) {
    throw StateError('Reviewed namespace launcher differs from current source');
  }
  await write(
    'route.json',
    jsonEncode({
      'url': source['url'],
      'status': source['status_code'],
      'headers': {'content-type': 'text/html'},
      'bytes': bytes.length,
      'sha256': sourceSha,
      'route_inline_body_exact_raw': true,
    }),
  );
  await write('control.json', '{"mode":"normal"}');
  await write('requests.jsonl', '');
  await write('pids.jsonl', '');
  await write(
    'runtime.json',
    jsonEncode({
      'variant': variant,
      'node': node,
      'chromium': chrome,
      'namespace_launcher': launcherInput,
      'capture_directory': Platform
          .environment['UNBOUND_TEST_CAPTURED_BROWSER_OWNER_CAPTURE_DIR'],
      'playwright': playwright,
    }),
  );
  await write(
    'node-entry.py',
    await File(
      '$repo/test/helpers/research_native/captured_browser_launcher.py',
    ).readAsString(),
  );
  await write(
    'chromium-entry.py',
    '#!/usr/bin/python3\nimport os,sys\nos.execv(${jsonEncode(chrome)},[${jsonEncode(chrome)},*sys.argv[1:]])\n',
  );
  await Directory('${root.path}/download-tmp').create();
  await Directory('${root.path}/node_modules').create();
  await Link('${root.path}/node_modules/playwright-core').create(playwright);
  if (variant == 'download') {
    for (final name in ['synthetic-route.json', 'synthetic.bin']) {
      await write(name, await File('$templates/$name').readAsBytes());
    }
  }
  await Process.run('chmod', [
    '700',
    '${root.path}/node-entry.py',
    '${root.path}/chromium-entry.py',
    '${root.path}/chromium.sh',
    '${root.path}/launch.sh',
  ]);
  return root;
}
