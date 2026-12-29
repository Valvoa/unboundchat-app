// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/e2e/application/boot_pairing_actions.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_media.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/byoc/boot_pairing_coordinator.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';

import 'live_app.dart' show installFileStorage;
import 'add_matrix.dart';
import '../../../../cross_stack/r7_actor.dart';
import 'hosted_test.dart' show HostedPairingDiagnostics, HostedSendEvidence;
import 'package:unboundchat/services/logging/app_logger.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final inputPath = Platform.environment['CROSS_STACK_INPUTS'];
  test('production hosted stack', () async {
    if (inputPath == null) {
      // Ordinary component runs do not claim hosted qualification. The hosted
      // launcher requires every named receipt and rejects missing cases.
      return;
    }
    final configuration = protocolMap(
      jsonDecode(File(inputPath).readAsStringSync()),
    );
    final sharedRoot =
        configuration['storageRoot'] as String? ??
        configuration['root'] as String;
    final oldHttp = HttpOverrides.current;
    final oldPaths = PathProviderPlatform.instance;
    HttpOverrides.global = null;
    PathProviderPlatform.instance = _Paths(sharedRoot);
    AppDirectories.clearCache();
    final sendEvidence = HostedSendEvidence();
    if (configuration['actorRole'] != null) {
      installMatrixStorage(
        sharedRoot,
        actorRoot: configuration['actorRoot'] as String,
        owner: configuration['actorRole'] == 'owner',
        onWrite: sendEvidence.observeWrite,
      );
    } else {
      installFileStorage(
        sharedRoot,
        separateRecords: true,
        onWrite: sendEvidence.observeWrite,
      );
    }
    AppLogger.instance.installSessionSink((line) {
      (Zone.current[#hostedLogs] as List<String>?)?.add(line);
      (Zone.current[#hostedPairingProbe] as HostedPairingDiagnostics?)
          ?.observeLog(line);
    });
    addTearDown(() {
      AppLogger.instance.clearSessionSink();
      HttpOverrides.global = oldHttp;
      PathProviderPlatform.instance = oldPaths;
      AppDirectories.clearCache();
    });
    final worlds = configuration['worlds'] as List? ?? [configuration];
    SecurityContext.defaultContext.setTrustedCertificates(
      "${protocolMap(worlds.first)['root']}/tls.crt",
    );
    if (configuration['actorRole'] != null &&
        configuration['bootstrap'] != true) {
      await runZoned(
        () => runMatrixActor(
          inputs: configuration,
          logs: Zone.current[#hostedLogs] as List<String>,
        ),
        zoneValues: {#hostedLogs: <String>[]},
      );
      return;
    }
    await Future.wait([
      for (final (index, value) in worlds.indexed)
        runZoned(
          () => runWorld(protocolMap(value), index),
          zoneValues: {
            #hostedLogs: <String>[],
            #hostedPairingProbe: HostedPairingDiagnostics(),
            #hostedSendEvidence: sendEvidence,
          },
        ),
    ]);
  }, timeout: const Timeout(Duration(minutes: 25)));
}

Future<void> runWorld(Map<String, dynamic> inputs, int index) async {
  final root = inputs['root'] as String;
  final relay = inputs['relay'] as String;
  final selected = List<String>.from(inputs['cases'] as List);
  final progress = <String, Map<String, dynamic>>{};
  void publishProgress(
    String id,
    String phase,
    int elapsedMs,
    Map<String, int> phaseMs,
  ) {
    progress[id] = {
      'phase': phase,
      'elapsedMs': elapsedMs,
      'phaseMs': Map.of(phaseMs),
    };
    File('$root/hosted-progress.new')
      ..writeAsStringSync(jsonEncode(progress), flush: true)
      ..renameSync('$root/hosted-progress.json');
  }

  for (final id in selected) {
    publishProgress(id, 'pairing', 0, {});
  }
  final appLogs = Zone.current[#hostedLogs] as List<String>;
  final pairingProbe =
      Zone.current[#hostedPairingProbe] as HostedPairingDiagnostics;
  // Each concurrent world owns a real app partition and binding. Only the
  // native plugin adapter and immutable dependency cache are process shared.
  final guest = selected.contains('H_guest_pair_text');
  final identity = guest
      ? const LocalDataIdentity.guest()
      : LocalDataIdentity.authenticated('hosted-fixture-$index');
  final setupWatch = Stopwatch()..start();
  final setupMs = <String, int>{};
  final registry = HermesE2eGatewayStore(
    identity: identity,
    requireCurrent: () {},
  );
  final mailbox = ByocBootMailbox(
    () async => guest ? null : 'synthetic-cross-stack-account',
    admission: guest
        ? BootAdmission(
            keys: DeviceKeyStore(identity: identity),
            origin: Uri.parse(relay),
          )
        : null,
  );
  BootPairingActions? owner;
  final pairing = ManualPairingController(
    mailbox: (url, binding, operation, body) =>
        pairingProbe.request(mailbox.request, url, binding, operation, body),
    mailboxUrl: "${relay.replaceFirst('https:', 'wss:')}/e2e/v1",
    releaseBaseUrl: '$relay/connector',
    connectorVersion: '0.0.0-test',
    pollInterval: const Duration(milliseconds: 150),
    ownerForOperation: (operation) {
      final binding = 'gw-byoc-$operation';
      SecureProtocolStore store(ProtocolRecord record) => SecureProtocolStore(
        identity: identity,
        binding: binding,
        record: record,
        requireCurrent: () {},
      );
      return owner = BootPairingActions(
        store: store(ProtocolRecord.state),
        keys: BindingKeys(store(ProtocolRecord.authority)),
        now: () => DateTime.now().millisecondsSinceEpoch,
      );
    },
    onPaired: (value) async {
      final actions = value as BootPairingActions;
      final pending = await actions.pending();
      await registry.paired(
        actions.store,
        url: pending['setup']['url'] as String,
        routing: 'hosted',
      );
    },
  );
  final http = HttpClient();
  Future<Map<String, dynamic>> getJson(String url) async {
    try {
      final request = await http.getUrl(Uri.parse(url));
      // Crypto can hold this isolate beyond the observer server's idle
      // lifetime. Each snapshot owns its connection; no stale pooled socket.
      request.persistentConnection = false;
      final response = await request.close();
      if (response.statusCode != 200) {
        throw MatrixFailure('harness', 'control_http_${response.statusCode}');
      }
      return protocolMap(jsonDecode(await utf8.decoder.bind(response).join()));
    } on HttpException {
      rethrow;
    }
  }

  Future<Map<String, dynamic>> control(String path) =>
      getJson('${inputs['control']}$path');
  Future<void> waitFor(
    Future<bool> Function() predicate, {
    Duration within = const Duration(seconds: 300),
  }) async {
    final watch = Stopwatch()..start();
    while (!await predicate()) {
      if (watch.elapsed > within) {
        throw TimeoutException('hosted_observation_unknown');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  addTearDown(() {
    pairing.dispose();
    mailbox.retire();
    http.close(force: true);
  });
  final pairWatch = Stopwatch()..start();
  final pairFuture = pairing.start();
  try {
    await waitFor(
      () async =>
          pairing.state is ManualPairingWaitingForServer ||
          pairing.state is ManualPairingFailed,
    );
    expect(pairing.state, isA<ManualPairingWaitingForServer>());
    final command = (pairing.state as ManualPairingWaitingForServer).command;
    final code = RegExp("--pair '([^']+)'").firstMatch(command)!.group(1)!;
    File('$root/pair-code').writeAsStringSync(code, flush: true);
    pairingProbe.startWait(
      (pairing.state as ManualPairingWaitingForServer).expiresAt,
      DateTime.now(),
    );
    await pairFuture.timeout(const Duration(seconds: 70));
  } finally {
    File('$root/pairing-diagnostics.json').writeAsStringSync(
      jsonEncode(pairingProbe.snapshot(pairing.state)),
      flush: true,
    );
  }
  if (pairing.state is! ManualPairingPaired) {
    final invalidShape = appLogs.any(
      (line) => line.contains('relayError=invalid_shape'),
    );
    final selectedLocally = appLogs.any(
      (line) => line.contains('operation=boot_select state=ok'),
    );
    File('$root/hosted-cases.json').writeAsStringSync(
      jsonEncode([
        for (final id in selected)
          {
            'id': id,
            'status': 'failed',
            'phase': selectedLocally ? 'select' : 'pairing',
            if (invalidShape) 'code': 'invalid_shape',
          },
      ]),
    );
  }
  expect(pairing.state, isA<ManualPairingPaired>());
  pairWatch.stop();
  for (final id in selected) {
    publishProgress(id, 'local_setup', setupWatch.elapsedMilliseconds, {});
  }
  final binding = owner!.store.binding;
  final diagnostics = await control('/diagnostics');
  expect(diagnostics['codes'], contains('boot_hosted_routing_enabled'));
  expect(diagnostics['codes'], contains('manual_pairing_waiting'));
  final routes = {binding: (await registry.gateways())[binding]};
  expect(routes[binding]['routing'], 'hosted');
  await SecureDatabaseEncryptionKeyStore().write(
    identity,
    hex(randomBytes(32)),
  );
  AppDatabase openDb() => AppDatabase.forTesting(
    NativeDatabase(File('$root/app.sqlite')),
    localDataIdentity: identity,
  );
  final db = openDb();
  final repository = DriftHermesMessengerRepository(db);
  HermesMediaVaultPort createVault() => repository.createMediaVault(
    identity: identity,
    allowGuestE2e: true,
    admission: LocalDataWorkAdmissionBarrier(identity),
    exports: LocalDataExportOperationBarrier(),
    isCurrent: () => true,
  );
  final vault = createVault();
  HermesE2eRuntime createRuntime() => HermesE2eRuntime(
    identity: identity,
    repository: repository,
    mediaVault: vault,
    requireCurrent: () {},
  );
  final runtime = createRuntime();
  var closed = false;
  Future<void> closeWorld() async {
    if (closed) return;
    closed = true;
    await runtime.close();
    await vault.quiesce();
    await HermesMediaVault.quiescePartition(identity);
    await db.close();
    await HermesMediaVault.releaseClosedPartition(identity);
  }

  addTearDown(closeWorld);
  try {
    setupMs['pairing'] = pairWatch.elapsedMilliseconds;
    setupMs['pairingAndLocalSetup'] = setupWatch.elapsedMilliseconds;
    final activationWatch = Stopwatch()..start();
    for (final id in selected) {
      publishProgress(
        id,
        'runtime_activation',
        setupWatch.elapsedMilliseconds,
        {'pairing': pairWatch.elapsedMilliseconds},
      );
    }
    await runtime.start(routes);
    await runtime.gateway(binding);
    setupMs['runtimeActivation'] = activationWatch.elapsedMilliseconds;
    File('$root/setup-timings.json').writeAsStringSync(jsonEncode(setupMs));
    if (inputs['actorRole'] != null) {
      await runMatrixActor(
        inputs: inputs,
        identity: identity,
        runtime: runtime,
        repository: repository,
        db: db,
        registry: registry,
        binding: binding,
        logs: appLogs,
      );
      return;
    }
    await runAddMatrix(
      inputs: inputs,
      identityA: identity,
      runtimeA: runtime,
      repositoryA: repository,
      dbA: db,
      registryA: registry,
      binding: binding,
      control: control,
      getJson: getJson,
      logs: appLogs,
    );
  } finally {
    await closeWorld();
  }
}
